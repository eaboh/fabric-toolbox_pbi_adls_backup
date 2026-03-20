#Requires -Modules MicrosoftPowerBIMgmt.Profile, MicrosoftPowerBIMgmt.Workspaces, MicrosoftPowerBIMgmt.Data, SqlServer

<#
.SYNOPSIS
    Imports Power BI workspace artefacts from a previous export for regional migration.

.DESCRIPTION
    Reads a manifest.json produced by Export-PBIWorkspace.ps1 and recreates workspaces
    with all their artefacts in the following order:

    1. Create/update workspace and assign to capacity
    2. Import dataflows (must precede models that reference them)
    3. Import reports (.pbix — creates report + model together)
    4. Import paginated reports (.rdl)
    5. XMLA .abf restore (Premium only) — renames the old ADLS workspace folder
       to {WorkspaceName}_{RunId}/, copies the RunId-specific .abf files to a
       fresh {WorkspaceName}/ folder, then restores via XMLA
    6. Restore workspace role assignments
    7. Log dashboard manifest location for manual recreation

    XMLA restore is optional (can be skipped with -SkipXmlaRestore). For Pro
    workspaces, only .pbix import is performed (no XMLA).

    The -RunId parameter selects which backup snapshot to import from.
    The manifest and all artefact files are read from {ExportPath}/{RunId}/.

.PARAMETER ConfigFilePath
    Path to a JSON configuration file. Defaults to ./config.json.

.PARAMETER ExportPath
    Root export directory. The script reads from {ExportPath}/{RunId}/.

.PARAMETER RunId
    Timestamp identifier of the export run to restore (e.g. 20250101_120000).
    Corresponds to the subfolder created by Export-PBIWorkspace.ps1.

.PARAMETER TargetCapacityName
    Display name of the target capacity to assign workspaces to. Resolved to a
    GUID at runtime via Get-PowerBICapacity. If omitted, workspaces are created
    without capacity assignment (Pro workspace behavior).

.PARAMETER WorkspaceFilter
    Workspace name patterns (wildcards) to import. Filters the manifest entries.

.PARAMETER DataflowStorageAccountName
    Display name of the ADLS Gen2 Dataflow Storage Account (for XMLA ADLS attachment).

.PARAMETER ADLSStorageAccountName
    Name of the Azure Storage Account for .abf file copy.

.PARAMETER ADLSContainerName
    ADLS Gen2 container name. Defaults to "power-bi-backup".

.PARAMETER ADLSResourceGroup
    Resource group of the ADLS storage account.

.PARAMETER AllowOverwrite
    Whether to use CreateOrOverwrite conflict mode for .pbix/.rdl imports.

.PARAMETER SkipXmlaRestore
    Skip XMLA .abf restore step (useful if ADLS is unavailable or data will be refreshed).

.PARAMETER LogFilePath
    Path to a log file. Defaults to ./logs/Import_<timestamp>.log.

.EXAMPLE
    .\Import-PBIWorkspace.ps1 -ExportPath "C:\migration\export" -RunId "20250101_120000" -TargetCapacityName "My Premium Capacity"

.EXAMPLE
    .\Import-PBIWorkspace.ps1 -ExportPath ".\export" -RunId "20250101_120000" -SkipXmlaRestore -WhatIf
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ConfigFilePath,

    [Parameter(Mandatory)]
    [string]$ExportPath,

    [Parameter(Mandatory)]
    [string]$RunId,

    [string]$TargetCapacityName,

    [string[]]$WorkspaceFilter,

    [string]$DataflowStorageAccountName,

    [string]$ADLSStorageAccountName,

    [string]$ADLSContainerName,

    [string]$ADLSResourceGroup,

    [switch]$AllowOverwrite,

    [switch]$SkipXmlaRestore,

    [string]$LogFilePath
)

# --- Setup ---
$ErrorActionPreference = "Stop"
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
Import-Module (Join-Path $scriptDir "PBIBackupHelpers.psm1") -Force
Import-Module (Join-Path $scriptDir "PBIExportHelpers.psm1") -Force

# --- Load Config ---
if (-not $ConfigFilePath) {
    $ConfigFilePath = Join-Path $scriptDir "config.json"
}
$config = Import-BackupConfig -Path $ConfigFilePath

