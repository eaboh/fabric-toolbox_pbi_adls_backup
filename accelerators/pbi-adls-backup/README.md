# Power BI Backup, Restore & Regional Migration

Automates backing up and restoring Power BI workspaces — semantic models (`.abf` via XMLA), reports (`.pbix`), paginated reports (`.rdl`), dataflows (JSON), dashboard metadata, and workspace configuration (roles, capacity assignments).

Two independent toolsets are provided:

| Toolset | Scripts | Purpose |
|---|---|---|
| **XMLA Backup/Restore** | `Backup-PBISemanticModels.ps1`, `Restore-PBISemanticModels.ps1` | XMLA-only `.abf` backup and restore for semantic models |
| **Full Export/Import** | `Export-PBIWorkspace.ps1`, `Import-PBIWorkspace.ps1` | Full workspace export (all artefact types) and manifest-driven import with multi-snapshot support |

---

## Table of Contents

1. [Prerequisites](#prerequisites)
2. [Step-by-Step Setup](#step-by-step-setup)
3. [Project Structure](#project-structure)
4. [Scenarios](#scenarios)
5. [Usage — Full Export](#usage--full-export)
6. [Usage — Full Import](#usage--full-import)
7. [Usage — XMLA Backup](#usage--xmla-backup)
8. [Usage — XMLA Restore](#usage--xmla-restore)
9. [Parameters Reference](#parameters-reference)
10. [Configuration](#configuration)
11. [How Full Export Works](#how-full-export-works)
12. [How Full Import Works](#how-full-import-works)
13. [Logging](#logging)
14. [Troubleshooting](#troubleshooting)
15. [Known Limitations](#known-limitations)

---

## Prerequisites

| # | Requirement | Details |
|---|---|---|
| 1 | **PowerShell 7.0+** | PowerShell 7.x is recommended. Version 5.1 may work but is not tested. |
| 2 | **MicrosoftPowerBIMgmt module** | Provides `Connect-PowerBIServiceAccount`, `Get-PowerBIWorkspace`, `Get-PowerBIDataset`, etc. |
| 3 | **SqlServer module** | Provides `Invoke-ASCmd` for TMSL commands against the XMLA endpoint. |
| 4 | **Az.Storage module** | Required for Import only — used to rename and copy `.abf` files in ADLS Gen2. |
| 5 | **Premium or Fabric capacity** | The XMLA endpoint is only available on Premium Per User (PPU), Premium (P/EM), or Fabric capacities. Pro workspaces can export/import reports and dataflows but not XMLA `.abf` backups. |
| 6 | **ADLS Gen2 storage account** | Must be attached at the tenant level in the Power BI Admin Portal. Hierarchical namespace **must** be enabled. Required for XMLA backup/restore. |
| 7 | **Permissions** | Power BI Service Admin (for `Organization` scope workspace enumeration) **or** workspace-level Admin on each target workspace. |

---

## Step-by-Step Setup

### Step 1 — Install PowerShell 7

```powershell
winget install Microsoft.PowerShell
pwsh --version   # Verify: PowerShell 7.x.x
```

> **Tip:** Always run these scripts in `pwsh` (PowerShell 7), not the legacy `powershell.exe` (5.1).

### Step 2 — Install Required Modules

```powershell
Install-Module -Name MicrosoftPowerBIMgmt -Scope CurrentUser -Force
Install-Module -Name SqlServer -Scope CurrentUser -Force
Install-Module -Name Az.Storage -Scope CurrentUser -Force   # for Import ADLS operations
```

**Verify:**

```powershell
Get-Command Connect-PowerBIServiceAccount   # MicrosoftPowerBIMgmt.Profile
Get-Command Get-PowerBIWorkspace             # MicrosoftPowerBIMgmt.Workspaces
Get-Command Invoke-ASCmd                     # SqlServer
Get-Command Get-AzStorageAccount             # Az.Storage
```

### Step 3 — Configure ADLS Gen2 Storage (Tenant-Level)

1. Open the **Power BI Admin Portal** → **Tenant settings** → enable *"Allow workspace admins to assign workspaces to dataflow storage accounts"*.
2. Go to **Azure connections** → **Tenant-level storage** → **Add connection** → select your ADLS Gen2 storage account.

> The storage account **must** have **Hierarchical namespace** enabled.

### Step 4 — Enable XMLA Read/Write

In the **Admin Portal** → **Capacity settings** → select your capacity → set the XMLA endpoint to **Read Write**.

### Step 5 — Create Your Config File

```powershell
cd accelerators\pbi-adls-backup
Copy-Item config.example.json config.json
# Edit config.json with your values (git-ignored)
```

---

## Project Structure

```
pbi-adls-backup/
├── Export-PBIWorkspace.ps1          # Full workspace export (all artefact types)
├── Import-PBIWorkspace.ps1          # Manifest-driven workspace import
├── Backup-PBISemanticModels.ps1     # XMLA-only semantic model backup
├── Restore-PBISemanticModels.ps1    # XMLA-only semantic model restore
├── PBIBackupHelpers.psm1            # Shared helper module (logging, auth, workspace ops)
├── PBIExportHelpers.psm1            # Export/import helpers (reports, dataflows, ADLS ops)
├── config.example.json              # Example configuration — copy to config.json
├── .gitignore
└── README.md
```

---

## Scenarios

### Scenario 1 — Full Tenant Backup (all workspaces, all artefact types)

Back up every workspace across all capacities. Run Export with no filters:

```powershell
.\Export-PBIWorkspace.ps1
```

This creates `export/20260319_100000/` with a manifest and per-workspace folders containing `.pbix`, `.rdl`, dataflow JSON, dashboard metadata, workspace metadata, and XMLA `.abf` sidecar files. The `.abf` files themselves land in ADLS.

To restore the entire tenant from that snapshot:

```powershell
.\Import-PBIWorkspace.ps1 -ExportPath ".\export" -RunId "20260319_100000"
```

The Import script recreates every workspace, imports all artefacts, restores XMLA models, and syncs role assignments. Workspaces are assigned to whatever capacity they were originally on (from metadata).

### Scenario 2 — Partial Restore (specific workspaces)

Restore only selected workspaces from a full-tenant backup using `-WorkspaceFilter`:

```powershell
.\Import-PBIWorkspace.ps1 `
    -ExportPath ".\export" `
    -RunId "20260319_100000" `
    -WorkspaceFilter "Sales*", "Finance Analytics"
```

Only workspaces matching the patterns are processed. Everything else in the manifest is skipped.

### Scenario 3 — Regional Migration

Your tenant was recreated in a new region (same tenant ID, same AAD principal Object IDs). The old capacities no longer exist.

**Step 1 — Export from the old region** (before the tenant transition):

```powershell
.\Export-PBIWorkspace.ps1
```

**Step 2 — Import into the new region**, redirecting all workspaces to the new capacity:

```powershell
.\Import-PBIWorkspace.ps1 `
    -ExportPath ".\export" `
    -RunId "20260319_100000" `
    -TargetCapacityName "New Region Premium" `
    -ADLSStorageAccountName "mybackupadls" `
    -ADLSResourceGroup "rg-production"
```

`-TargetCapacityName` overrides the capacity stored in metadata. The Import script renames the ADLS workspace folder, copies `.abf` files to a fresh folder, and restores via XMLA.

### Scenario 4 — Multiple Snapshots

Run Export repeatedly to maintain multiple point-in-time backups:

```powershell
.\Export-PBIWorkspace.ps1   # creates export/20260319_100000/
.\Export-PBIWorkspace.ps1   # creates export/20260319_160000/
.\Export-PBIWorkspace.ps1   # creates export/20260320_090000/
```

Each run creates a timestamped RunId subfolder. To restore from any snapshot, specify its RunId:

```powershell
.\Import-PBIWorkspace.ps1 -ExportPath ".\export" -RunId "20260319_160000"
```

### Scenario 5 — Pro-Only Restore (no XMLA)

For workspaces on Pro/shared capacity where XMLA is unavailable, skip the `.abf` restore step:

```powershell
.\Import-PBIWorkspace.ps1 `
    -ExportPath ".\export" `
    -RunId "20260319_100000" `
    -SkipXmlaRestore
```

Reports (`.pbix`) are imported with their embedded models. Dataflows and paginated reports are imported normally.

### Scenario 6 — Single Capacity Backup

Back up only workspaces on a specific capacity:

```powershell
.\Export-PBIWorkspace.ps1 -CapacityFilter "Finance Premium"
```

### Scenario 7 — XMLA-Only Backup (semantic models only)

If you only need `.abf` backups without reports, dataflows, or paginated reports, use the focused Backup/Restore scripts:

```powershell
.\Backup-PBISemanticModels.ps1 -WorkspaceFilter "Sales*"
.\Restore-PBISemanticModels.ps1 -WorkspaceName "Sales Analytics" -AllowOverwrite
```

---

## Usage — Full Export

`Export-PBIWorkspace.ps1` exports all artefact types from workspaces into timestamped snapshot folders.

### All Workspaces

```powershell
.\Export-PBIWorkspace.ps1
```

A browser window opens for Power BI sign-in. After authentication, the script processes all workspaces.

### Filter by Capacity

```powershell
.\Export-PBIWorkspace.ps1 -CapacityFilter "Sales Premium", "Finance*"
```

### Filter by Workspace Name

```powershell
.\Export-PBIWorkspace.ps1 -WorkspaceFilter "Sales*", "Finance*" -ExcludeWorkspaces "Sales Archive"
```

### Skip XMLA Backups

For Pro-only tenants or when you only need reports/dataflows:

```powershell
.\Export-PBIWorkspace.ps1 -IncludeXmlaBackup $false
```

### Preview Mode

```powershell
.\Export-PBIWorkspace.ps1 -WorkspaceFilter "Test*" -WhatIf
```

### Output Structure

Each run creates:

```
export/
└── 20260319_100000/               # RunId subfolder
    ├── manifest.json               # Master index of everything exported
    ├── Sales Analytics/
    │   ├── metadata.json           # Workspace config + role assignments
    │   ├── Reports/
    │   │   └── Sales Dashboard.pbix
    │   ├── PaginatedReports/
    │   │   └── Invoice Report.rdl
    │   ├── Dataflows/
    │   │   └── Sales Pipeline.json
    │   ├── Dashboards/
    │   │   └── dashboards.json     # Tile/source metadata (manual recreation)
    │   └── SemanticModels/
    │       └── Sales Model.abf.meta.json   # Sidecar with .abf filename
    └── Finance Workspace/
        └── ...
```

XMLA `.abf` files land in ADLS under `power-bi-backup/{WorkspaceName}/` with RunId-stamped filenames (e.g. `Sales_Model_20260319_100000.abf`).

---

## Usage — Full Import

`Import-PBIWorkspace.ps1` reads a manifest from a previous export and recreates workspaces with all their artefacts.

### Restore All Workspaces from a Snapshot

```powershell
.\Import-PBIWorkspace.ps1 -ExportPath ".\export" -RunId "20260319_100000"
```

### Restore to a Different Capacity

```powershell
.\Import-PBIWorkspace.ps1 `
    -ExportPath ".\export" `
    -RunId "20260319_100000" `
    -TargetCapacityName "My Premium Capacity"
```

The capacity name is resolved to a GUID at runtime. If the name matches zero or multiple capacities, the script throws with a list of available capacities.

### Restore Specific Workspaces

```powershell
.\Import-PBIWorkspace.ps1 `
    -ExportPath ".\export" `
    -RunId "20260319_100000" `
    -WorkspaceFilter "Sales*"
```

### Restore with ADLS .abf File Handling

For XMLA restores that need ADLS folder management:

```powershell
.\Import-PBIWorkspace.ps1 `
    -ExportPath ".\export" `
    -RunId "20260319_100000" `
    -ADLSStorageAccountName "mybackupsa" `
    -ADLSResourceGroup "rg-production"
```

The script renames the existing `{WorkspaceName}/` folder to `{WorkspaceName}_{RunId}/` in ADLS before creating the new workspace, then copies the RunId-specific `.abf` files back into a fresh `{WorkspaceName}/` folder for XMLA restore.

### Skip XMLA Restore

```powershell
.\Import-PBIWorkspace.ps1 `
    -ExportPath ".\export" `
    -RunId "20260319_100000" `
    -SkipXmlaRestore
```

### Allow Overwriting Existing Artefacts

```powershell
.\Import-PBIWorkspace.ps1 `
    -ExportPath ".\export" `
    -RunId "20260319_100000" `
    -AllowOverwrite
```

### Preview Mode

```powershell
.\Import-PBIWorkspace.ps1 -ExportPath ".\export" -RunId "20260319_100000" -WhatIf
```

---

## Usage — XMLA Backup

`Backup-PBISemanticModels.ps1` backs up semantic models (`.abf` only) via the XMLA endpoint. Use this for focused XMLA-only backup when you don't need reports, dataflows, or paginated reports.

### All Dedicated-Capacity Workspaces

```powershell
.\Backup-PBISemanticModels.ps1
```

### Filter by Capacity / Workspace / Model

```powershell
.\Backup-PBISemanticModels.ps1 `
    -CapacityFilter "Sales Premium" `
    -WorkspaceFilter "Sales*" `
    -DatasetFilter "Revenue Model"
```

### Include Workspace Metadata

```powershell
.\Backup-PBISemanticModels.ps1 -IncludeWorkspaceMetadata
```

---

## Usage — XMLA Restore

`Restore-PBISemanticModels.ps1` restores semantic models from `.abf` files. Three modes:

### Mode 1 — Specific Backup File

```powershell
.\Restore-PBISemanticModels.ps1 `
    -WorkspaceName "Sales Analytics" `
    -DatasetName "Sales Model" `
    -BackupFileName "Sales Model_20260305_140000.abf" `
    -AllowOverwrite
```

### Mode 2 — Single Model (Latest Backup)

```powershell
.\Restore-PBISemanticModels.ps1 `
    -WorkspaceName "Sales Analytics" `
    -DatasetName "Sales Model" `
    -AllowOverwrite
```

Looks up the `.abf` filename from the most recent `Backup_*_successes.csv` in the log directory.

### Mode 3 — Bulk Restore (All Models in Workspace)

```powershell
.\Restore-PBISemanticModels.ps1 `
    -WorkspaceName "Sales Analytics" `
    -AllowOverwrite
```

### Restore with Workspace Metadata

```powershell
.\Restore-PBISemanticModels.ps1 `
    -WorkspaceName "Sales Analytics" `
    -RestoreWorkspaceMetadata `
    -AllowOverwrite
```

---

## Parameters Reference

### Export-PBIWorkspace.ps1

| Parameter | Type | Required | Description |
|---|---|---|---|
| `-ConfigFilePath` | string | No | Path to JSON config file. Default: `./config.json`. |
| `-WorkspaceFilter` | string[] | No | Workspace name patterns to include (wildcards OK). Omit for all. |
| `-ExcludeWorkspaces` | string[] | No | Workspace name patterns to exclude (evaluated before include). |
| `-CapacityFilter` | string[] | No | Capacity display name patterns to include (wildcards OK). Omit for all. |
| `-ExportPath` | string | No | Root export directory. Default: `./export`. Each run creates a timestamped subfolder. |
| `-IncludeXmlaBackup` | bool | No | Include XMLA `.abf` backups. Default: `$true`. Set `$false` for Pro-only tenants. |
| `-DataflowStorageAccountName` | string | No | Display name of the ADLS Gen2 Dataflow Storage Account. |
| `-DatasetFilter` | string[] | No | Semantic model name patterns to include (wildcards OK). |
| `-LogFilePath` | string | No | Path to log file. Default: `./logs/Export_<timestamp>.log`. |
| `-WhatIf` | switch | No | Preview mode — shows what would happen without changes. |

### Import-PBIWorkspace.ps1

| Parameter | Type | Required | Description |
|---|---|---|---|
| `-ConfigFilePath` | string | No | Path to JSON config file. Default: `./config.json`. |
| `-ExportPath` | string | **Yes** | Root export directory (parent of RunId subfolders). |
| `-RunId` | string | **Yes** | Timestamp of the export run to import (e.g. `20260319_100000`). |
| `-TargetCapacityName` | string | No | Display name of the capacity to assign workspaces to. Resolved to GUID at runtime. If omitted, uses the capacity from exported metadata. |
| `-WorkspaceFilter` | string[] | No | Workspace name patterns to import (filters manifest entries). |
| `-DataflowStorageAccountName` | string | No | ADLS Gen2 Dataflow Storage Account name. |
| `-ADLSStorageAccountName` | string | No | Azure Storage Account name for `.abf` file copy operations. |
| `-ADLSContainerName` | string | No | ADLS container name. Default: `power-bi-backup`. |
| `-ADLSResourceGroup` | string | No | Resource group of the ADLS storage account. |
| `-AllowOverwrite` | switch | No | Use `CreateOrOverwrite` conflict mode for `.pbix`/`.rdl` imports. |
| `-SkipXmlaRestore` | switch | No | Skip XMLA `.abf` restore step. |
| `-LogFilePath` | string | No | Path to log file. Default: `./logs/Import_<timestamp>.log`. |
| `-WhatIf` | switch | No | Preview mode — shows what would happen without changes. |

### Backup-PBISemanticModels.ps1

| Parameter | Type | Required | Description |
|---|---|---|---|
| `-ConfigFilePath` | string | No | Path to JSON config file. Default: `./config.json`. |
| `-CapacityFilter` | string[] | No | Capacity display name patterns to include (wildcards OK). |
| `-DataflowStorageAccountName` | string | No | ADLS Gen2 storage account display name. |
| `-WorkspaceFilter` | string[] | No | Workspace name patterns to include. |
| `-ExcludeWorkspaces` | string[] | No | Workspace name patterns to exclude. |
| `-DatasetFilter` | string[] | No | Semantic model name patterns to include. |
| `-IncludeWorkspaceMetadata` | switch | No | Capture workspace metadata to JSON alongside backup. |
| `-LogFilePath` | string | No | Path to log file. Default: `./logs/Backup_<timestamp>.log`. |
| `-WhatIf` | switch | No | Preview mode. |

### Restore-PBISemanticModels.ps1

| Parameter | Type | Required | Description |
|---|---|---|---|
| `-ConfigFilePath` | string | No | Path to JSON config file. Default: `./config.json`. |
| `-WorkspaceName` | string | **Yes** | Target workspace to restore into. |
| `-DatasetName` | string | No | Semantic model name to restore. |
| `-BackupFileName` | string | No | Exact `.abf` filename to restore. |
| `-AllowOverwrite` | switch | No | Overwrite existing model with the same name. |
| `-RestoreWorkspaceMetadata` | switch | No | Restore workspace settings and roles from metadata JSON. |
| `-WorkspaceMetadataPath` | string | No | Path to specific metadata JSON file. |
| `-LogFilePath` | string | No | Path to log file. Default: `./logs/Restore_<timestamp>.log`. |
| `-WhatIf` | switch | No | Preview mode. |

---

## Configuration

All scripts load `config.json` from the script directory (if it exists). CLI parameters **always override** config values.

```powershell
Copy-Item config.example.json config.json
# Edit config.json — this file is git-ignored
```

### Config File Schema

```json
{
  "capacityNames": ["Sales Premium", "Finance*"],
  "dataflowStorageAccountName": "adlsproduction",
  "workspaceFilter": ["Sales*", "Finance*"],
  "excludeWorkspaces": ["*Archive*"],
  "datasetFilter": [],
  "includeWorkspaceMetadata": false,
  "exportPath": "C:/backups/pbi-export",
  "targetCapacityName": "My Premium Capacity",
  "includeXmlaBackup": true,
  "skipXmlaRestore": false,
  "adlsStorageAccountName": "mybackupsa",
  "adlsContainerName": "power-bi-backup",
  "adlsResourceGroup": "rg-production"
}
```

| Key | Type | Used By | Description |
|---|---|---|---|
| `capacityNames` | string[] | Export, Backup | Capacity display name patterns for workspace filtering. |
| `dataflowStorageAccountName` | string | All | ADLS Gen2 Dataflow Storage Account display name. |
| `workspaceFilter` | string[] | Export, Import, Backup | Workspace name patterns to include. |
| `excludeWorkspaces` | string[] | Export, Backup | Workspace name patterns to exclude. |
| `datasetFilter` | string[] | Export, Backup | Semantic model name patterns to include. |
| `includeWorkspaceMetadata` | bool | Backup | Capture workspace metadata during XMLA backup. |
| `exportPath` | string | Export | Root export directory for `Export-PBIWorkspace.ps1`. |
| `targetCapacityName` | string | Import | Target capacity display name for workspace assignment during import. |
| `includeXmlaBackup` | bool | Export | Include XMLA `.abf` backups in export. Default: `true`. |
| `skipXmlaRestore` | bool | Import | Skip XMLA `.abf` restore during import. |
| `adlsStorageAccountName` | string | Import | Azure Storage Account for `.abf` file copy. |
| `adlsContainerName` | string | Import | ADLS container name. Default: `power-bi-backup`. |
| `adlsResourceGroup` | string | Import | Resource group of the ADLS storage account. |

> **Note:** Use forward slashes (`/`) in JSON paths to avoid escape issues (e.g. `C:/backups/pbi-export`).

### Merge Behavior

- CLI parameter provided → **always wins** over config.
- CLI parameter omitted → config value used.
- Neither provided → built-in default applies.
- Use `-ConfigFilePath` to point to a different config file per environment.

---

## How Full Export Works

1. Loads `config.json` and merges with CLI parameters.
2. Creates a timestamped RunId subfolder under `ExportPath` (e.g. `export/20260319_100000/`).
3. Authenticates to Power BI (interactive browser login).
4. Retrieves the ADLS Dataflow Storage Account ID.
5. Fetches all workspaces, then filters by capacity → workspace name → exclude patterns.
6. For each workspace:
   - Exports workspace metadata (name, description, capacity, roles) to `metadata.json`.
   - Downloads each report as `.pbix`.
   - Downloads each paginated report as `.rdl`.
   - Exports each dataflow definition as JSON.
   - Captures dashboard tile metadata as JSON (dashboards cannot be exported via API).
   - If XMLA is enabled and the workspace is on dedicated capacity:
     - Connects the workspace to ADLS.
     - Triggers XMLA backup for each semantic model → `.abf` written to ADLS with RunId-stamped filename.
     - Writes sidecar `.abf.meta.json` with backup details.
7. Writes `manifest.json` to the RunId folder with all exported items.
8. Logs summary with success/failure counts.

---

## How Full Import Works

1. Loads `config.json` and merges with CLI parameters.
2. Validates the RunId subfolder exists under `ExportPath`.
3. Reads `manifest.json` from `{ExportPath}/{RunId}/`.
4. Authenticates to Power BI.
5. If `-TargetCapacityName` is specified, resolves it to a capacity GUID.
6. For each workspace in the manifest (filtered by `-WorkspaceFilter` if set):
   - **Step 1:** Creates or updates the workspace. Assigns to target capacity (override or from metadata).
   - **Step 2:** Imports dataflows (must precede models that reference them).
   - **Step 3:** Imports reports (`.pbix` — creates report + model together).
   - **Step 4:** Imports paginated reports (`.rdl`).
   - **Step 5:** XMLA `.abf` restore (Premium only, skipped with `-SkipXmlaRestore`):
     - Connects workspace to ADLS.
     - Renames existing ADLS `{WorkspaceName}/` → `{WorkspaceName}_{RunId}/`.
     - Copies RunId-specific `.abf` files to fresh `{WorkspaceName}/`.
     - Restores each model via TMSL `restore` command.
   - **Step 6:** Syncs workspace role assignments (additive — never removes users).
   - **Step 7:** Logs dashboard metadata location for manual recreation.
7. **Phase 2 — Cross-workspace report rebind.** After all workspaces are processed, reports that reference a dataset in a different workspace are rebound to the correct dataset by name in the target workspace. Failed rebinds are logged to the failures CSV.
8. Logs summary with success/failure counts and CSV paths.

---

## Logging

All scripts log to both the **console** and a **timestamped log file**.

- **Default location:** `./logs/{Script}_{yyyyMMdd_HHmmss}.log`
- **Override:** `-LogFilePath "C:\your\path\logfile.log"`
- **Format:** `[yyyy-MM-dd HH:mm:ss] [Level] Message`
- **Levels:** `Info`, `Success`, `Warning`, `Error`

CSV summary logs are generated alongside the main log:

| Script | Success CSV | Failure CSV |
|---|---|---|
| `Export-PBIWorkspace` | `Export_<ts>_successes.csv` | `Export_<ts>_failures.csv` |
| `Import-PBIWorkspace` | `Import_<ts>_successes.csv` | `Import_<ts>_failures.csv` |
| `Backup-PBISemanticModels` | `Backup_<ts>_successes.csv` | `Backup_<ts>_failures.csv` |
| `Restore-PBISemanticModels` | `Restore_<ts>_successes.csv` | `Restore_<ts>_failures.csv` |

The `logs/` directory is created automatically and is git-ignored.

---

## Troubleshooting

| # | Issue | Resolution |
|---|---|---|
| 1 | **"Import-BackupConfig is not recognized"** | The `PBIBackupHelpers.psm1` module failed to load. Ensure all `#Requires` modules are installed (see [Prerequisites](#prerequisites)). |
| 2 | **"No Dataflow Storage Accounts found"** | Attach an ADLS Gen2 account in the Power BI Admin Portal → Azure connections → Tenant-level storage. |
| 3 | **403 Forbidden on AssignToDataflowStorage** | Ensure **Admin** access on the workspace. Verify the tenant setting *"Allow workspace admins to assign workspaces to dataflow storage accounts"* is enabled. |
| 4 | **XMLA endpoint connection failed** | Verify: (a) workspace is on Premium/Fabric capacity, (b) XMLA endpoint is set to **Read Write**, (c) workspace name doesn't contain special characters. |
| 5 | **"No capacity found matching name '...'"** | The `-TargetCapacityName` didn't match any capacity. Run `Get-PowerBICapacity -Scope Individual` to list capacities. |
| 6 | **"Multiple capacities match '...'"** | The name pattern is too broad. Use a more specific capacity display name. |
| 7 | **Token expired during long runs** | Use `-WorkspaceFilter` to process subsets in separate runs. The scripts refresh tokens before XMLA operations. |
| 8 | **Bad JSON escape sequence in config** | Use forward slashes in paths (`C:/backups/export`) or double-escape backslashes (`C:\\backups\\export`). |
| 9 | **Export run path not found** | The `-RunId` value doesn't match any subfolder. Check `ls export/` for available RunIds. |
| 10 | **Workspace not on dedicated capacity** | XMLA operations require Premium/PPU/EM/Fabric capacity. Use `-SkipXmlaRestore` for Pro workspaces. |

---

## Known Limitations

1. **Sequential processing.** Workspaces and artefacts are processed one at a time. For large tenants, use filters to run batches.
2. **Dashboards cannot be imported via API.** Dashboard tile metadata is exported as a JSON manifest for manual recreation.
3. **Workspace names with special characters.** The XMLA endpoint URL uses the workspace name directly. Special characters may cause connection failures.
4. **Workspace metadata requires Admin API access.** The Export script calls `/v1.0/myorg/admin/groups/{id}/users`. Your account must be a Power BI Service Administrator.
5. **Role restore is additive.** Missing users are added and mismatched roles are corrected, but existing users are never removed.
6. **XMLA Restore modes 2 & 3 require backup CSVs.** `Restore-PBISemanticModels.ps1` modes 2 and 3 look up `.abf` filenames from `Backup_*_successes.csv` files. If no CSV exists, use Mode 1 with `-BackupFileName`.
7. **Az.Storage required for Import ADLS operations.** The `Import-PBIWorkspace.ps1` script needs `Az.Storage` for ADLS folder rename and `.abf` file copy. If not installed, XMLA restore will skip the ADLS step.
8. **PBIR reports cannot be exported.** Reports saved in PBIR (Power BI Enhanced Report) format are not downloadable via the Power BI REST API export endpoint and will return 404. These reports are logged as skipped in the export manifest. Exporting PBIR reports requires the Fabric `getDefinition` API, which is outside the scope of this tool.
9. **Cross-workspace (thin) reports may not export.** Reports that reference a dataset in another workspace are attempted via the standard Export API. If the API returns 404 (e.g. because the report is in PBIR format), the report is logged as skipped with cross-workspace metadata preserved in the manifest. On import, cross-workspace reports are rebound to the correct dataset via Phase 2 rebind.
