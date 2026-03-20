#Requires -Modules MicrosoftPowerBIMgmt.Profile, MicrosoftPowerBIMgmt.Workspaces, MicrosoftPowerBIMgmt.Data

<#
.SYNOPSIS
    Helper functions for Power BI workspace export and import (regional migration).
.DESCRIPTION
    Provides functions to export/import reports (.pbix), paginated reports (.rdl),
    dataflows (JSON), dashboard metadata, and manage ADLS Gen2 backup files for
    XMLA .abf relocation during tenant regional migration.
#>

# PBIBackupHelpers.psm1 must be loaded by the caller before this module.
# We import it here with -Global so it stays visible in the caller's scope.
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
Import-Module (Join-Path $scriptDir "PBIBackupHelpers.psm1") -Global

# ============================================================================
# Reports (.pbix)
# ============================================================================

function Export-PBIReportFile {
    <#
    .SYNOPSIS
        Downloads a Power BI report as a .pbix file to a local directory.
    .OUTPUTS
        The full path to the exported .pbix file, or $null on failure.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][string]$ReportId,
        [Parameter(Mandatory)][string]$ReportName,
        [Parameter(Mandatory)][string]$OutputDirectory,
        [string]$LogFilePath
    )

    if (-not (Test-Path -LiteralPath $OutputDirectory)) {
        New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
    }

    # Only sanitize characters that are truly invalid in Windows file names
    # Preserve brackets and other special characters when possible
    $safeName = $ReportName -replace '[<>:"/\\|?*]', '_'
    $outPath = Join-Path $OutputDirectory "$safeName.pbix"
    $outPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($outPath)

    try {
        $endpoint = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/reports/$ReportId/Export"
        $token = Get-PBIAccessTokenString
        $headers = @{ Authorization = "Bearer $token" }
        $response = Invoke-WebRequest -Uri $endpoint -Method Get -Headers $headers -ErrorAction Stop
        [System.IO.File]::WriteAllBytes($outPath, $response.Content)
        Write-Log -Message "    Exported report '$ReportName' -> $outPath" -Level Success -LogFilePath $LogFilePath
        return $outPath
    }
    catch {
        $statusCode = $null
        if ($_.Exception.Response) {
            $statusCode = [int]$_.Exception.Response.StatusCode
        }
        if ($statusCode -eq 404) {
            Write-Log -Message "    Report '$ReportName' returned 404 — cannot export as .pbix (likely a thin/cross-workspace report)." -Level Warning -LogFilePath $LogFilePath
        }
        else {
            Write-Log -Message "    Failed to export report '$ReportName': $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
        }
        return $null
    }
}