$boundParams = $PSBoundParameters

if (-not $boundParams.ContainsKey('TargetCapacityName') -and $config.targetCapacityName) {
    $TargetCapacityName = $config.targetCapacityName
}
if (-not $boundParams.ContainsKey('DataflowStorageAccountName') -and $config.dataflowStorageAccountName) {
    $DataflowStorageAccountName = $config.dataflowStorageAccountName
}
if (-not $boundParams.ContainsKey('ADLSStorageAccountName') -and $config.adlsStorageAccountName) {
    $ADLSStorageAccountName = $config.adlsStorageAccountName
}
if (-not $boundParams.ContainsKey('ADLSContainerName') -and $config.adlsContainerName) {
    $ADLSContainerName = $config.adlsContainerName
}
if (-not $boundParams.ContainsKey('ADLSResourceGroup') -and $config.adlsResourceGroup) {
    $ADLSResourceGroup = $config.adlsResourceGroup
}
if (-not $boundParams.ContainsKey('SkipXmlaRestore') -and $config.skipXmlaRestore -eq $true) {
    $SkipXmlaRestore = [switch]::new($true)
}
if (-not $boundParams.ContainsKey('WorkspaceFilter') -and $config.workspaceFilter) {
    $WorkspaceFilter = @($config.workspaceFilter)
}

if (-not $ADLSContainerName) {
    $ADLSContainerName = "power-bi-backup"
}

# Resolve the RunId subfolder
$ImportRunPath = Join-Path $ExportPath $RunId
if (-not (Test-Path $ImportRunPath)) {
    throw "Export run path not found: $ImportRunPath. Verify the RunId '$RunId' is correct."
}

$logTimestamp = Get-Date -Format "yyyyMMdd_HHmmss"
if (-not $LogFilePath) {
    $logDir = if ($config.logDirectory) { $config.logDirectory } else { Join-Path $scriptDir "logs" }
    $LogFilePath = Join-Path $logDir ("Import_{0}.log" -f $logTimestamp)
}
else {
    $logDir = Split-Path -Path $LogFilePath -Parent
}

$SuccessLogPath = Join-Path $logDir ("Import_{0}_successes.csv" -f $logTimestamp)
$FailureLogPath = Join-Path $logDir ("Import_{0}_failures.csv" -f $logTimestamp)

if ($logDir -and -not (Test-Path $logDir)) {
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
}
Set-Content -Path $SuccessLogPath -Value '"Workspace","ArtifactType","ArtifactName","Details"'
Set-Content -Path $FailureLogPath -Value '"Workspace","ArtifactType","ArtifactName","Error"'

$nameConflict = if ($AllowOverwrite) { 'CreateOrOverwrite' } else { 'Abort' }

# --- Counters ---
$totalWorkspaces = 0
$totalSuccess = 0
$totalFailed = 0

# --- Read Manifest ---
Write-Log -Message "=== Power BI Workspace Import ===" -Level Info -LogFilePath $LogFilePath

$manifest = Import-ExportManifest -ExportPath $ImportRunPath
Write-Log -Message "Manifest loaded. RunId: $($manifest.runId), Workspaces: $($manifest.workspaces.Count)" -Level Info -LogFilePath $LogFilePath

# --- Authenticate ---
Write-Log -Message "Authenticating to Power BI Service..." -Level Info -LogFilePath $LogFilePath
$token = Connect-PBIServiceAuthenticated
Write-Log -Message "Authentication successful." -Level Success -LogFilePath $LogFilePath

