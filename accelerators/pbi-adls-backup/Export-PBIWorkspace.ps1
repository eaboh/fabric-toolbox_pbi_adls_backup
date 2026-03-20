#Requires -Modules MicrosoftPowerBIMgmt.Profile, MicrosoftPowerBIMgmt.Workspaces, MicrosoftPowerBIMgmt.Data, SqlServer

<#
.SYNOPSIS
    Exports all artefacts from Power BI workspaces for regional migration.

.DESCRIPTION
    Iterates through workspaces and exports every recoverable artefact type:
      - Reports as .pbix files
      - Paginated reports as .rdl files
      - Dataflow definitions as JSON
      - Dashboard metadata as JSON manifest (export-only reference)
      - Workspace metadata & role assignments as JSON
      - Semantic model XMLA .abf backups (Premium/PPU/EM only)

    Each export run creates a timestamped subfolder (RunId) under ExportPath,
    allowing multiple backup snapshots to coexist. XMLA .abf files land in
    ADLS naturally with RunId-stamped filenames so they never overwrite.

    A master manifest.json is written to {ExportPath}/{RunId}/ recording all
    exported items, paths, and the RunId for use by Import-PBIWorkspace.ps1.

    Settings are loaded from config.json (if present) and can be overridden
    by command-line parameters.

.PARAMETER ConfigFilePath
    Path to a JSON configuration file. Defaults to ./config.json.

.PARAMETER WorkspaceFilter
    Workspace name patterns (wildcards supported) to include.

.PARAMETER ExcludeWorkspaces
    Workspace name patterns (wildcards supported) to exclude.

.PARAMETER CapacityFilter
    Capacity display name patterns (wildcards supported) to include.

.PARAMETER ExportPath
    Local directory for exported files. Defaults to ./export.

.PARAMETER IncludeXmlaBackup
    Whether to perform XMLA .abf backups for models on dedicated capacity.
    Defaults to $true.

.PARAMETER DataflowStorageAccountName
    Display name (or wildcard) of the ADLS Gen2 Dataflow Storage Account.

.PARAMETER DatasetFilter
    Semantic model name patterns (wildcards supported). Only matched models
    get XMLA .abf backups.

.PARAMETER LogFilePath
    Path to a log file. Defaults to ./logs/Export_<timestamp>.log.

.EXAMPLE
    .\Export-PBIWorkspace.ps1 -WorkspaceFilter "Sales*" -ExportPath "C:\migration\export"

.EXAMPLE
    .\Export-PBIWorkspace.ps1 -ConfigFilePath ".\migration-config.json" -WhatIf
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ConfigFilePath,

    [string[]]$WorkspaceFilter,

    [string[]]$ExcludeWorkspaces,

    [string[]]$CapacityFilter,

    [string]$ExportPath,

    [bool]$IncludeXmlaBackup = $true,

    [string]$DataflowStorageAccountName,

    [string[]]$DatasetFilter,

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

# Merge: CLI parameters override config values.
$boundParams = $PSBoundParameters

if (-not $boundParams.ContainsKey('CapacityFilter') -and $config.capacityNames) {
    $CapacityFilter = @($config.capacityNames)
}
if (-not $boundParams.ContainsKey('DataflowStorageAccountName') -and $config.dataflowStorageAccountName) {
    $DataflowStorageAccountName = $config.dataflowStorageAccountName
}
if (-not $boundParams.ContainsKey('WorkspaceFilter') -and $config.workspaceFilter) {
    $WorkspaceFilter = @($config.workspaceFilter)
}
if (-not $boundParams.ContainsKey('ExcludeWorkspaces') -and $config.excludeWorkspaces) {
    $ExcludeWorkspaces = @($config.excludeWorkspaces)
}
if (-not $boundParams.ContainsKey('DatasetFilter') -and $config.datasetFilter) {
    $DatasetFilter = @($config.datasetFilter)
}
if (-not $boundParams.ContainsKey('ExportPath')) {
    $ExportPath = if ($config.exportPath) { $config.exportPath } else { Join-Path $scriptDir "export" }
}
if (-not $boundParams.ContainsKey('IncludeXmlaBackup') -and $null -ne $config.includeXmlaBackup) {
    $IncludeXmlaBackup = [bool]$config.includeXmlaBackup
}