function Export-PBICrossWorkspaceReport {
    <#
    .SYNOPSIS
        Exports a cross-workspace report as .pbix using TOM schema deploy + rebind trick.
    .DESCRIPTION
        When a report references a dataset in another workspace, the normal Export API
        returns 404. This function:
        1. Connects to the source dataset's workspace via TOM (XMLA read endpoint)
        2. Scripts the database schema with JsonScripter.ScriptCreateOrReplace
        3. Deploys the schema-only temp copy into the report's local workspace
        4. Rebinds the report to the temp local copy
        5. Exports the .pbix
        6. Rebinds back to the original dataset
        7. Deletes the temp dataset
        No data is transferred — only the model schema — so the operation completes
        in seconds regardless of dataset size.
        A recovery file tracks state so crashed runs can be resumed safely.
    .OUTPUTS
        A PSCustomObject with exportedPath and metadata, or $null on failure.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][string]$WorkspaceName,
        [Parameter(Mandatory)][string]$ReportId,
        [Parameter(Mandatory)][string]$ReportName,
        [Parameter(Mandatory)][string]$DatasetId,
        [Parameter(Mandatory)][string]$DatasetWorkspaceId,
        [Parameter(Mandatory)][string]$OutputDirectory,
        [string]$LogFilePath
    )

    if (-not (Test-Path $OutputDirectory)) {
        New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
    }

    $safeName = $ReportName -replace '[<>:"/\\|?*]', '_'
    $recoveryPath = Join-Path $OutputDirectory "$safeName.xws-recovery.json"

    # --- Load TOM assembly from SqlServer module (if not already loaded) ---
    if (-not ([System.Management.Automation.PSTypeName]'Microsoft.AnalysisServices.Tabular.Server').Type) {
        try {
            $sqlModule = Get-Module SqlServer -ListAvailable | Select-Object -First 1
            if (-not $sqlModule) {
                Write-Log -Message "    SqlServer module not found. Cannot use TOM for cross-workspace export." -Level Error -LogFilePath $LogFilePath
                return $null
            }
            $tomDllPath = Join-Path $sqlModule.ModuleBase "Microsoft.AnalysisServices.Tabular.dll"
            if (-not (Test-Path $tomDllPath)) {
                Write-Log -Message "    TOM assembly not found at: $tomDllPath" -Level Error -LogFilePath $LogFilePath
                return $null
            }
            Add-Type -Path $tomDllPath
        }
        catch {
            Write-Log -Message "    Failed to load TOM assembly: $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
            return $null
        }
    }

    # --- Check for recovery file from a previous failed run ---
    if (Test-Path $recoveryPath) {
        $recovery = Get-Content -Path $recoveryPath -Raw | ConvertFrom-Json
        Write-Log -Message "    Found recovery file for '$ReportName' (status: $($recovery.status)). Attempting cleanup..." -Level Warning -LogFilePath $LogFilePath

        try {
            if ($recovery.status -eq 'rebound-to-temp' -and $recovery.originalDatasetId) {
                # Report pointing to temp → rebind back to original
                $body = @{ datasetId = $recovery.originalDatasetId } | ConvertTo-Json
                $null = Invoke-PowerBIRestMethod -Url "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/reports/$ReportId/Rebind" `
                    -Method Post -Body $body -ContentType "application/json" -ErrorAction Stop
                Write-Log -Message "    Recovery: rebound report back to original dataset." -Level Success -LogFilePath $LogFilePath
            }

            if ($recovery.tempDatasetId) {
                # Delete temp dataset
                try {
                    $null = Invoke-PowerBIRestMethod -Url "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/datasets/$($recovery.tempDatasetId)" `
                        -Method Delete -ErrorAction Stop
                    Write-Log -Message "    Recovery: deleted temp dataset '$($recovery.tempDatasetName)'." -Level Success -LogFilePath $LogFilePath
                }
                catch {
                    Write-Log -Message "    Recovery: temp dataset cleanup failed (may already be gone): $($_.Exception.Message)" -Level Warning -LogFilePath $LogFilePath
                }
            }
        }
        catch {
            Write-Log -Message "    Recovery failed: $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
            return $null
        }

        Remove-Item -Path $recoveryPath -Force -ErrorAction SilentlyContinue
        Write-Log -Message "    Recovery complete. Proceeding with fresh export." -Level Info -LogFilePath $LogFilePath
    }

    # --- Step 1: Look up the source dataset name ---
    $sourceDatasetName = $null
    $sourceWorkspaceName = $null
    try {
        $dsInfo = Invoke-PowerBIRestMethod -Url "https://api.powerbi.com/v1.0/myorg/groups/$DatasetWorkspaceId/datasets/$DatasetId" `
            -Method Get | ConvertFrom-Json
        $sourceDatasetName = $dsInfo.name
    }
    catch {
        Write-Log -Message "    Cannot look up source dataset $DatasetId in workspace $DatasetWorkspaceId : $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
        return $null
    }

    # Get source workspace name for logging and manifest
    try {
        $srcWs = Get-PowerBIWorkspace -Scope Organization -Id $DatasetWorkspaceId
        $sourceWorkspaceName = $srcWs.Name
    }
    catch {
        $sourceWorkspaceName = $DatasetWorkspaceId
        Write-Log -Message "    Could not resolve source workspace name, using ID." -Level Warning -LogFilePath $LogFilePath
    }

    Write-Log -Message "    Cross-workspace: report '$ReportName' -> dataset '$sourceDatasetName' in workspace '$sourceWorkspaceName'" -Level Info -LogFilePath $LogFilePath

    $tempDatasetName = "${sourceDatasetName}_xws_temp"

    # --- Step 2: Script the source dataset schema via TOM ---
    if (-not $PSCmdlet.ShouldProcess("$sourceDatasetName in $sourceWorkspaceName", "TOM schema deploy for cross-workspace export")) {
        return $null
    }

    $token = Get-PBIAccessTokenString
    $srcXmlaEndpoint = "powerbi://api.powerbi.com/v1.0/myorg/$sourceWorkspaceName"
    $srcConnectionString = "DataSource=$srcXmlaEndpoint;Password=$token;"

    $createOrReplaceTmsl = $null
    try {
        Write-Log -Message "    TOM: Connecting to source workspace '$sourceWorkspaceName' to script '$sourceDatasetName'..." -Level Info -LogFilePath $LogFilePath
        $server = New-Object Microsoft.AnalysisServices.Tabular.Server
        $server.Connect($srcConnectionString)
        try {
            $db = $server.Databases.FindByName($sourceDatasetName)
            if (-not $db) {
                Write-Log -Message "    TOM: Database '$sourceDatasetName' not found on server." -Level Error -LogFilePath $LogFilePath
                return $null
            }
            $createOrReplaceTmsl = [Microsoft.AnalysisServices.Tabular.JsonScripter]::ScriptCreateOrReplace($db)
        }
        finally {
            $server.Disconnect()
        }
    }
    catch {
        Write-Log -Message "    TOM: Failed to script source dataset '$sourceDatasetName': $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
        Write-Log -Message "    Note: Source workspace may not be on Premium/PPU capacity." -Level Warning -LogFilePath $LogFilePath
        return $null
    }

    if ([string]::IsNullOrWhiteSpace($createOrReplaceTmsl)) {
        Write-Log -Message "    TOM: ScriptCreateOrReplace returned empty TMSL." -Level Error -LogFilePath $LogFilePath
        return $null
    }

    # --- Step 3: Modify the TMSL to use the temp dataset name and deploy locally ---
    $token = Get-PBIAccessTokenString  # refresh
    $localXmlaEndpoint = "powerbi://api.powerbi.com/v1.0/myorg/$WorkspaceName"
    $localConnectionString = "DataSource=$localXmlaEndpoint;Password=$token;"

    try {
        # Parse the createOrReplace TMSL and rewrite the database name to the temp name
        $tmslObj = $createOrReplaceTmsl | ConvertFrom-Json -Depth 100

        # The TMSL structure is: { "createOrReplace": { "object": { "database": "..." }, "database": { "name": "...", ... } } }
        $tmslObj.createOrReplace.object.database = $tempDatasetName
        $tmslObj.createOrReplace.database.name = $tempDatasetName
        $tmslObj.createOrReplace.database.id = $tempDatasetName

        $modifiedTmsl = $tmslObj | ConvertTo-Json -Depth 100 -Compress

        Write-Log -Message "    TOM: Deploying schema-only temp dataset '$tempDatasetName' into workspace '$WorkspaceName'..." -Level Info -LogFilePath $LogFilePath
        $deployResult = Invoke-ASCmd -ConnectionString $localConnectionString -Query $modifiedTmsl -ErrorAction Stop

        if ($deployResult -match '<Error.*?Description="([^"]*)"') {
            Write-Log -Message "    TOM: Schema deploy failed for temp dataset: $($Matches[1])" -Level Error -LogFilePath $LogFilePath
            return $null
        }
        Write-Log -Message "    TOM: Schema-only temp dataset deployed successfully." -Level Success -LogFilePath $LogFilePath
    }
    catch {
        Write-Log -Message "    TOM: Schema deploy failed for temp dataset: $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
        return $null
    }

    # --- Step 4: Find the temp dataset's ID ---
    Start-Sleep -Seconds 3  # Allow propagation
    $tempDatasetId = $null
    try {
        $datasets = Invoke-PowerBIRestMethod -Url "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/datasets" -Method Get | ConvertFrom-Json
        $tempDs = $datasets.value | Where-Object { $_.name -eq $tempDatasetName } | Select-Object -First 1
        if ($tempDs) {
            $tempDatasetId = $tempDs.id
        }
        else {
            Write-Log -Message "    Could not find temp dataset '$tempDatasetName' after deploy." -Level Error -LogFilePath $LogFilePath
            return $null
        }
    }
    catch {
        Write-Log -Message "    Failed to enumerate datasets: $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
        return $null
    }

    # --- Step 5: Write recovery file ---
    $recoveryData = [PSCustomObject]@{
        reportId                   = $ReportId
        reportName                 = $ReportName
        originalDatasetId          = $DatasetId
        originalDatasetWorkspaceId = $DatasetWorkspaceId
        originalDatasetWorkspaceName = $sourceWorkspaceName
        sourceDatasetName          = $sourceDatasetName
        tempDatasetId              = $tempDatasetId
        tempDatasetName            = $tempDatasetName
        status                     = 'pre-rebind'
    }
    $recoveryData | ConvertTo-Json -Depth 5 | Set-Content -Path $recoveryPath -Encoding UTF8

    # --- Step 6: Rebind to temp local copy ---
    try {
        $rebindBody = @{ datasetId = $tempDatasetId } | ConvertTo-Json
        $null = Invoke-PowerBIRestMethod -Url "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/reports/$ReportId/Rebind" `
            -Method Post -Body $rebindBody -ContentType "application/json" -ErrorAction Stop
        Write-Log -Message "    Rebound report to temp dataset '$tempDatasetName'." -Level Info -LogFilePath $LogFilePath

        # Update recovery status
        $recoveryData.status = 'rebound-to-temp'
        $recoveryData | ConvertTo-Json -Depth 5 | Set-Content -Path $recoveryPath -Encoding UTF8
    }
    catch {
        Write-Log -Message "    Failed to rebind report to temp dataset: $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
        # Cleanup: delete temp dataset
        try { $null = Invoke-PowerBIRestMethod -Url "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/datasets/$tempDatasetId" -Method Delete -ErrorAction Stop } catch {}
        Remove-Item -Path $recoveryPath -Force -ErrorAction SilentlyContinue
        return $null
    }

    # --- Step 7: Export the .pbix ---
    $exportedPath = $null
    try {
        $outPath = Join-Path $OutputDirectory "$safeName.pbix"
        $outPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($outPath)

        $exportEndpoint = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/reports/$ReportId/Export"
        $token = Get-PBIAccessTokenString
        $headers = @{ Authorization = "Bearer $token" }
        $response = Invoke-WebRequest -Uri $exportEndpoint -Method Get -Headers $headers -ErrorAction Stop
        [System.IO.File]::WriteAllBytes($outPath, $response.Content)
        $exportedPath = $outPath
        Write-Log -Message "    Exported cross-workspace report '$ReportName' -> $outPath" -Level Success -LogFilePath $LogFilePath
    }
    catch {
        Write-Log -Message "    Failed to export report after rebind: $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
    }

    # --- Step 8: Rebind back to original (ALWAYS, even if export failed) ---
    try {
        $rebindBody = @{ datasetId = $DatasetId } | ConvertTo-Json
        $null = Invoke-PowerBIRestMethod -Url "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/reports/$ReportId/Rebind" `
            -Method Post -Body $rebindBody -ContentType "application/json" -ErrorAction Stop
        Write-Log -Message "    Rebound report back to original dataset." -Level Success -LogFilePath $LogFilePath

        $recoveryData.status = 'restored'
        $recoveryData | ConvertTo-Json -Depth 5 | Set-Content -Path $recoveryPath -Encoding UTF8
    }
    catch {
        Write-Log -Message "    CRITICAL: Failed to rebind report back to original dataset! $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
        Write-Log -Message "    Recovery file preserved at: $recoveryPath" -Level Error -LogFilePath $LogFilePath
        # Don't delete recovery file — needed for manual/next-run recovery
        return $null
    }

    # --- Step 9: Delete temp dataset + cleanup ---
    try {
        $null = Invoke-PowerBIRestMethod -Url "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/datasets/$tempDatasetId" -Method Delete -ErrorAction Stop
        Write-Log -Message "    Deleted temp dataset '$tempDatasetName'." -Level Info -LogFilePath $LogFilePath
    }
    catch {
        Write-Log -Message "    Warning: Could not delete temp dataset '$tempDatasetName': $($_.Exception.Message)" -Level Warning -LogFilePath $LogFilePath
    }

    Remove-Item -Path $recoveryPath -Force -ErrorAction SilentlyContinue

    # --- Step 10: Return result ---
    if ($exportedPath) {
        return [PSCustomObject]@{
            exportedPath             = $exportedPath
            crossWorkspace           = $true
            datasetName              = $sourceDatasetName
            datasetWorkspaceId       = $DatasetWorkspaceId
            datasetWorkspaceName     = $sourceWorkspaceName
        }
    }
    return $null
}

function Import-PBIReportFile {
    <#
    .SYNOPSIS
        Imports a .pbix file into a Power BI workspace via the imports API.
    .OUTPUTS
        The import result object, or $null on failure.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string]$DisplayName,
        [ValidateSet('Abort', 'CreateOrOverwrite', 'Overwrite', 'GenerateUniqueName')]
        [string]$NameConflict = 'CreateOrOverwrite',
        [string]$LogFilePath
    )

    try {
        $safeName = [Uri]::EscapeDataString($DisplayName)
        $endpoint = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/imports?datasetDisplayName=$safeName&nameConflict=$NameConflict"

        $fileBytes = [System.IO.File]::ReadAllBytes($FilePath)
        $fileName = [System.IO.Path]::GetFileName($FilePath)

        $boundary = [System.Guid]::NewGuid().ToString()
        $contentType = "multipart/form-data; boundary=----FormBoundary$boundary"

        $bodyLines = @(
            "------FormBoundary$boundary"
            "Content-Disposition: form-data; name=`"file`"; filename=`"$fileName`""
            "Content-Type: application/x-zip-compressed"
            ""
        )
        $headerBytes = [System.Text.Encoding]::UTF8.GetBytes(($bodyLines -join "`r`n") + "`r`n")
        $footerBytes = [System.Text.Encoding]::UTF8.GetBytes("`r`n------FormBoundary$boundary--`r`n")

        $bodyStream = New-Object System.IO.MemoryStream
        $bodyStream.Write($headerBytes, 0, $headerBytes.Length)
        $bodyStream.Write($fileBytes, 0, $fileBytes.Length)
        $bodyStream.Write($footerBytes, 0, $footerBytes.Length)
        $body = $bodyStream.ToArray()
        $bodyStream.Dispose()

        $token = Get-PBIAccessTokenString
        $headers = @{ Authorization = "Bearer $token" }

        $response = Invoke-RestMethod -Uri $endpoint -Method Post -Headers $headers `
            -Body $body -ContentType $contentType -ErrorAction Stop

        # Poll for completion
        if ($response.id) {
            $importId = $response.id
            $pollEndpoint = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/imports/$importId"
            $status = $null
            $maxAttempts = 120
            $attempt = 0
            while ($status -ne 'Succeeded' -and $status -ne 'Failed' -and $attempt -lt $maxAttempts) {
                Start-Sleep -Seconds 2
                $attempt++
                $pollResult = Invoke-PowerBIRestMethod -Url $pollEndpoint -Method Get | ConvertFrom-Json
                $status = $pollResult.importState
            }

            if ($status -eq 'Succeeded') {
                Write-Log -Message "    Imported '$DisplayName' successfully." -Level Success -LogFilePath $LogFilePath
                return $pollResult
            }
            else {
                Write-Log -Message "    Import of '$DisplayName' ended with status: $status" -Level Error -LogFilePath $LogFilePath
                return $null
            }
        }

        Write-Log -Message "    Imported '$DisplayName' (no async polling needed)." -Level Success -LogFilePath $LogFilePath
        return $response
    }
    catch {
        Write-Log -Message "    Failed to import '$DisplayName': $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
        return $null
    }
}

# ============================================================================
# Paginated Reports (.rdl)
# ============================================================================

function Export-PBIPaginatedReportFile {
    <#
    .SYNOPSIS
        Downloads a paginated report (.rdl) from a workspace to a local directory.
    .OUTPUTS
        The full path to the exported .rdl file, or $null on failure.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][string]$ReportId,
        [Parameter(Mandatory)][string]$ReportName,
        [Parameter(Mandatory)][string]$OutputDirectory,
        [string]$LogFilePath
    )

    if (-not (Test-Path -LiteralPath $OutputDirectory)) {
        New-Item -ItemType Directory -LiteralPath $OutputDirectory -Force | Out-Null
    }

    # Only sanitize truly invalid characters, preserve special chars like brackets
    $safeName = $ReportName -replace '[<>:"/\\|?*]', '_'

    try {
        $endpoint = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/reports/$ReportId/Export"
        $token = Get-PBIAccessTokenString
        $headers = @{ Authorization = "Bearer $token" }

        $response = Invoke-WebRequest -Uri $endpoint -Method Get -Headers $headers -ErrorAction Stop

        # Try to get filename from response headers
        $headerFileName = $null
        if ($response.Headers.'x-powerbi-filename') {
            $headerFileName = $response.Headers.'x-powerbi-filename'
            if ($headerFileName -is [array]) { $headerFileName = $headerFileName[0] }
        }
        $fileName = if ($headerFileName) { $headerFileName } else { "$safeName.rdl" }
        $outPath = Join-Path $OutputDirectory $fileName
        $outPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($outPath)

        [System.IO.File]::WriteAllBytes($outPath, $response.Content)
        Write-Log -Message "    Exported paginated report '$ReportName' -> $outPath" -Level Success -LogFilePath $LogFilePath
        return $outPath
    }
    catch {
        Write-Log -Message "    Failed to export paginated report '$ReportName': $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
        return $null
    }
}

function Import-PBIPaginatedReportFile {
    <#
    .SYNOPSIS
        Imports a .rdl file into a Power BI workspace via the imports API.
    .OUTPUTS
        The import ID, or $null on failure.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string]$DisplayName,
        [ValidateSet('Abort', 'CreateOrOverwrite', 'Overwrite', 'GenerateUniqueName')]
        [string]$NameConflict = 'CreateOrOverwrite',
        [string]$LogFilePath
    )

    try {
        $fileName = [System.IO.Path]::GetFileName($FilePath)
        $safeDisplayName = [Uri]::EscapeDataString($fileName)
        $endpoint = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/imports?datasetDisplayName=$safeDisplayName&nameConflict=$NameConflict"

        $boundary = [System.Guid]::NewGuid().ToString()
        $fileBody = Get-Content -LiteralPath $FilePath -Raw -Encoding UTF8

        $body = @"
------FormBoundary$boundary
Content-Disposition: form-data; name="$fileName"; filename="$fileName"
Content-Type: application/rdl

$fileBody
------FormBoundary$boundary--

"@
        $contentType = "multipart/form-data; boundary=----FormBoundary$boundary"

        $token = Get-PBIAccessTokenString
        $headers = @{ Authorization = "Bearer $token" }

        $response = Invoke-RestMethod -Uri $endpoint -Method Post -Headers $headers `
            -Body $body -ContentType $contentType -ErrorAction Stop

        $importId = $response.id
        if (-not $importId) {
            Write-Log -Message "    Imported paginated report '$DisplayName' (no async ID)." -Level Success -LogFilePath $LogFilePath
            return $response
        }

        # Poll for completion
        $pollEndpoint = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/imports/$importId"
        $status = $null
        $maxAttempts = 60
        $attempt = 0
        while ($status -ne 'Succeeded' -and $status -ne 'Failed' -and $attempt -lt $maxAttempts) {
            Start-Sleep -Seconds 2
            $attempt++
            $pollResult = Invoke-PowerBIRestMethod -Url $pollEndpoint -Method Get | ConvertFrom-Json
            $status = $pollResult.importState
        }

        if ($status -eq 'Succeeded') {
            Write-Log -Message "    Imported paginated report '$DisplayName' successfully." -Level Success -LogFilePath $LogFilePath
            return $pollResult
        }
        else {
            Write-Log -Message "    Paginated report '$DisplayName' import ended with status: $status" -Level Error -LogFilePath $LogFilePath
            return $null
        }
    }
    catch {
        Write-Log -Message "    Failed to import paginated report '$DisplayName': $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
        return $null
    }
}

