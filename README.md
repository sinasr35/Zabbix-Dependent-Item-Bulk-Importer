# Zabbix Dependent Item Bulk Importer

A reusable, data-driven PowerShell utility for creating **dependent items** in Zabbix using the JSON-RPC API. Define item names, keys, IDs, and optional JSONPath expressions in a CSV file. Run the same script for any host or master item—without editing the API logic.

Designed for Zabbix 7.x, PowerShell 5.1 or 7+, and master items that return JSON arrays.

## Features

- Creates multiple dependent items using batched `item.create` requests.
- Uses an existing master item: **does not create or modify the master**.
- Preserves the item names and keys supplied in the CSV; it does **not** invent or normalize them.
- Accepts a custom JSONPath per item, or generates one from configurable JSON field names.
- Supports string or numeric metric IDs in JSONPath comparisons.
- Supports per-item information types: numeric float (`0`), numeric unsigned (`3`), or text (`4`).
- Previews changes by default; writes only when `-Apply` is explicitly supplied.
- Detects duplicate input keys/IDs and checks for existing Zabbix items.
- Optionally updates names/keys of previously created items with `-UpdateExisting`.
- Changes existing preprocessing **only** with the additional `-AllowPreprocessingChange` option and an exact name/key match.
- Does **not** create triggers, thresholds, or item tags; existing tags are not modified.

## Repository files

```text
.
├── README.md
├── README.fa.md
├── Import-ZabbixDependentItems.ps1
└── metrics.example.csv
```

## Requirements

- Access to a Zabbix 7.x API endpoint, typically `https://your-zabbix.example/api_jsonrpc.php`
- An existing host and master item
- Zabbix API token with permission to read the host and create/update its items
- PowerShell 5.1 or 7+
- A UTF-8 CSV file containing the item definitions

**Security:** Use HTTPS with valid TLS certificates. Supply the API token via the `ZABBIX_API_TOKEN` environment variable rather than committing it to source control.

## 1. Prepare the input CSV

Copy `metrics.example.csv` to `metrics.csv` and edit the rows.

| Column | Required | Meaning |
|---|---|---|
| `MetricID` | Yes | Identifier used in the default JSONPath filter; not automatically added to item keys |
| `ItemName` | Yes | Exact Zabbix item name; preserved as supplied |
| `ItemKey` | Yes | Exact Zabbix item key; must be unique on the host |
| `JSONPath` | Column required; value optional | Use an explicit JSONPath, or leave blank for automatic generation |
| `ValueType` | No | `0` numeric float (default), `3` numeric unsigned, or `4` text |

Example:

```csv
MetricID,ItemName,ItemKey,JSONPath,ValueType
101,Example: Queue Depth,"example[queue,depth]",,0
102,Example: Success Rate,"example[requests,success_rate]","$[?(@.metric_id== '102')].metric_value.first()",0
103,Example: Health State,"example[service,health_state]",,4
```

> **CSV quoting matters:** The Zabbix item keys in this example contain commas, so they **must be surrounded by double quotes** in a comma-separated CSV. Names containing commas or line breaks must likewise be quoted. Save the file as UTF-8.

The script does **not** derive a key from `ItemName`. Apply your team's own convention, such as `prefix[group,metric]` or `prefix[group,metric,period]`, when preparing the CSV. An omitted third key parameter is fine.

## 2. Configure JSONPath

Given a master item output like:

```json
[
  {"metric_id":"101","metric_value":"42"},
  {"metric_id":"102","metric_value":"98.5"},
  {"metric_id":"103","metric_value":"healthy"}
]
```

With these CLI defaults:

```powershell
-IdField 'metric_id' -ValueField 'metric_value' -IdType String
```

A blank `JSONPath` for metric `101` becomes:

```text
$[?(@.metric_id== '101')].metric_value.first()
```

If the identifier is a **JSON number** rather than a JSON string, run with `-IdType Number`, producing:

```text
$[?(@.metric_id== 101)].metric_value.first()
```

For nested JSON or a different schema, enter the complete expression in `JSONPath`. An explicit expression overrides `-IdField`, `-ValueField`, and `-IdType` for that row. The importer installs **one JSONPath preprocessing step** per newly created item.

If no array element matches a filter, preprocessing may make the item unsupported. Test the JSONPath against a representative master-item response before a production import.

## 3. Set the API token

**PowerShell:**

```powershell
$env:ZABBIX_API_TOKEN = 'YOUR_TOKEN'
```

Avoid writing tokens in scripts, CSV files, Git history, or screenshots. You may instead set the variable using your organization's secret-management workflow.

## 4. Preview the import (no changes)

