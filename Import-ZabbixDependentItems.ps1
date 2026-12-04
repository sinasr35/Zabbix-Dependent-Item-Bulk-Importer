<#
.SYNOPSIS
  Import dependent Zabbix items from a reusable CSV definition file.
.DESCRIPTION
  Read-only by default. Creates new items with -Apply.
  Existing items are updated only with -Apply -UpdateExisting.
  Changes to an existing item's JSONPath require the additional
  -AllowPreprocessingChange switch and an exact name/key match.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ZabbixUrl,

    [Parameter(Mandatory = $true)]
    [string]$HostId,

    [Parameter(Mandatory = $true)]
    [string]$MasterItemId,

    [string]$MasterItemName = '',
    [string]$CsvPath = (Join-Path $PSScriptRoot 'metrics.example.csv'),

    # These are used ONLY when the CSV JSONPath column is empty.
    [string]$IdField = 'metric_id',
    [string]$ValueField = 'metric_value',
    [ValidateSet('String', 'Number')]
    [string]$IdType = 'String',

    [ValidateSet(0, 3, 4)]
    [int]$DefaultValueType = 0,

    [ValidateRange(1, 200)]
    [int]$BatchSize = 25,

    [switch]$Apply,
    [switch]$UpdateExisting,
    [switch]$AllowPreprocessingChange
)

$ErrorActionPreference = 'Stop'
$ApiToken = $env:ZABBIX_API_TOKEN

if ([string]::IsNullOrWhiteSpace($ApiToken)) {
    throw 'Set the ZABBIX_API_TOKEN environment variable first.'
}
if ($HostId -notmatch '^\d+$' -or $MasterItemId -notmatch '^\d+$') {
    throw 'HostId and MasterItemId must be numeric Zabbix identifiers.'
}
if ($IdField -cnotmatch '^[A-Za-z_][A-Za-z0-9_]*$' -or
    $ValueField -cnotmatch '^[A-Za-z_][A-Za-z0-9_]*$') {
    throw 'IdField and ValueField must be simple JSON property names. Use a manual JSONPath for nested fields.'
}
if ($AllowPreprocessingChange -and -not $UpdateExisting) {
    throw 'AllowPreprocessingChange requires UpdateExisting.'
}
if (-not (Test-Path -LiteralPath $CsvPath -PathType Leaf)) {
    throw "CSV file not found: $CsvPath"
}

function Invoke-ZabbixApi {
    param(
        [Parameter(Mandatory = $true)][string]$Method,
        [Parameter(Mandatory = $true)][object]$Params
    )

    $body = @{
        jsonrpc = '2.0'
        method  = $Method
        params  = $Params
        id      = 1
    } | ConvertTo-Json -Depth 30 -Compress

    $result = Invoke-RestMethod `
        -Uri $ZabbixUrl `
        -Method Post `
        -Headers @{ Authorization = "Bearer $ApiToken" } `
        -ContentType 'application/json-rpc' `
        -Body ([Text.Encoding]::UTF8.GetBytes($body)) `
        -TimeoutSec 60

    if ($null -ne $result.error) {
        throw "$Method failed: $($result.error.message) $($result.error.data)"
    }
    return $result.result
}

function New-JsonPath {
    param([string]$MetricId)

    if ($IdType -eq 'String') {
        return ('$[?(@.{0}== ''{1}'')].{2}.first()' -f $IdField, $MetricId, $ValueField)
    }
    return ('$[?(@.{0}== {1})].{2}.first()' -f $IdField, $MetricId, $ValueField)
}

function New-Preprocessing {
    param([string]$JsonPath)
    return ,@(@{
        type                 = 12
        params               = $JsonPath
        error_handler        = 0
        error_handler_params = ''
    })
}

function Test-EquivalentPreprocessing {
    param([object]$ExistingItem, [string]$JsonPath)
    $steps = @($ExistingItem.preprocessing | Where-Object { $null -ne $_ })
    return (
        $steps.Count -eq 1 -and
        [int]$steps[0].type -eq 12 -and
        [string]$steps[0].params -ceq $JsonPath -and
        [int]$steps[0].error_handler -eq 0
    )
}

# 1. Parse all CSV rows before any write request.
$csvRows = @(Import-Csv -LiteralPath $CsvPath -Encoding UTF8)
if ($csvRows.Count -eq 0) { throw 'Input CSV is empty.' }
foreach ($column in @('MetricID', 'ItemName', 'ItemKey', 'JSONPath')) {
    if ($csvRows[0].PSObject.Properties.Name -notcontains $column) {
        throw "Missing CSV column: $column"
    }
}