# ============================================================================
# Dataflows
# ============================================================================

function Export-PBIDataflowFile {
    <#
    .SYNOPSIS
        Exports a dataflow definition (JSON) from a workspace to a local directory.
    .OUTPUTS
        The full path to the exported JSON file, or $null on failure.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][string]$DataflowId,
        [Parameter(Mandatory)][string]$DataflowName,
        [Parameter(Mandatory)][string]$OutputDirectory,
        [string]$LogFilePath
    )

    if (-not (Test-Path -LiteralPath $OutputDirectory)) {
        New-Item -ItemType Directory -LiteralPath $OutputDirectory -Force | Out-Null
    }

    # Only sanitize truly invalid characters, preserve special chars like brackets
    $safeName = $DataflowName -replace '[<>:"/\\|?*]', '_'
    $outPath = Join-Path $OutputDirectory "$safeName.json"

    try {
        $endpoint = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/dataflows/$DataflowId"
        $response = Invoke-PowerBIRestMethod -Url $endpoint -Method Get
        $response | Set-Content -LiteralPath $outPath -Encoding UTF8
        Write-Log -Message "    Exported dataflow '$DataflowName' -> $outPath" -Level Success -LogFilePath $LogFilePath
        return $outPath
    }
    catch {
        Write-Log -Message "    Failed to export dataflow '$DataflowName': $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
        return $null
    }
}