$logTimestamp = Get-Date -Format "yyyyMMdd_HHmmss"
if (-not $LogFilePath) {
    $logDir = if ($config.logDirectory) { $config.logDirectory } else { Join-Path $scriptDir "logs" }
    $LogFilePath = Join-Path $logDir ("Export_{0}.log" -f $logTimestamp)
}
else {
    $logDir = Split-Path -Path $LogFilePath -Parent
}

$SuccessLogPath = Join-Path $logDir ("Export_{0}_successes.csv" -f $logTimestamp)
$FailureLogPath = Join-Path $logDir ("Export_{0}_failures.csv" -f $logTimestamp)

if ($logDir -and -not (Test-Path $logDir)) {
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
}
Set-Content -Path $SuccessLogPath -Value '"Workspace","ArtifactType","ArtifactName","ExportedFile"'
Set-Content -Path $FailureLogPath -Value '"Workspace","ArtifactType","ArtifactName","Error"'

# Ensure export directory exists, nest under RunId for multiple snapshots
if (-not (Test-Path $ExportPath)) {
    New-Item -ItemType Directory -Path $ExportPath -Force | Out-Null
}
$RunId = $logTimestamp
$ExportRunPath = Join-Path $ExportPath $RunId
New-Item -ItemType Directory -Path $ExportRunPath -Force | Out-Null

# --- Counters ---
$totalWorkspaces = 0
$totalReports = 0
$totalPaginatedReports = 0
$totalDataflows = 0
$totalXmlaBackups = 0
$totalSuccess = 0
$totalFailed = 0

# --- Authenticate ---
Write-Log -Message "=== Power BI Workspace Export ===" -Level Info -LogFilePath $LogFilePath
Write-Log -Message "RunId: $RunId" -Level Info -LogFilePath $LogFilePath

Write-Log -Message "Authenticating to Power BI Service..." -Level Info -LogFilePath $LogFilePath
$token = Connect-PBIServiceAuthenticated
Write-Log -Message "Authentication successful." -Level Success -LogFilePath $LogFilePath

# --- Get Dataflow Storage (for XMLA ADLS connection) ---
$dataflowStorageId = $null
if ($IncludeXmlaBackup) {
    Write-Log -Message "Retrieving tenant Dataflow Storage Account..." -Level Info -LogFilePath $LogFilePath
    $storageParams = @{ LogFilePath = $LogFilePath }
    if ($DataflowStorageAccountName) {
        $storageParams['StorageAccountName'] = $DataflowStorageAccountName
    }
    $dataflowStorageId = Get-TenantDataflowStorageId @storageParams
}

# --- Get Workspaces ---
Write-Log -Message "Fetching workspaces..." -Level Info -LogFilePath $LogFilePath
$workspaces = Get-PowerBIWorkspace -Scope Organization -All

if (-not $workspaces) {
    Write-Log -Message "No workspaces found." -Level Warning -LogFilePath $LogFilePath
    return
}
Write-Log -Message "Found $($workspaces.Count) workspace(s)." -Level Info -LogFilePath $LogFilePath