$definitions = @()
$seenIds = @{}
$seenKeys = @{}
foreach ($row in $csvRows) {
    $metricId = [string]$row.MetricID
    $name = [string]$row.ItemName
    $key = [string]$row.ItemKey
    $path = [string]$row.JSONPath

    if ($metricId -notmatch '^\d+$') { throw "Invalid MetricID: $metricId" }
    if ([string]::IsNullOrWhiteSpace($name)) { throw "Empty ItemName for $metricId" }
    if ([string]::IsNullOrWhiteSpace($key)) { throw "Empty ItemKey for $metricId" }
    if ($seenIds.ContainsKey($metricId)) { throw "Duplicate MetricID: $metricId" }
    if ($seenKeys.ContainsKey($key)) { throw "Duplicate ItemKey: $key" }
    $seenIds[$metricId] = $true
    $seenKeys[$key] = $true

    $valueType = $DefaultValueType
    if ($row.PSObject.Properties.Name -contains 'ValueType' -and
        -not [string]::IsNullOrWhiteSpace([string]$row.ValueType)) {
        $rawType = [string]$row.ValueType
        if ($rawType -notmatch '^(0|3|4)$') { throw "Invalid ValueType for $metricId: $rawType" }
        $valueType = [int]$rawType
    }
    if ([string]::IsNullOrWhiteSpace($path)) { $path = New-JsonPath -MetricId $metricId }

    $definitions += [pscustomobject]@{
        MetricId  = $metricId
        Name      = $name       # Preserve the CSV name verbatim.
        Key       = $key        # Preserve the provided key verbatim.
        JsonPath  = $path       # Use manual JSONPath verbatim, if provided.
        ValueType = $valueType
    }
}

# 2. Confirm host and master item before any writes.
$hosts = @(Invoke-ZabbixApi -Method 'host.get' -Params @{
    output = @('hostid', 'host')
    hostids = @($HostId)
})
if ($hosts.Count -ne 1) { throw "Host not found: $HostId" }

$masters = @(Invoke-ZabbixApi -Method 'item.get' -Params @{
    output = @('itemid', 'hostid', 'name', 'key_')
    itemids = @($MasterItemId)
    hostids = @($HostId)
})
if ($masters.Count -ne 1 -or [string]$masters[0].hostid -ne $HostId) {
    throw 'Master item not found on the target host.'
}
if ($MasterItemName -and $masters[0].name -cne $MasterItemName) {
    throw "Master item name mismatch: $($masters[0].name)"
}

# 3. Retrieve all existing items once; generate a complete plan.
$existingItems = @(Invoke-ZabbixApi -Method 'item.get' -Params @{
    hostids = @($HostId)
    output  = @('itemid', 'hostid', 'name', 'key_', 'type', 'master_itemid', 'value_type', 'flags', 'templateid')
    selectPreprocessing = 'extend'
})

$toCreate = @()
$toUpdate = @()
$skipped = 0
$needsUpdate = 0
$matchedIds = @{}