function Import-PBIDataflowFile {
    <#
    .SYNOPSIS
        Imports a dataflow JSON file into a workspace via the Power BI imports API.
    .DESCRIPTION
        Strips partition information from the dataflow JSON before import (partitions
        reference the source environment and cause failures on import).
    .OUTPUTS
        The import result, or $null on failure.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][string]$FilePath,
        [Parameter(Mandatory)][string]$DisplayName,
        [string]$LogFilePath
    )

    try {
        $dfJson = Get-Content -LiteralPath $FilePath -Raw -Encoding UTF8 | ConvertFrom-Json

        # Strip partitions — they reference source environment storage
        foreach ($entity in $dfJson.entities) {
            if ($entity.PSObject.Properties['partitions']) {
                $entity.partitions = @()
            }
        }

        $cleanJson = $dfJson | ConvertTo-Json -Depth 100

        $endpoint = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/imports?datasetDisplayName=model.json"

        $token = Get-PBIAccessTokenString
        $headers = @{ Authorization = "Bearer $token" }
        $form = @{ file = $cleanJson }

        $response = Invoke-RestMethod -Uri $endpoint -Method Post -Headers $headers `
            -ContentType "multipart/form-data" -Form $form -ErrorAction Stop

        $importId = $response.id
        if (-not $importId) {
            Write-Log -Message "    Imported dataflow '$DisplayName' (no async ID)." -Level Success -LogFilePath $LogFilePath
            return $response
        }

        # Poll for completion
        $pollEndpoint = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/imports/$importId"
        $status = $null
        $maxAttempts = 60
        $attempt = 0
        while ($status -ne 'Succeeded' -and $status -ne 'Failed' -and $attempt -lt $maxAttempts) {
            Start-Sleep -Seconds 2
            $attempt++
            $pollResult = Invoke-PowerBIRestMethod -Url $pollEndpoint -Method Get | ConvertFrom-Json
            $status = $pollResult.importState
        }

        if ($status -eq 'Succeeded') {
            Write-Log -Message "    Imported dataflow '$DisplayName' successfully." -Level Success -LogFilePath $LogFilePath
            return $pollResult
        }
        else {
            Write-Log -Message "    Dataflow '$DisplayName' import ended with status: $status" -Level Error -LogFilePath $LogFilePath
            return $null
        }
    }
    catch {
        Write-Log -Message "    Failed to import dataflow '$DisplayName': $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
        return $null
    }
}

# ============================================================================
# Dashboards (metadata export only)
# ============================================================================

function Export-PBIDashboardMetadata {
    <#
    .SYNOPSIS
        Exports dashboard metadata (tiles, source reports/datasets) as a JSON manifest.
    .DESCRIPTION
        There is no import API for dashboards. This manifest is a reference for
        manual recreation after import.
    .OUTPUTS
        The full path to the manifest JSON, or $null on failure.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][string]$OutputDirectory,
        [string]$LogFilePath
    )

    try {
        $dashEndpoint = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/dashboards"
        $dashResult = Invoke-PowerBIRestMethod -Url $dashEndpoint -Method Get | ConvertFrom-Json
        $dashboards = $dashResult.value

        if (-not $dashboards -or $dashboards.Count -eq 0) {
            Write-Log -Message "    No dashboards found." -Level Info -LogFilePath $LogFilePath
            return $null
        }

        $manifest = @()
        foreach ($dashboard in $dashboards) {
            $tilesEndpoint = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/dashboards/$($dashboard.id)/tiles"
            $tilesResult = Invoke-PowerBIRestMethod -Url $tilesEndpoint -Method Get | ConvertFrom-Json

            $manifest += [PSCustomObject]@{
                id          = $dashboard.id
                displayName = $dashboard.displayName
                isReadOnly  = $dashboard.isReadOnly
                tiles       = $tilesResult.value
            }
        }

        if (-not (Test-Path $OutputDirectory)) {
            New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
        }

        $outPath = Join-Path $OutputDirectory "dashboard-manifest.json"
        $manifest | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $outPath -Encoding UTF8
        Write-Log -Message "    Exported $($dashboards.Count) dashboard(s) metadata -> $outPath" -Level Success -LogFilePath $LogFilePath
        return $outPath
    }
    catch {
        Write-Log -Message "    Failed to export dashboard metadata: $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
        return $null
    }
}

# ============================================================================
# Workspace Item Enumeration
# ============================================================================

function Get-PBIWorkspaceItems {
    <#
    .SYNOPSIS
        Enumerates all items in a workspace by type.
    .OUTPUTS
        A PSCustomObject with arrays: Reports, PaginatedReports, Datasets, Dataflows, Dashboards.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [string]$LogFilePath
    )

    $result = [PSCustomObject]@{
        Reports          = @()
        PaginatedReports = @()
        Datasets         = @()
        Dataflows        = @()
        Dashboards       = @()
    }

    try {
        # Reports (standard + paginated via type filtering)
        $reportsEndpoint = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/reports"
        $reportsResult = Invoke-PowerBIRestMethod -Url $reportsEndpoint -Method Get | ConvertFrom-Json
        if ($reportsResult.value) {
            $result.Reports = @($reportsResult.value | Where-Object { $_.reportType -ne 'PaginatedReport' })
            $result.PaginatedReports = @($reportsResult.value | Where-Object { $_.reportType -eq 'PaginatedReport' })
        }
    }
    catch {
        Write-Log -Message "  Warning: Could not enumerate reports: $($_.Exception.Message)" -Level Warning -LogFilePath $LogFilePath
    }

    try {
        $result.Datasets = @(Get-PowerBIDataset -WorkspaceId $WorkspaceId)
    }
    catch {
        Write-Log -Message "  Warning: Could not enumerate datasets: $($_.Exception.Message)" -Level Warning -LogFilePath $LogFilePath
    }

    try {
        $dfEndpoint = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/dataflows"
        $dfResult = Invoke-PowerBIRestMethod -Url $dfEndpoint -Method Get | ConvertFrom-Json
        if ($dfResult.value) {
            $result.Dataflows = @($dfResult.value)
        }
    }
    catch {
        Write-Log -Message "  Warning: Could not enumerate dataflows: $($_.Exception.Message)" -Level Warning -LogFilePath $LogFilePath
    }

    try {
        $dashEndpoint = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/dashboards"
        $dashResult = Invoke-PowerBIRestMethod -Url $dashEndpoint -Method Get | ConvertFrom-Json
        if ($dashResult.value) {
            $result.Dashboards = @($dashResult.value)
        }
    }
    catch {
        Write-Log -Message "  Warning: Could not enumerate dashboards: $($_.Exception.Message)" -Level Warning -LogFilePath $LogFilePath
    }

    return $result
}

# ============================================================================
# ADLS Gen2 Backup File Management
# ============================================================================

function Rename-ADLSBackupFolder {
    <#
    .SYNOPSIS
        Renames (copies + deletes) a workspace backup folder in ADLS Gen2
        from {WorkspaceName}/ to {WorkspaceName}_{RunId}/.
    .DESCRIPTION
        ADLS Gen2 blob storage doesn't support atomic folder rename.
        This function copies all blobs from the source prefix to the destination
        prefix, then deletes the originals.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$StorageAccountName,
        [Parameter(Mandatory)][string]$ContainerName,
        [Parameter(Mandatory)][string]$WorkspaceName,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][object]$StorageContext,
        [string]$LogFilePath
    )

    $sourcePrefix = "$WorkspaceName/"
    $destPrefix = "${WorkspaceName}_${RunId}/"

    Write-Log -Message "    Renaming ADLS folder: $sourcePrefix -> $destPrefix" -Level Info -LogFilePath $LogFilePath

    try {
        $blobs = Get-AzStorageBlob -Container $ContainerName -Prefix $sourcePrefix -Context $StorageContext -ErrorAction Stop

        if (-not $blobs -or $blobs.Count -eq 0) {
            Write-Log -Message "    No blobs found under '$sourcePrefix'. Nothing to rename." -Level Warning -LogFilePath $LogFilePath
            return $destPrefix
        }

        foreach ($blob in $blobs) {
            $destName = $blob.Name -replace "^$([regex]::Escape($sourcePrefix))", $destPrefix
            Start-AzStorageBlobCopy -SrcBlob $blob.Name -SrcContainer $ContainerName `
                -DestBlob $destName -DestContainer $ContainerName -Context $StorageContext -Force -ErrorAction Stop | Out-Null

            # Wait for copy to complete
            Get-AzStorageBlobCopyState -Blob $destName -Container $ContainerName -Context $StorageContext -WaitForComplete | Out-Null
        }

        # Delete originals after all copies succeed
        foreach ($blob in $blobs) {
            Remove-AzStorageBlob -Blob $blob.Name -Container $ContainerName -Context $StorageContext -Force -ErrorAction Stop
        }

        Write-Log -Message "    Renamed $($blobs.Count) blob(s) from '$sourcePrefix' to '$destPrefix'." -Level Success -LogFilePath $LogFilePath
        return $destPrefix
    }
    catch {
        Write-Log -Message "    Failed to rename ADLS folder: $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
        throw
    }
}