# --- Filter by Capacity ---
if ($CapacityFilter -and $CapacityFilter.Count -gt 0) {
    Write-Log -Message "Resolving capacity filter: $($CapacityFilter -join ', ')" -Level Info -LogFilePath $LogFilePath
    $capacityIds = Get-CapacityIdsByName -CapacityFilter $CapacityFilter -LogFilePath $LogFilePath

    if (-not $capacityIds -or $capacityIds.Count -eq 0) {
        Write-Log -Message "No capacities matched the filter. Nothing to export." -Level Warning -LogFilePath $LogFilePath
        return
    }

    $workspaces = $workspaces | Where-Object { $_.CapacityId -in $capacityIds }

    if (-not $workspaces) {
        Write-Log -Message "No workspaces found on the matched capacities." -Level Warning -LogFilePath $LogFilePath
        return
    }

    Write-Log -Message "$($workspaces.Count) workspace(s) on matched capacities." -Level Info -LogFilePath $LogFilePath
}

# --- Initialize Manifest ---
$manifest = New-ExportManifest -RunId $RunId -ExportPath $ExportRunPath

# --- Process Workspaces ---
foreach ($workspace in $workspaces) {

    # Apply workspace name filters
    if (-not (Test-WorkspaceMatchesFilter -WorkspaceName $workspace.Name -IncludeFilter $WorkspaceFilter -ExcludeFilter $ExcludeWorkspaces)) {
        Write-Log -Message "Skipping workspace '$($workspace.Name)' (filtered out)." -Level Info -LogFilePath $LogFilePath
        continue
    }

    # Skip personal workspaces
    if ($workspace.Type -eq "PersonalGroup") {
        Write-Log -Message "Skipping personal workspace '$($workspace.Name)' (personal workspaces not supported for backup)." -Level Info -LogFilePath $LogFilePath
        continue
    }

    $totalWorkspaces++
    Write-Log -Message "--- Exporting Workspace: $($workspace.Name) ---" -Level Info -LogFilePath $LogFilePath

    $wsExportDir = Join-Path $ExportRunPath $(($workspace.Name.Trim() -replace '[<>:"/\\|?*]', '_').TrimEnd('. '))
    if (-not (Test-Path $wsExportDir)) {
        New-Item -ItemType Directory -Path $wsExportDir -Force | Out-Null
    }

    $wsManifestEntry = [PSCustomObject]@{
        workspaceId       = $workspace.Id
        workspaceName     = $workspace.Name
        isOnDedicatedCapacity = $workspace.IsOnDedicatedCapacity
        capacityId        = $workspace.CapacityId
        reports           = @()
        paginatedReports  = @()
        dataflows         = @()
        semanticModels    = @()
        dashboardManifest = $null
        metadataFile      = $null
    }

    # --- Workspace Metadata ---
    if ($PSCmdlet.ShouldProcess($workspace.Name, "Export workspace metadata")) {
        $wsMeta = Get-WorkspaceDetailedMetadata -Workspace $workspace -LogFilePath $LogFilePath
        $metaPath = Join-Path $wsExportDir "workspace-metadata.json"
        $wsMeta | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $metaPath -Encoding UTF8
        $wsManifestEntry.metadataFile = "workspace-metadata.json"
        Write-Log -Message "  Exported workspace metadata." -Level Success -LogFilePath $LogFilePath
    }

    # --- Check Capacity Status (for dedicated capacity workspaces) ---
    if ($workspace.IsOnDedicatedCapacity -and $workspace.CapacityId) {
        $capacityActive = Get-CapacityStatus -CapacityId $workspace.CapacityId -LogFilePath $LogFilePath
        
        if (-not $capacityActive) {
            Write-Log -Message "Workspace '$($workspace.Name)': Skipping content export - capacity is not active (ID: $($workspace.CapacityId))." -Level Warning -LogFilePath $LogFilePath
            $escapedWs = $workspace.Name -replace '"', '""'
            Add-Content -Path $FailureLogPath -Value ('"' + $escapedWs + '","Workspace","All Items","Capacity inactive - workspace skipped"')
            
            # Add workspace entry to manifest (with metadata only)
            $manifest.workspaces += $wsManifestEntry
            continue
        }
    }

    # --- Enumerate Items ---
    $items = Get-PBIWorkspaceItems -WorkspaceId $workspace.Id -LogFilePath $LogFilePath

    # --- Reports (.pbix) ---
    $reportsDir = Join-Path $wsExportDir "Reports"
    foreach ($report in $items.Reports) {
        # Detect cross-workspace (thin) reports — dataset lives in another workspace
        $isCrossWorkspace = $report.datasetWorkspaceId -and ($report.datasetWorkspaceId -ne $workspace.Id)

        if ($isCrossWorkspace -and $workspace.IsOnDedicatedCapacity) {
            # Cross-workspace report: TOM schema deploy + rebind trick
            if ($PSCmdlet.ShouldProcess("$($report.name) in $($workspace.Name)", "Export cross-workspace report via TOM schema deploy + rebind")) {
                $totalReports++
                $xwsResult = Export-PBICrossWorkspaceReport `
                    -WorkspaceId $workspace.Id `
                    -WorkspaceName $workspace.Name `
                    -ReportId $report.id `
                    -ReportName $report.name `
                    -DatasetId $report.datasetId `
                    -DatasetWorkspaceId $report.datasetWorkspaceId `
                    -OutputDirectory $reportsDir `
                    -LogFilePath $LogFilePath

                if ($xwsResult) {
                    $relativePath = "Reports/$([System.IO.Path]::GetFileName($xwsResult.exportedPath))"
                    $wsManifestEntry.reports += [PSCustomObject]@{
                        id                     = $report.id
                        name                   = $report.name
                        datasetId              = $report.datasetId
                        datasetWorkspaceId     = $xwsResult.datasetWorkspaceId
                        datasetWorkspaceName   = $xwsResult.datasetWorkspaceName
                        datasetName            = $xwsResult.datasetName
                        crossWorkspace         = $true
                        file                   = $relativePath
                    }
                    $escapedWs = $workspace.Name -replace '"', '""'
                    $escapedName = $report.name -replace '"', '""'
                    $escapedFile = $relativePath -replace '"', '""'
                    Add-Content -Path $SuccessLogPath -Value ('"' + $escapedWs + '","Report(CrossWS)","' + $escapedName + '","' + $escapedFile + '"')
                    $totalSuccess++
                }
                else {
                    # Record metadata even on failure so it's visible in the manifest
                    $wsManifestEntry.reports += [PSCustomObject]@{
                        id                     = $report.id
                        name                   = $report.name
                        datasetId              = $report.datasetId
                        datasetWorkspaceId     = $report.datasetWorkspaceId
                        crossWorkspace         = $true
                        file                   = $null
                        skipped                = $true
                        skipReason             = "Cross-workspace export failed"
                    }
                    $escapedWs = $workspace.Name -replace '"', '""'
                    $escapedName = $report.name -replace '"', '""'
                    Add-Content -Path $FailureLogPath -Value ('"' + $escapedWs + '","Report(CrossWS)","' + $escapedName + '","Cross-workspace export failed"')
                    $totalFailed++
                }
            }
        }
        elseif ($isCrossWorkspace) {
            # Cross-workspace but workspace not on Premium — XMLA endpoint unavailable for TOM
            Write-Log -Message "    Skipping cross-workspace report '$($report.name)' (workspace not on Premium/PPU — XMLA endpoint required for TOM schema deploy)." -Level Warning -LogFilePath $LogFilePath
            $wsManifestEntry.reports += [PSCustomObject]@{
                id                     = $report.id
                name                   = $report.name
                datasetId              = $report.datasetId
                datasetWorkspaceId     = $report.datasetWorkspaceId
                crossWorkspace         = $true
                file                   = $null
                skipped                = $true
                skipReason             = "Cross-workspace; workspace not on Premium/PPU"
            }
        }
        else {
            # Normal report — standard export
            if ($PSCmdlet.ShouldProcess("$($report.name) in $($workspace.Name)", "Export report as .pbix")) {
                $totalReports++
                $exportedPath = Export-PBIReportFile `
                    -WorkspaceId $workspace.Id `
                    -ReportId $report.id `
                    -ReportName $report.name `
                    -OutputDirectory $reportsDir `
                    -LogFilePath $LogFilePath

                if ($exportedPath) {
                    $relativePath = "Reports/$([System.IO.Path]::GetFileName($exportedPath))"
                    $wsManifestEntry.reports += [PSCustomObject]@{
                        id        = $report.id
                        name      = $report.name
                        datasetId = $report.datasetId
                        file      = $relativePath
                    }
                    $escapedWs = $workspace.Name -replace '"', '""'
                    $escapedName = $report.name -replace '"', '""'
                    $escapedFile = $relativePath -replace '"', '""'
                    Add-Content -Path $SuccessLogPath -Value ('"' + $escapedWs + '","Report","' + $escapedName + '","' + $escapedFile + '"')
                    $totalSuccess++
                }
                else {
                    $escapedWs = $workspace.Name -replace '"', '""'
                    $escapedName = $report.name -replace '"', '""'
                    Add-Content -Path $FailureLogPath -Value ('"' + $escapedWs + '","Report","' + $escapedName + '","Export failed"')
                    $totalFailed++
                }
            }
        }
    }

    # --- Paginated Reports (.rdl) ---
    $paginatedDir = Join-Path $wsExportDir "PaginatedReports"
    foreach ($pReport in $items.PaginatedReports) {
        if ($PSCmdlet.ShouldProcess("$($pReport.name) in $($workspace.Name)", "Export paginated report as .rdl")) {
            $totalPaginatedReports++
            $exportedPath = Export-PBIPaginatedReportFile `
                -WorkspaceId $workspace.Id `
                -ReportId $pReport.id `
                -ReportName $pReport.name `
                -OutputDirectory $paginatedDir `
                -LogFilePath $LogFilePath

            if ($exportedPath) {
                $relativePath = "PaginatedReports/$([System.IO.Path]::GetFileName($exportedPath))"
                $wsManifestEntry.paginatedReports += [PSCustomObject]@{
                    id   = $pReport.id
                    name = $pReport.name
                    file = $relativePath
                }
                $escapedWs = $workspace.Name -replace '"', '""'
                $escapedName = $pReport.name -replace '"', '""'
                $escapedFile = $relativePath -replace '"', '""'
                Add-Content -Path $SuccessLogPath -Value ('"' + $escapedWs + '","PaginatedReport","' + $escapedName + '","' + $escapedFile + '"')
                $totalSuccess++
            }
            else {
                $escapedWs = $workspace.Name -replace '"', '""'
                $escapedName = $pReport.name -replace '"', '""'
                Add-Content -Path $FailureLogPath -Value ('"' + $escapedWs + '","PaginatedReport","' + $escapedName + '","Export failed"')
                $totalFailed++
            }
        }
    }

    # --- Dataflows ---
    $dataflowsDir = Join-Path $wsExportDir "Dataflows"
    foreach ($dataflow in $items.Dataflows) {
        if ($PSCmdlet.ShouldProcess("$($dataflow.name) in $($workspace.Name)", "Export dataflow as JSON")) {
            $totalDataflows++
            $exportedPath = Export-PBIDataflowFile `
                -WorkspaceId $workspace.Id `
                -DataflowId $dataflow.objectId `
                -DataflowName $dataflow.name `
                -OutputDirectory $dataflowsDir `
                -LogFilePath $LogFilePath

            if ($exportedPath) {
                $relativePath = "Dataflows/$([System.IO.Path]::GetFileName($exportedPath))"
                $wsManifestEntry.dataflows += [PSCustomObject]@{
                    id   = $dataflow.objectId
                    name = $dataflow.name
                    file = $relativePath
                }
                $escapedWs = $workspace.Name -replace '"', '""'
                $escapedName = $dataflow.name -replace '"', '""'
                $escapedFile = $relativePath -replace '"', '""'
                Add-Content -Path $SuccessLogPath -Value ('"' + $escapedWs + '","Dataflow","' + $escapedName + '","' + $escapedFile + '"')
                $totalSuccess++
            }
            else {
                $escapedWs = $workspace.Name -replace '"', '""'
                $escapedName = $dataflow.name -replace '"', '""'
                Add-Content -Path $FailureLogPath -Value ('"' + $escapedWs + '","Dataflow","' + $escapedName + '","Export failed"')
                $totalFailed++
            }
        }
    }

    # --- Dashboards (metadata only) ---
    $dashboardsDir = Join-Path $wsExportDir "Dashboards"
    if ($PSCmdlet.ShouldProcess($workspace.Name, "Export dashboard metadata")) {
        $dashPath = Export-PBIDashboardMetadata `
            -WorkspaceId $workspace.Id `
            -OutputDirectory $dashboardsDir `
            -LogFilePath $LogFilePath
        if ($dashPath) {
            $wsManifestEntry.dashboardManifest = "Dashboards/dashboard-manifest.json"
        }
    }

    # --- XMLA .abf Backup (dedicated capacity only) ---
    if ($IncludeXmlaBackup -and $workspace.IsOnDedicatedCapacity) {

        # Ensure ADLS connection
        if ($dataflowStorageId -and $PSCmdlet.ShouldProcess($workspace.Name, "Assign Dataflow Storage")) {
            Connect-WorkspaceToDataflowStorage `
                -WorkspaceId $workspace.Id `
                -WorkspaceName $workspace.Name `
                -DataflowStorageId $dataflowStorageId `
                -LogFilePath $LogFilePath
        }

        # Refresh token for XMLA
        $token = Get-PBIAccessTokenString
        $encodedWsName = [Uri]::EscapeDataString($workspace.Name)
        $xmlaEndpoint = "powerbi://api.powerbi.com/v1.0/myorg/$encodedWsName"
        $connectionString = "DataSource=$xmlaEndpoint;Password=$token;"

        $semanticModelsDir = Join-Path $wsExportDir "SemanticModels"
        if (-not (Test-Path $semanticModelsDir)) {
            New-Item -ItemType Directory -Path $semanticModelsDir -Force | Out-Null
        }

        foreach ($dataset in $items.Datasets) {
            # Apply dataset filter
            if (-not (Test-DatasetMatchesFilter -DatasetName $dataset.Name -IncludeFilter $DatasetFilter)) {
                continue
            }

            $backupFileName = "{0}_{1}.abf" -f ($dataset.Name -replace '[<>:"/\\|?*]', '_'), $RunId

            $escapedName = $dataset.Name -replace '\\', '\\\\' -replace '"', '\"'
            $escapedFile = $backupFileName -replace '\\', '\\\\' -replace '"', '\"'

            $tmsl = @"
{
  "backup": {
    "database": "$escapedName",
    "file": "$escapedFile",
    "allowOverwrite": true,
    "applyCompression": true
  }
}
"@

            if ($PSCmdlet.ShouldProcess("$($dataset.Name) in $($workspace.Name)", "XMLA Backup")) {
                $totalXmlaBackups++
                try {
                    Write-Log -Message "  Backing up model: $($dataset.Name) -> $backupFileName" -Level Info -LogFilePath $LogFilePath
                    $result = Invoke-ASCmd -ConnectionString $connectionString -Query $tmsl -ErrorAction Stop

                    if ($result -match '<Error.*?Description="([^"]*)"') {
                        Write-Log -Message "  XMLA error for '$($dataset.Name)': $($Matches[1])" -Level Error -LogFilePath $LogFilePath
                        $escapedWs = $workspace.Name -replace '"', '""'
                        $escapedDs = $dataset.Name -replace '"', '""'
                        $escapedErr = $Matches[1] -replace '"', '""'
                        Add-Content -Path $FailureLogPath -Value ('"' + $escapedWs + '","SemanticModel","' + $escapedDs + '","' + $escapedErr + '"')
                        $totalFailed++
                    }
                    else {
                        Write-Log -Message "  Backup successful: $($dataset.Name)" -Level Success -LogFilePath $LogFilePath

                        # Write metadata sidecar file
                        $metaJson = [PSCustomObject]@{
                            datasetId      = $dataset.Id
                            datasetName    = $dataset.Name
                            backupFileName = $backupFileName
                            adlsFolder     = "$($workspace.Name)/"
                        } | ConvertTo-Json -Depth 5
                        $metaFilePath = Join-Path $semanticModelsDir "$($dataset.Name -replace '[<>:"/\\|?*]', '_').abf.meta.json"
                        Set-Content -LiteralPath $metaFilePath -Value $metaJson -Encoding UTF8

                        $wsManifestEntry.semanticModels += [PSCustomObject]@{
                            id             = $dataset.Id
                            name           = $dataset.Name
                            backupFileName = $backupFileName
                            metaFile       = "SemanticModels/$([System.IO.Path]::GetFileName($metaFilePath))"
                        }

                        $escapedWs = $workspace.Name -replace '"', '""'
                        $escapedDs = $dataset.Name -replace '"', '""'
                        $escapedBf = $backupFileName -replace '"', '""'
                        Add-Content -Path $SuccessLogPath -Value ('"' + $escapedWs + '","SemanticModel","' + $escapedDs + '","' + $escapedBf + '"')
                        $totalSuccess++
                    }
                }
                catch {
                    Write-Log -Message "  Failed to backup '$($dataset.Name)': $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
                    $escapedWs = $workspace.Name -replace '"', '""'
                    $escapedDs = $dataset.Name -replace '"', '""'
                    $escapedErr = $_.Exception.Message -replace '"', '""'
                    Add-Content -Path $FailureLogPath -Value ('"' + $escapedWs + '","SemanticModel","' + $escapedDs + '","' + $escapedErr + '"')
                    $totalFailed++
                }
            }
        }

    }

    # Add workspace entry to manifest
    $manifest.workspaces += $wsManifestEntry
}

# --- Write Manifest ---
if ($PSCmdlet.ShouldProcess("$ExportRunPath/manifest.json", "Write export manifest")) {
    $manifestPath = Save-ExportManifest -Manifest $manifest -ExportPath $ExportRunPath
    Write-Log -Message "Manifest written to: $manifestPath" -Level Success -LogFilePath $LogFilePath
}

# --- Summary ---
Write-Log -Message "=== Export Summary ===" -Level Info -LogFilePath $LogFilePath
Write-Log -Message "  Workspaces processed: $totalWorkspaces" -Level Info -LogFilePath $LogFilePath
Write-Log -Message "  Reports exported:     $totalReports" -Level Info -LogFilePath $LogFilePath
Write-Log -Message "  Paginated reports:    $totalPaginatedReports" -Level Info -LogFilePath $LogFilePath
Write-Log -Message "  Dataflows exported:   $totalDataflows" -Level Info -LogFilePath $LogFilePath
Write-Log -Message "  XMLA backups:         $totalXmlaBackups" -Level Info -LogFilePath $LogFilePath
Write-Log -Message "  Total succeeded:      $totalSuccess" -Level Success -LogFilePath $LogFilePath
Write-Log -Message "  Total failed:         $totalFailed" -Level $(if ($totalFailed -gt 0) { "Error" } else { "Info" }) -LogFilePath $LogFilePath
Write-Log -Message "  Success log: $SuccessLogPath" -Level Info -LogFilePath $LogFilePath
Write-Log -Message "  Failure log: $FailureLogPath" -Level Info -LogFilePath $LogFilePath
Write-Log -Message "  Export directory: $ExportRunPath" -Level Info -LogFilePath $LogFilePath
Write-Log -Message "=== Export Complete ===" -Level Info -LogFilePath $LogFilePath