# --- Resolve Target Capacity Name -> ID ---
$TargetCapacityId = $null
if ($TargetCapacityName) {
    Write-Log -Message "Resolving target capacity name '$TargetCapacityName'..." -Level Info -LogFilePath $LogFilePath
    $resolvedIds = Get-CapacityIdsByName -CapacityFilter @($TargetCapacityName) -LogFilePath $LogFilePath

    if (-not $resolvedIds -or @($resolvedIds).Count -eq 0) {
        throw "No capacity found matching name '$TargetCapacityName'. Use Get-PowerBICapacity to list available capacities."
    }
    if (@($resolvedIds).Count -gt 1) {
        $allCaps = Get-PowerBICapacity -Scope Organization | Where-Object {
            foreach ($p in @($TargetCapacityName)) { if ($_.DisplayName -like $p) { return $true } }
        } | ForEach-Object { "  - $($_.DisplayName) ($($_.Id))" }
        throw "Multiple capacities match '$TargetCapacityName'. Be more specific:`n$($allCaps -join "`n")"
    }
    $TargetCapacityId = @($resolvedIds)[0]
    Write-Log -Message "Resolved capacity '$TargetCapacityName' -> $TargetCapacityId" -Level Success -LogFilePath $LogFilePath
}

# --- Get Dataflow Storage ---
$dataflowStorageId = $null
if (-not $SkipXmlaRestore) {
    Write-Log -Message "Retrieving tenant Dataflow Storage Account..." -Level Info -LogFilePath $LogFilePath
    $storageParams = @{ LogFilePath = $LogFilePath }
    if ($DataflowStorageAccountName) {
        $storageParams['StorageAccountName'] = $DataflowStorageAccountName
    }
    try {
        $dataflowStorageId = Get-TenantDataflowStorageId @storageParams
    }
    catch {
        Write-Log -Message "Could not retrieve Dataflow Storage: $($_.Exception.Message). XMLA restore will be limited." -Level Warning -LogFilePath $LogFilePath
    }
}

# --- ADLS Storage Context ---
$adlsContext = $null
if (-not $SkipXmlaRestore -and $ADLSStorageAccountName) {
    Write-Log -Message "Connecting to ADLS Storage Account '$ADLSStorageAccountName'..." -Level Info -LogFilePath $LogFilePath
    try {
        if ($ADLSResourceGroup) {
            $storageAccount = Get-AzStorageAccount -ResourceGroupName $ADLSResourceGroup -Name $ADLSStorageAccountName -ErrorAction Stop
            $adlsContext = $storageAccount.Context
        }
        else {
            $adlsContext = New-AzStorageContext -StorageAccountName $ADLSStorageAccountName -UseConnectedAccount -ErrorAction Stop
        }
        Write-Log -Message "ADLS storage context established." -Level Success -LogFilePath $LogFilePath
    }
    catch {
        Write-Log -Message "Failed to connect to ADLS: $($_.Exception.Message). .abf file copy will be skipped." -Level Warning -LogFilePath $LogFilePath
    }
}

# --- Helper: Log Success/Failure ---
function Write-ImportCSV {
    param(
        [string]$Type, # Success or Failure
        [string]$WsName,
        [string]$ArtifactType,
        [string]$ArtifactName,
        [string]$Detail
    )
    $eWs = $WsName -replace '"', '""'
    $eType = $ArtifactType -replace '"', '""'
    $eName = $ArtifactName -replace '"', '""'
    $eDetail = $Detail -replace '"', '""'
    $line = '"' + $eWs + '","' + $eType + '","' + $eName + '","' + $eDetail + '"'
    if ($Type -eq 'Success') {
        Add-Content -Path $script:SuccessLogPath -Value $line
        $script:totalSuccess++
    }
    else {
        Add-Content -Path $script:FailureLogPath -Value $line
        $script:totalFailed++
    }
}

# --- Pending cross-workspace rebinds (processed in Phase 2) ---
$crossWorkspaceRebinds = @()

# --- Process Workspaces ---
foreach ($wsEntry in $manifest.workspaces) {

    # Apply workspace filter
    if ($WorkspaceFilter -and $WorkspaceFilter.Count -gt 0) {
        $matched = $false
        foreach ($pattern in $WorkspaceFilter) {
            if ($wsEntry.workspaceName -like $pattern) {
                $matched = $true
                break
            }
        }
        if (-not $matched) {
            Write-Log -Message "Skipping workspace '$($wsEntry.workspaceName)' (filtered out)." -Level Info -LogFilePath $LogFilePath
            continue
        }
    }

    $totalWorkspaces++
    $wsName = $wsEntry.workspaceName
    $wsSafeDir = $wsName -replace '[<>:"/\\|?*]', '_'
    $wsExportDir = Join-Path $ImportRunPath $wsSafeDir

    Write-Log -Message "--- Importing Workspace: $wsName ---" -Level Info -LogFilePath $LogFilePath

    # === Step 1: Create/Update Workspace ===
    $workspace = $null
    if ($PSCmdlet.ShouldProcess($wsName, "Create or update workspace")) {
        # Load workspace metadata from export
        $metadataFile = $wsEntry.metadataFile
        $wsMeta = $null
        if ($metadataFile) {
            $metaPath = Join-Path $wsExportDir $metadataFile
            if (Test-Path $metaPath) {
                $wsMeta = Get-Content -Path $metaPath -Raw | ConvertFrom-Json
            }
        }

        if ($wsMeta) {
            # Optionally override capacity
            if ($TargetCapacityId -and $wsMeta.PSObject.Properties['capacityId']) {
                $wsMeta.capacityId = $TargetCapacityId
            }
            elseif ($TargetCapacityId) {
                $wsMeta | Add-Member -NotePropertyName 'capacityId' -NotePropertyValue $TargetCapacityId -Force
            }

            New-OrUpdateWorkspace -WorkspaceMetadata $wsMeta -LogFilePath $LogFilePath
        }
        else {
            # Fallback: create workspace by name via API
            Write-Log -Message "  No metadata file found. Creating workspace '$wsName' via API..." -Level Info -LogFilePath $LogFilePath
            try {
                $body = @{ name = $wsName } | ConvertTo-Json
                $createResult = Invoke-PowerBIRestMethod -Url "https://api.powerbi.com/v1.0/myorg/groups" -Method Post -Body $body -ContentType "application/json" | ConvertFrom-Json
                Write-Log -Message "  Created workspace '$wsName' (ID: $($createResult.id))." -Level Success -LogFilePath $LogFilePath

                if ($TargetCapacityId) {
                    $capacityBody = @{ capacityId = $TargetCapacityId } | ConvertTo-Json
                    Invoke-PowerBIRestMethod -Url "https://api.powerbi.com/v1.0/myorg/groups/$($createResult.id)/AssignToCapacity" -Method Post -Body $capacityBody -ContentType "application/json" | Out-Null
                    Write-Log -Message "  Assigned workspace to capacity $TargetCapacityId." -Level Success -LogFilePath $LogFilePath
                }
            }
            catch {
                Write-Log -Message "  Failed to create workspace '$wsName': $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
                Write-ImportCSV -Type Failure -WsName $wsName -ArtifactType 'Workspace' -ArtifactName $wsName -Detail $_.Exception.Message
                continue
            }
        }

        # Look up workspace to get ID
        $workspace = Get-PowerBIWorkspace -Scope Organization -Name $wsName
        if (-not $workspace) {
            Write-Log -Message "  Could not find workspace '$wsName' after creation. Skipping." -Level Error -LogFilePath $LogFilePath
            Write-ImportCSV -Type Failure -WsName $wsName -ArtifactType 'Workspace' -ArtifactName $wsName -Detail 'Workspace not found after creation'
            continue
        }

        Write-ImportCSV -Type Success -WsName $wsName -ArtifactType 'Workspace' -ArtifactName $wsName -Detail "ID: $($workspace.Id)"
    }

    if (-not $workspace) {
        $workspace = Get-PowerBIWorkspace -Scope Organization -Name $wsName
        if (-not $workspace) { continue }
    }

    $workspaceId = $workspace.Id

    # === Step 2: Import Dataflows ===
    if ($wsEntry.dataflows -and $wsEntry.dataflows.Count -gt 0) {
        Write-Log -Message "  Importing $($wsEntry.dataflows.Count) dataflow(s)..." -Level Info -LogFilePath $LogFilePath
        foreach ($dfEntry in $wsEntry.dataflows) {
            $dfFile = Join-Path $wsExportDir $dfEntry.file
            if (-not (Test-Path $dfFile)) {
                Write-Log -Message "    Dataflow file not found: $dfFile" -Level Error -LogFilePath $LogFilePath
                Write-ImportCSV -Type Failure -WsName $wsName -ArtifactType 'Dataflow' -ArtifactName $dfEntry.name -Detail "File not found: $($dfEntry.file)"
                continue
            }

            if ($PSCmdlet.ShouldProcess("$($dfEntry.name) in $wsName", "Import dataflow")) {
                $result = Import-PBIDataflowFile `
                    -WorkspaceId $workspaceId `
                    -FilePath $dfFile `
                    -DisplayName $dfEntry.name `
                    -LogFilePath $LogFilePath

                if ($result) {
                    Write-ImportCSV -Type Success -WsName $wsName -ArtifactType 'Dataflow' -ArtifactName $dfEntry.name -Detail 'Imported'
                }
                else {
                    Write-ImportCSV -Type Failure -WsName $wsName -ArtifactType 'Dataflow' -ArtifactName $dfEntry.name -Detail 'Import returned null'
                }
            }
        }
    }

    # === Step 3: Import Reports (.pbix) ===
    if ($wsEntry.reports -and $wsEntry.reports.Count -gt 0) {
        Write-Log -Message "  Importing $($wsEntry.reports.Count) report(s)..." -Level Info -LogFilePath $LogFilePath
        foreach ($rptEntry in $wsEntry.reports) {
            # Skip reports that were not exported (metadata-only entries)
            if ($rptEntry.skipped) {
                Write-Log -Message "    Skipping report '$($rptEntry.name)': $($rptEntry.skipReason)" -Level Warning -LogFilePath $LogFilePath
                Write-ImportCSV -Type Failure -WsName $wsName -ArtifactType 'Report' -ArtifactName $rptEntry.name -Detail "Skipped: $($rptEntry.skipReason)"
                continue
            }

            $rptFile = Join-Path $wsExportDir $rptEntry.file
            if (-not (Test-Path $rptFile)) {
                Write-Log -Message "    Report file not found: $rptFile" -Level Error -LogFilePath $LogFilePath
                Write-ImportCSV -Type Failure -WsName $wsName -ArtifactType 'Report' -ArtifactName $rptEntry.name -Detail "File not found: $($rptEntry.file)"
                continue
            }

            if ($PSCmdlet.ShouldProcess("$($rptEntry.name) in $wsName", "Import report (.pbix)")) {
                $result = Import-PBIReportFile `
                    -WorkspaceId $workspaceId `
                    -FilePath $rptFile `
                    -DisplayName $rptEntry.name `
                    -NameConflict $nameConflict `
                    -LogFilePath $LogFilePath

                if ($result) {
                    Write-ImportCSV -Type Success -WsName $wsName -ArtifactType 'Report' -ArtifactName $rptEntry.name -Detail 'Imported'

                    # Track cross-workspace reports for Phase 2 rebind
                    if ($rptEntry.crossWorkspace) {
                        $newReportId = $null
                        $orphanDatasetId = $null
                        if ($result.reports -and $result.reports.Count -gt 0) {
                            $newReportId = $result.reports[0].id
                        }
                        if ($result.datasets -and $result.datasets.Count -gt 0) {
                            $orphanDatasetId = $result.datasets[0].id
                        }

                        $crossWorkspaceRebinds += [PSCustomObject]@{
                            workspaceId          = $workspaceId
                            workspaceName        = $wsName
                            newReportId          = $newReportId
                            reportName           = $rptEntry.name
                            orphanDatasetId      = $orphanDatasetId
                            datasetName          = $rptEntry.datasetName
                            datasetWorkspaceName = $rptEntry.datasetWorkspaceName
                        }
                        Write-Log -Message "    Queued cross-workspace rebind for '$($rptEntry.name)' (Phase 2)." -Level Info -LogFilePath $LogFilePath
                    }
                }
                else {
                    Write-ImportCSV -Type Failure -WsName $wsName -ArtifactType 'Report' -ArtifactName $rptEntry.name -Detail 'Import returned null'
                }
            }
        }
    }

    # === Step 4: Import Paginated Reports (.rdl) ===
    if ($wsEntry.paginatedReports -and $wsEntry.paginatedReports.Count -gt 0) {
        Write-Log -Message "  Importing $($wsEntry.paginatedReports.Count) paginated report(s)..." -Level Info -LogFilePath $LogFilePath
        foreach ($pRptEntry in $wsEntry.paginatedReports) {
            $pRptFile = Join-Path $wsExportDir $pRptEntry.file
            if (-not (Test-Path $pRptFile)) {
                Write-Log -Message "    Paginated report file not found: $pRptFile" -Level Error -LogFilePath $LogFilePath
                Write-ImportCSV -Type Failure -WsName $wsName -ArtifactType 'PaginatedReport' -ArtifactName $pRptEntry.name -Detail "File not found: $($pRptEntry.file)"
                continue
            }

            if ($PSCmdlet.ShouldProcess("$($pRptEntry.name) in $wsName", "Import paginated report (.rdl)")) {
                $result = Import-PBIPaginatedReportFile `
                    -WorkspaceId $workspaceId `
                    -FilePath $pRptFile `
                    -DisplayName $pRptEntry.name `
                    -NameConflict $nameConflict `
                    -LogFilePath $LogFilePath

                if ($result) {
                    Write-ImportCSV -Type Success -WsName $wsName -ArtifactType 'PaginatedReport' -ArtifactName $pRptEntry.name -Detail 'Imported'
                }
                else {
                    Write-ImportCSV -Type Failure -WsName $wsName -ArtifactType 'PaginatedReport' -ArtifactName $pRptEntry.name -Detail 'Import returned null'
                }
            }
        }
    }

    # === Step 5: XMLA .abf Restore (Premium only) ===
    if (-not $SkipXmlaRestore -and $wsEntry.semanticModels -and $wsEntry.semanticModels.Count -gt 0 -and $workspace.IsOnDedicatedCapacity) {
        Write-Log -Message "  XMLA .abf restore for $($wsEntry.semanticModels.Count) model(s)..." -Level Info -LogFilePath $LogFilePath

        # Connect workspace to ADLS (creates fresh workspace folder)
        if ($dataflowStorageId -and $PSCmdlet.ShouldProcess($wsName, "Assign Dataflow Storage for XMLA restore")) {
            Connect-WorkspaceToDataflowStorage `
                -WorkspaceId $workspaceId `
                -WorkspaceName $wsName `
                -DataflowStorageId $dataflowStorageId `
                -LogFilePath $LogFilePath
        }

        # Rename existing ADLS workspace folder to avoid collision, then copy .abf files
        if ($adlsContext) {
            if ($PSCmdlet.ShouldProcess("$wsName/ -> ${wsName}_${RunId}/", "Rename ADLS backup folder")) {
                try {
                    $renamedPrefix = Rename-ADLSBackupFolder `
                        -StorageAccountName $ADLSStorageAccountName `
                        -ContainerName $ADLSContainerName `
                        -WorkspaceName $wsName `
                        -RunId $RunId `
                        -StorageContext $adlsContext `
                        -LogFilePath $LogFilePath
                }
                catch {
                    Write-Log -Message "  ADLS folder rename failed: $($_.Exception.Message). Will attempt copy from original folder." -Level Warning -LogFilePath $LogFilePath
                    $renamedPrefix = "$wsName/"
                }
            }

            $sourcePrefix = if ($renamedPrefix) { $renamedPrefix } else { "${wsName}_${RunId}/" }
            if ($PSCmdlet.ShouldProcess("$sourcePrefix -> $wsName/", "Copy .abf files in ADLS")) {
                try {
                    Copy-ADLSBackupFiles `
                        -ContainerName $ADLSContainerName `
                        -SourcePrefix $sourcePrefix `
                        -WorkspaceName $wsName `
                        -StorageContext $adlsContext `
                        -LogFilePath $LogFilePath
                }
                catch {
                    Write-Log -Message "  ADLS copy failed: $($_.Exception.Message). XMLA restore may fail." -Level Warning -LogFilePath $LogFilePath
                }
            }
        }

        # Refresh token and build XMLA connection
        $token = Get-PBIAccessTokenString
        $xmlaEndpoint = "powerbi://api.powerbi.com/v1.0/myorg/$wsName"
        $connectionString = "DataSource=$xmlaEndpoint;Password=$token;"

        foreach ($modelEntry in $wsEntry.semanticModels) {
            if ($PSCmdlet.ShouldProcess("$($modelEntry.name) in $wsName", "XMLA Restore")) {
                $escapedName = $modelEntry.name -replace '\\', '\\\\' -replace '"', '\"'
                $escapedFile = $modelEntry.backupFileName -replace '\\', '\\\\' -replace '"', '\"'

                $tmsl = @"
{
  "restore": {
    "database": "$escapedName",
    "file": "$escapedFile",
    "allowOverwrite": true
  }
}
"@

                try {
                    Write-Log -Message "    Restoring model '$($modelEntry.name)' from '$($modelEntry.backupFileName)'..." -Level Info -LogFilePath $LogFilePath
                    $result = Invoke-ASCmd -ConnectionString $connectionString -Query $tmsl -ErrorAction Stop

                    if ($result -match '<Error.*?Description="([^"]*)"') {
                        Write-Log -Message "    XMLA error restoring '$($modelEntry.name)': $($Matches[1])" -Level Error -LogFilePath $LogFilePath
                        Write-ImportCSV -Type Failure -WsName $wsName -ArtifactType 'SemanticModel' -ArtifactName $modelEntry.name -Detail $Matches[1]
                    }
                    else {
                        Write-Log -Message "    Restore successful: $($modelEntry.name)" -Level Success -LogFilePath $LogFilePath
                        Write-ImportCSV -Type Success -WsName $wsName -ArtifactType 'SemanticModel' -ArtifactName $modelEntry.name -Detail "Restored from $($modelEntry.backupFileName)"
                    }
                }
                catch {
                    Write-Log -Message "    Failed to restore '$($modelEntry.name)': $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
                    Write-ImportCSV -Type Failure -WsName $wsName -ArtifactType 'SemanticModel' -ArtifactName $modelEntry.name -Detail $_.Exception.Message
                }
            }
        }
    }

    # === Step 6: Restore Workspace Roles ===
    if ($wsMeta -and $PSCmdlet.ShouldProcess($wsName, "Restore workspace role assignments")) {
        try {
            Sync-WorkspaceUsers -WorkspaceMetadata $wsMeta -LogFilePath $LogFilePath
            Write-Log -Message "  Workspace roles synced." -Level Success -LogFilePath $LogFilePath
        }
        catch {
            Write-Log -Message "  Failed to sync workspace roles: $($_.Exception.Message)" -Level Warning -LogFilePath $LogFilePath
        }
    }

    # === Step 7: Dashboard Info ===
    if ($wsEntry.dashboardManifest) {
        $dashManifestPath = Join-Path $wsExportDir $wsEntry.dashboardManifest
        if (Test-Path $dashManifestPath) {
            Write-Log -Message "  Dashboard metadata exported to: $dashManifestPath" -Level Info -LogFilePath $LogFilePath
            Write-Log -Message "  NOTE: Dashboards cannot be imported via API. Use the manifest for manual recreation." -Level Warning -LogFilePath $LogFilePath
        }
    }
}