foreach ($definition in $definitions) {
    $keyMatches = @($existingItems | Where-Object { $_.key_ -ceq $definition.Key })
    $pathMatches = @($existingItems | Where-Object {
        $candidate = $_
        if ([int]$candidate.type -ne 18 -or [string]$candidate.master_itemid -ne $MasterItemId) { return $false }
        foreach ($step in @($candidate.preprocessing)) {
            if ($null -ne $step -and [int]$step.type -eq 12 -and
                [string]$step.params -ceq $definition.JsonPath) { return $true }
        }
        return $false
    })

    if ($keyMatches.Count -gt 1 -or $pathMatches.Count -gt 1) {
        throw "Ambiguous existing item: $($definition.Key)"
    }
    if ($keyMatches.Count -eq 1 -and $pathMatches.Count -eq 1 -and
        [string]$keyMatches[0].itemid -ne [string]$pathMatches[0].itemid) {
        throw "Key and JSONPath belong to different items: $($definition.Key)"
    }

    $existing = $null
    if ($keyMatches.Count -eq 1) { $existing = $keyMatches[0] }
    elseif ($pathMatches.Count -eq 1) { $existing = $pathMatches[0] }

    if ($null -eq $existing) {
        # Do not silently duplicate an existing name with the same master.
        $sameName = @($existingItems | Where-Object {
            [string]$_.master_itemid -eq $MasterItemId -and $_.name -ceq $definition.Name
        })
        if ($sameName.Count -gt 0) { throw "Name already exists with a different key/path: $($definition.Name)" }

        $toCreate += @{
            hostid         = $HostId
            master_itemid  = $MasterItemId
            name           = $definition.Name
            key_           = $definition.Key
            type           = 18
            value_type     = $definition.ValueType
            status         = 0
            preprocessing  = (New-Preprocessing -JsonPath $definition.JsonPath)
            # No item tags and no triggers.
        }
        Write-Host "CREATE: $($definition.Key)"
        continue
    }

    if ([int]$existing.type -ne 18 -or [string]$existing.master_itemid -ne $MasterItemId) {
        throw "Item exists with a different type or master: $($definition.Key)"
    }
    if ([int]$existing.flags -ne 0 -or
        (-not [string]::IsNullOrEmpty([string]$existing.templateid) -and [string]$existing.templateid -ne '0')) {
        throw "Cannot modify inherited/discovered item: $($definition.Key)"
    }
    if ([int]$existing.value_type -ne [int]$definition.ValueType) {
        throw "ValueType mismatch for existing item: $($definition.Key)"
    }
    $itemId = [string]$existing.itemid
    if ($matchedIds.ContainsKey($itemId)) { throw "Two rows match itemid $itemId" }
    $matchedIds[$itemId] = $true

    $pathOK = Test-EquivalentPreprocessing -ExistingItem $existing -JsonPath $definition.JsonPath
    $nameOK = ([string]$existing.name -ceq $definition.Name)
    $keyOK  = ([string]$existing.key_ -ceq $definition.Key)

    if ($pathOK -and $nameOK -and $keyOK) {
        $skipped++
        Write-Host "SKIP: $($definition.Key)"
        continue
    }

    if (-not $UpdateExisting) {
        $needsUpdate++
        Write-Host "NEEDS UPDATE (not selected): $($definition.Key)"
        continue
    }

    $update = @{ itemid = $itemId }
    if (-not $nameOK) { $update.name = $definition.Name }
    if (-not $keyOK)  { $update.key_ = $definition.Key }

    if (-not $pathOK) {
        # Strictly limit deliberate preprocessing reassignment.
        if (-not $AllowPreprocessingChange -or -not $keyOK -or -not $nameOK) {
            throw "Preprocessing differs for $($definition.Key). Resolve manually or use -UpdateExisting -AllowPreprocessingChange with an exact name/key match."
        }
        $steps = @($existing.preprocessing | Where-Object { $null -ne $_ })
        if ($steps.Count -ne 1 -or [int]$steps[0].type -ne 12) {
            throw "Existing preprocessing contains additional steps: $($definition.Key)"
        }
        $update.preprocessing = New-Preprocessing -JsonPath $definition.JsonPath
    }

    $toUpdate += $update
    Write-Host "UPDATE: $($definition.Key)"
}

Write-Host ''
Write-Host "HOST: $($hosts[0].host)  MASTER: $($masters[0].name)"
Write-Host "TOTAL: $($definitions.Count) | CREATE: $($toCreate.Count) | UPDATE: $($toUpdate.Count) | SKIP: $skipped | NEEDS UPDATE: $needsUpdate"

if (-not $Apply) {
    Write-Host 'PREVIEW ONLY. No changes were sent. Use -Apply to execute.'
    return
}
if ($needsUpdate -gt 0) {
    throw 'Some existing items need updates. No changes sent. Review and add -UpdateExisting if appropriate.'
}

function Submit-Batches {
    param([string]$Method, [array]$Requests)
    $processed = 0
    for ($i = 0; $i -lt $Requests.Count; $i += $BatchSize) {
        $batch = @($Requests | Select-Object -Skip $i -First $BatchSize)
        $result = Invoke-ZabbixApi -Method $Method -Params $batch
        if (@($result.itemids).Count -ne $batch.Count) {
            throw "Unexpected API result from $Method in batch starting at $i"
        }
        $processed += $batch.Count
        Write-Host "$Method completed: $processed / $($Requests.Count)"
    }
    return $processed
}

$updated = 0
$created = 0
if ($toUpdate.Count -gt 0) { $updated = Submit-Batches -Method 'item.update' -Requests $toUpdate }
if ($toCreate.Count -gt 0) { $created = Submit-Batches -Method 'item.create' -Requests $toCreate }
Write-Host "DONE | Created: $created | Updated: $updated | Skipped: $skipped"