function Copy-ADLSBackupFiles {
    <#
    .SYNOPSIS
        Copies .abf files from a renamed backup folder to the newly attached workspace folder.
    .DESCRIPTION
        After the new workspace is created and attached to ADLS, a fresh
        {WorkspaceName}/ folder exists. This function copies .abf files from
        {WorkspaceName}_{RunId}/ into {WorkspaceName}/.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ContainerName,
        [Parameter(Mandatory)][string]$SourcePrefix,
        [Parameter(Mandatory)][string]$WorkspaceName,
        [Parameter(Mandatory)][object]$StorageContext,
        [string]$LogFilePath
    )

    $destPrefix = "$WorkspaceName/"

    Write-Log -Message "    Copying .abf files from '$SourcePrefix' to '$destPrefix'" -Level Info -LogFilePath $LogFilePath

    try {
        $blobs = Get-AzStorageBlob -Container $ContainerName -Prefix $SourcePrefix -Context $StorageContext -ErrorAction Stop |
            Where-Object { $_.Name -like '*.abf' }

        if (-not $blobs -or $blobs.Count -eq 0) {
            Write-Log -Message "    No .abf files found under '$SourcePrefix'." -Level Warning -LogFilePath $LogFilePath
            return @()
        }

        $copiedFiles = @()
        foreach ($blob in $blobs) {
            $fileName = [System.IO.Path]::GetFileName($blob.Name)
            $destName = "$destPrefix$fileName"

            Start-AzStorageBlobCopy -SrcBlob $blob.Name -SrcContainer $ContainerName `
                -DestBlob $destName -DestContainer $ContainerName -Context $StorageContext -Force -ErrorAction Stop | Out-Null

            Get-AzStorageBlobCopyState -Blob $destName -Container $ContainerName -Context $StorageContext -WaitForComplete | Out-Null

            $copiedFiles += $fileName
        }

        Write-Log -Message "    Copied $($copiedFiles.Count) .abf file(s) to '$destPrefix'." -Level Success -LogFilePath $LogFilePath
        return $copiedFiles
    }
    catch {
        Write-Log -Message "    Failed to copy .abf files: $($_.Exception.Message)" -Level Error -LogFilePath $LogFilePath
        throw
    }
}

# ============================================================================
# Export Manifest
# ============================================================================

function New-ExportManifest {
    <#
    .SYNOPSIS
        Creates a new export manifest object.
    .OUTPUTS
        A PSCustomObject representing the manifest.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$RunId,
        [string]$ExportPath
    )

    return [PSCustomObject]@{
        runId       = $RunId
        exportDate  = (Get-Date -Format "yyyy-MM-ddTHH:mm:ssZ")
        exportPath  = $ExportPath
        workspaces  = @()
    }
}

function Save-ExportManifest {
    <#
    .SYNOPSIS
        Writes the manifest object to manifest.json in the export directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Manifest,
        [Parameter(Mandatory)][string]$ExportPath
    )

    $outPath = Join-Path $ExportPath "manifest.json"
    $Manifest | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $outPath -Encoding UTF8
    return $outPath
}

function Import-ExportManifest {
    <#
    .SYNOPSIS
        Reads a manifest.json from an export directory.
    .OUTPUTS
        The manifest PSCustomObject.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ExportPath
    )

    $manifestPath = Join-Path $ExportPath "manifest.json"
    if (-not (Test-Path $manifestPath)) {
        throw "Manifest file not found: $manifestPath"
    }

    return Get-Content -Path $manifestPath -Raw | ConvertFrom-Json
}

# ============================================================================
# Module Exports
# ============================================================================

Export-ModuleMember -Function @(
    'Export-PBIReportFile'
    'Export-PBICrossWorkspaceReport'
    'Import-PBIReportFile'
    'Export-PBIPaginatedReportFile'
    'Import-PBIPaginatedReportFile'
    'Export-PBIDataflowFile'
    'Import-PBIDataflowFile'
    'Export-PBIDashboardMetadata'
    'Get-PBIWorkspaceItems'
    'Rename-ADLSBackupFolder'
    'Copy-ADLSBackupFiles'
    'New-ExportManifest'
    'Save-ExportManifest'
    'Import-ExportManifest'
)