```powershell
.\Import-ZabbixDependentItems.ps1 `
    -ZabbixUrl 'https://your-zabbix.example/api_jsonrpc.php' `
    -HostId 'HOST_ID' `
    -MasterItemId 'MASTER_ITEM_ID' `
    -CsvPath '.\metrics.csv'
```

To additionally check the master item's name:

```powershell
-MasterItemName 'Expected Master Item Name'
```

This queries Zabbix and prints a `CREATE`, `SKIP`, or `NEEDS UPDATE` plan. **No item is created or modified** without `-Apply`.

You can find numeric host and item IDs by opening the corresponding Host and Item forms in Zabbix and checking their URLs, or through the `host.get` and `item.get` APIs.

## 5. Apply the import

Add `-Apply` to the preview command:

```powershell
.\Import-ZabbixDependentItems.ps1 `
    -ZabbixUrl 'https://your-zabbix.example/api_jsonrpc.php' `
    -HostId 'HOST_ID' `
    -MasterItemId 'MASTER_ITEM_ID' `
    -CsvPath '.\metrics.csv' `
    -Apply
```

New items are sent in configurable batches (25 items by default). For example, append `-BatchSize 50` to change the batch size.

If the preview shows existing items needing a name or key change, use `-UpdateExisting` **after reviewing the plan**:

```powershell
.\Import-ZabbixDependentItems.ps1 `
    -ZabbixUrl 'https://your-zabbix.example/api_jsonrpc.php' `
    -HostId 'HOST_ID' `
    -MasterItemId 'MASTER_ITEM_ID' `
    -CsvPath '.\metrics.csv' `
    -Apply -UpdateExisting
```

For the rare case where an existing item's JSONPath must be replaced, supply **both** `-UpdateExisting` and `-AllowPreprocessingChange`. This is allowed only when the old item's key **and** name exactly match the CSV, and it has a single JSONPath preprocessing step. This extra check reduces the risk of reassigning a metric to the wrong item.

## How reconciliation works

1. Validates all CSV rows, duplicate IDs/keys, and the target host/master item.
2. Fetches the target host's items once.
3. Matches existing items by exact key or the corresponding JSONPath on the same master item.
4. Refuses ambiguous matches, cross-master conflicts, and unsupported item types.
5. Plans **CREATE**, **UPDATE**, **SKIP**, or **NEEDS UPDATE** before writing anything.
6. Applies approved updates and creates in batches only with `-Apply`.

Default behavior is deliberately conservative: changing an existing item's JSONPath requires separate explicit permission. Existing item `ValueType` mismatches are rejected rather than silently converted. Inherited items and discovered items are not edited.

### Important limitations

- The importer assumes that the master item already exists and returns a compatible JSON array. It does not collect source data or test source connectivity.
- The default JSONPath builder supports **simple top-level JSON field names**. Use explicit `JSONPath` values for nested structures.
- `ItemKey` values must conform to Zabbix item-key syntax and be unique on the host; the script does not automatically repair invalid keys.
- API writes are **not a transaction spanning batches**. If a later batch fails, earlier successful batches remain applied. Re-run after addressing the error; the importer will skip items it recognizes as already correct.
- A changed key can affect external dashboards, calculated items, and trigger expressions. Review dependencies before applying a rename.
- This project does not create triggers, thresholds, discovery rules, or tags.
- No automatic deletion is performed for items absent from the CSV.

## Troubleshooting

| Message / symptom | Check |
|---|---|
| Missing or unauthorized API token | Set `ZABBIX_API_TOKEN` and verify the user's permissions |
| Host or master not found | Check numeric IDs, permissions, and whether the master belongs to the target host |
| `JSONPath` returns no value | Check JSON field names, letter case, and string vs numeric identifier types |
| `NEEDS UPDATE` | Review the plan; add `-UpdateExisting` only when appropriate |
| Preprocessing differs | Check that the item's key/name and intended metric ID are correct before allowing replacement |
| Key collision | Resolve the conflicting key in the CSV; do not append metric IDs unless that is your chosen naming policy |
| Unsupported item | Check that the extracted result is compatible with `ValueType` |

## Official references

- [Zabbix API: item.create](https://www.zabbix.com/documentation/7.4/en/manual/api/reference/item/create)
- [Zabbix API: item.update](https://www.zabbix.com/documentation/7.4/en/manual/api/reference/item/update)
- [Zabbix API: item.get](https://www.zabbix.com/documentation/7.4/en/manual/api/reference/item/get)
- [Zabbix API: item object and preprocessing](https://www.zabbix.com/documentation/7.4/en/manual/api/reference/item/object)
- [Zabbix JSONPath functionality](https://www.zabbix.com/documentation/7.4/en/manual/config/items/preprocessing/jsonpath_functionality)

## License

Add a license file appropriate for your organization's redistribution policy before publishing under an open-source license.