# === Phase 2: Cross-Workspace Report Rebind ===
if ($crossWorkspaceRebinds.Count -gt 0) {
    Write-Log -Message "=== Phase 2: Rebinding $($crossWorkspaceRebinds.Count) cross-workspace report(s) ===" -Level Info -LogFilePath $LogFilePath

    foreach ($rebind in $crossWorkspaceRebinds) {
        if (-not $rebind.newReportId) {
            Write-Log -Message "  Skipping rebind for '$($rebind.reportName)': no report ID captured from import." -Level Warning -LogFilePath $LogFilePath
            Write-ImportCSV -Type Failure -WsName $rebind.workspaceName -ArtifactType 'RebindCrossWS' -ArtifactName $rebind.reportName -Detail 'No report ID from import'
            continue
        }

        # Find the target workspace by name
        $targetWs = $null
        try {
            $targetWs = Get-PowerBIWorkspace -Scope Organization -Name $rebind.datasetWorkspaceName
        }
        catch {
            Write-Log -Message "  Could not find workspace '$($rebind.datasetWorkspaceName)': $($_.Exception.Message)" -Level Warning -LogFilePath $LogFilePath
        }

        if (-not $targetWs) {
            Write-Log -Message "  Cannot rebind '$($rebind.reportName)' — workspace '$($rebind.datasetWorkspaceName)' not found. Import that workspace first or rebind manually." -Level Warning -LogFilePath $LogFilePath
            Write-ImportCSV -Type Failure -WsName $rebind.workspaceName -ArtifactType 'RebindCrossWS' -ArtifactName $rebind.reportName -Detail "Target workspace '$($rebind.datasetWorkspaceName)' not found"
            continue
        }

        # Find the dataset by name in the target workspace
        $targetDatasetId = $null
        try {
            $dsResult = Invoke-PowerBIRestMethod -Url "https://api.powerbi.com/v1.0/myorg/groups/$($targetWs.Id)/datasets" -Method Get | ConvertFrom-Json
            $matchingDs = $dsResult.value | Where-Object { $_.name -eq $rebind.datasetName } | Select-Object -First 1
            if ($matchingDs) {
                $targetDatasetId = $matchingDs.id
            }
        }
        catch {
            Write-Log -Message "  Failed to enumerate datasets in '$($rebind.datasetWorkspaceName)': $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
        }

        if (-not $targetDatasetId) {
            Write-Log -Message "  Cannot rebind '$($rebind.reportName)' — dataset '$($rebind.datasetName)' not found in workspace '$($rebind.datasetWorkspaceName)'." -Level Warning -LogFilePath $LogFilePath
            Write-ImportCSV -Type Failure -WsName $rebind.workspaceName -ArtifactType 'RebindCrossWS' -ArtifactName $rebind.reportName -Detail "Dataset '$($rebind.datasetName)' not found in '$($rebind.datasetWorkspaceName)'"
            continue
        }

        # Rebind the imported report
        if ($PSCmdlet.ShouldProcess("$($rebind.reportName) in $($rebind.workspaceName)", "Rebind to '$($rebind.datasetName)' in '$($rebind.datasetWorkspaceName)'")) {
            try {
                $rebindBody = @{ datasetId = $targetDatasetId } | ConvertTo-Json
                Invoke-PowerBIRestMethod -Url "https://api.powerbi.com/v1.0/myorg/groups/$($rebind.workspaceId)/reports/$($rebind.newReportId)/Rebind" `
                    -Method Post -Body $rebindBody -ContentType "application/json" -ErrorAction Stop
                Write-Log -Message "  Rebound '$($rebind.reportName)' to dataset '$($rebind.datasetName)' in '$($rebind.datasetWorkspaceName)'." -Level Success -LogFilePath $LogFilePath
                Write-ImportCSV -Type Success -WsName $rebind.workspaceName -ArtifactType 'RebindCrossWS' -ArtifactName $rebind.reportName -Detail "Rebound to $targetDatasetId"
            }
            catch {
                Write-Log -Message "  Failed to rebind '$($rebind.reportName)': $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
                Write-ImportCSV -Type Failure -WsName $rebind.workspaceName -ArtifactType 'RebindCrossWS' -ArtifactName $rebind.reportName -Detail $_.Exception.Message
                continue
            }

            # Delete the orphaned embedded dataset
            if ($rebind.orphanDatasetId) {
                try {
                    Invoke-PowerBIRestMethod -Url "https://api.powerbi.com/v1.0/myorg/groups/$($rebind.workspaceId)/datasets/$($rebind.orphanDatasetId)" `
                        -Method Delete -ErrorAction Stop
                    Write-Log -Message "  Deleted orphaned dataset from '$($rebind.workspaceName)'." -Level Info -LogFilePath $LogFilePath
                }
                catch {
                    Write-Log -Message "  Warning: Could not delete orphaned dataset: $($_.Exception.Message)" -Level Warning -LogFilePath $LogFilePath
                }
            }
        }
    }

    Write-Log -Message "=== Phase 2 Complete ===" -Level Info -LogFilePath $LogFilePath
}

# --- Summary ---
Write-Log -Message "=== Import Summary ===" -Level Info -LogFilePath $LogFilePath
Write-Log -Message "  Workspaces processed: $totalWorkspaces" -Level Info -LogFilePath $LogFilePath
Write-Log -Message "  Total succeeded:      $totalSuccess" -Level Success -LogFilePath $LogFilePath
Write-Log -Message "  Total failed:         $totalFailed" -Level $(if ($totalFailed -gt 0) { "Error" } else { "Info" }) -LogFilePath $LogFilePath
Write-Log -Message "  Success log: $SuccessLogPath" -Level Info -LogFilePath $LogFilePath
Write-Log -Message "  Failure log: $FailureLogPath" -Level Info -LogFilePath $LogFilePath
Write-Log -Message "=== Import Complete ===" -Level Info -LogFilePath $LogFilePath
