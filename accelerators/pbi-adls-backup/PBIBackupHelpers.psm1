#Requires -Modules MicrosoftPowerBIMgmt.Profile

<#
.SYNOPSIS
    Shared helper functions for Power BI Semantic Model Backup & Restore.
#>

function Write-Log {
    <#
    .SYNOPSIS
        Writes a timestamped message to the console and optionally to a log file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Message,

        [ValidateSet("Info", "Success", "Warning", "Error")]
        [string]$Level = "Info",

        [string]$LogFilePath
    )

    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $logEntry = "[$timestamp] [$Level] $Message"

    switch ($Level) {
        "Info"    { Write-Host $logEntry }
        "Success" { Write-Host $logEntry -ForegroundColor Green }
        "Warning" { Write-Host $logEntry -ForegroundColor Yellow }
        "Error"   { Write-Host $logEntry -ForegroundColor Red }
    }

    if ($LogFilePath) {
        $logDir = Split-Path -Path $LogFilePath -Parent
        if ($logDir -and -not (Test-Path $logDir)) {
            New-Item -ItemType Directory -Path $logDir -Force | Out-Null
        }
        Add-Content -Path $LogFilePath -Value $logEntry
    }
}

function Connect-PBIServiceAuthenticated {
    <#
    .SYNOPSIS
        Authenticates to the Power BI Service using interactive login.
    .OUTPUTS
        The bearer token string (without "Bearer " prefix).
    #>
    [CmdletBinding()]
    param()

    Connect-PowerBIServiceAccount -ErrorAction Stop

    return Get-PBIAccessTokenString
}

function Get-PBIAccessTokenString {
    <#
    .SYNOPSIS
        Extracts the bearer token from the current Power BI session.
    .OUTPUTS
        The token string without the "Bearer " prefix.
    #>
    [CmdletBinding()]
    param()

    $raw = (Get-PowerBIAccessToken -AsString -ErrorAction Stop)
    return $raw -replace "^Bearer\s+", ""
}

function Test-NameMatchesPattern {
    <#
    .SYNOPSIS
        Tests whether a name matches a pattern, handling PowerShell wildcard quirks.
    .DESCRIPTION
        Tries an exact (-eq) match first, then falls back to wildcard (-like).
        This ensures names containing square brackets (e.g. "[specialk]") match
        correctly even when the same text appears as a -like pattern, where
        PowerShell would interpret brackets as a character-class wildcard.
    #>
    param(
        [string]$Name,
        [string]$Pattern
    )

    return ($Name -eq $Pattern) -or ($Name -like $Pattern)
}

function Get-TenantDataflowStorageId {
    <#
    .SYNOPSIS
        Retrieves the ID of a tenant-level ADLS Gen2 Dataflow Storage Account.
    .DESCRIPTION
        When -StorageAccountName is provided, matches the display name using wildcard
        comparison. When omitted, returns the first storage account.
    #>
    [CmdletBinding()]
    param(
        [string]$StorageAccountName,

        [string]$LogFilePath
    )

    $endpoint = "https://api.powerbi.com/v1.0/myorg/dataflowStorageAccounts"
    $response = Invoke-PowerBIRestMethod -Url $endpoint -Method Get | ConvertFrom-Json

    if (-not $response.value -or $response.value.Count -eq 0) {
        throw "No Dataflow Storage Accounts are attached at the tenant level. Please attach an ADLS Gen2 account in the Power BI Admin Portal."
    }

    if ($StorageAccountName) {
        $match = $response.value | Where-Object { Test-NameMatchesPattern -Name $_.name -Pattern $StorageAccountName }

        if (-not $match) {
            $available = ($response.value | ForEach-Object { $_.name }) -join ', '
            throw "No Dataflow Storage Account matched '$StorageAccountName'. Available accounts: $available"
        }

        # Take the first match if the wildcard returns multiple
        $storageId = @($match)[0].id
        $storageName = @($match)[0].name
        Write-Log -Message "Matched Dataflow Storage Account: $storageName (ID: $storageId)" -Level Info -LogFilePath $LogFilePath
    }
    else {
        $storageId = $response.value[0].id
        Write-Log -Message "Using first Dataflow Storage Account (ID: $storageId)" -Level Info -LogFilePath $LogFilePath
    }

    return $storageId
}

function Connect-WorkspaceToDataflowStorage {
    <#
    .SYNOPSIS
        Ensures a workspace is connected to the tenant's ADLS Gen2 Dataflow Storage Account.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$WorkspaceId,

        [Parameter(Mandatory)]
        [string]$WorkspaceName,

        [Parameter(Mandatory)]
        [string]$DataflowStorageId,

        [string]$LogFilePath
    )

    $endpoint = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/AssignToDataflowStorage"
    $body = @{ dataflowStorageId = $DataflowStorageId } | ConvertTo-Json

    try {
        Invoke-PowerBIRestMethod -Url $endpoint -Method Post -Body $body -ContentType "application/json" -ErrorAction Stop
        Write-Log -Message "Workspace '$WorkspaceName': ADLS Gen2 connection verified/assigned." -Level Success -LogFilePath $LogFilePath
    }
    catch {
        $errorMsg = $_.Exception.Message
        $statusCode = $null
        if ($_.Exception.Response) {
            $statusCode = [int]$_.Exception.Response.StatusCode
        }
        if ($statusCode -eq 400 -or $statusCode -eq 403 -or $errorMsg -match '(already assigned|StorageAccountAlreadyAssigned|StorageInUse|AdlsPathAlreadyExists|already exists)') {
            Write-Log -Message "Workspace '$WorkspaceName': ADLS connection skipped (may already be assigned or requires elevated privileges)." -Level Warning -LogFilePath $LogFilePath
        }
        else {
            Write-Log -Message "Workspace '$WorkspaceName': Failed to assign ADLS storage. Error: $errorMsg" -Level Error -LogFilePath $LogFilePath
        }
    }
}

function Test-WorkspaceMatchesFilter {
    <#
    .SYNOPSIS
        Checks if a workspace name matches include/exclude filter criteria.
    .OUTPUTS
        $true if the workspace should be processed, $false if it should be skipped.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$WorkspaceName,

        [string[]]$IncludeFilter,

        [string[]]$ExcludeFilter
    )

    # Check exclude list first
    if ($ExcludeFilter) {
        foreach ($pattern in $ExcludeFilter) {
            if (Test-NameMatchesPattern -Name $WorkspaceName -Pattern $pattern) {
                return $false
            }
        }
    }

    # If no include filter is specified, include everything
    if (-not $IncludeFilter -or $IncludeFilter.Count -eq 0) {
        return $true
    }

    # Check include list
    foreach ($pattern in $IncludeFilter) {
        if (Test-NameMatchesPattern -Name $WorkspaceName -Pattern $pattern) {
            return $true
        }
    }

    return $false
}

function Import-BackupConfig {
    <#
    .SYNOPSIS
        Reads a JSON configuration file and returns its contents as a hashtable.
    .OUTPUTS
        A hashtable of configuration values, or an empty hashtable if the file is not found.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    if (-not (Test-Path $Path)) {
        return @{}
    }

    $content = Get-Content -Path $Path -Raw
    $json = $content | ConvertFrom-Json

    # Convert PSCustomObject to hashtable
    $config = @{}
    foreach ($prop in $json.PSObject.Properties) {
        $config[$prop.Name] = $prop.Value
    }

    return $config
}

function Get-CapacityIdsByName {
    <#
    .SYNOPSIS
        Resolves capacity display names (with wildcard support) to capacity IDs.
    .OUTPUTS
        An array of matching capacity ID strings.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$CapacityFilter,

        [string]$LogFilePath
    )

    $allCapacities = Get-PowerBICapacity -Scope Organization

    if (-not $allCapacities) {
        Write-Log -Message "No capacities found in the organization." -Level Warning -LogFilePath $LogFilePath
        return @()
    }

    $matched = @()
    foreach ($capacity in $allCapacities) {
        foreach ($pattern in $CapacityFilter) {
            if (Test-NameMatchesPattern -Name $capacity.DisplayName -Pattern $pattern) {
                $matched += $capacity
                break
            }
        }
    }

    if ($matched.Count -eq 0) {
        Write-Log -Message "No capacities matched the filter: $($CapacityFilter -join ', ')" -Level Warning -LogFilePath $LogFilePath
        return @()
    }

    foreach ($cap in $matched) {
        Write-Log -Message "Matched capacity: $($cap.DisplayName) (ID: $($cap.Id))" -Level Info -LogFilePath $LogFilePath
    }

    return $matched | ForEach-Object { $_.Id }
}

function Test-DatasetMatchesFilter {
    <#
    .SYNOPSIS
        Checks if a dataset name matches an include filter.
    .OUTPUTS
        $true if the dataset should be processed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$DatasetName,

        [string[]]$IncludeFilter
    )

    if (-not $IncludeFilter -or $IncludeFilter.Count -eq 0) {
        return $true
    }

    foreach ($pattern in $IncludeFilter) {
        if (Test-NameMatchesPattern -Name $DatasetName -Pattern $pattern) {
            return $true
        }
    }

    return $false
}

function Get-WorkspaceDetailedMetadata {
    <#
    .SYNOPSIS
        Retrieves detailed metadata for a workspace, including role membership.
    .DESCRIPTION
        Combines properties from the Get-PowerBIWorkspace object with a REST call
        to the Admin API to retrieve the full user/role list.
    .OUTPUTS
        A PSCustomObject with workspace properties and a Users array.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Workspace,

        [string]$LogFilePath
    )

    $users = @()
    try {
        $endpoint = "https://api.powerbi.com/v1.0/myorg/admin/groups/$($Workspace.Id)/users"
        $response = Invoke-PowerBIRestMethod -Url $endpoint -Method Get | ConvertFrom-Json

        if ($response.value) {
            $users = @($response.value | ForEach-Object {
                [PSCustomObject]@{
                    emailAddress       = $_.emailAddress
                    displayName        = $_.displayName
                    identifier         = $_.identifier
                    graphId            = $_.graphId
                    userType           = $_.userType
                    principalType      = $_.principalType
                    groupUserAccessRight = $_.groupUserAccessRight
                }
            })
        }
    }
    catch {
        Write-Log -Message "  Warning: Could not retrieve users for workspace '$($Workspace.Name)'. Error: $($_.Exception.Message)" -Level Warning -LogFilePath $LogFilePath
    }

    return [PSCustomObject]@{
        id                          = $Workspace.Id
        name                        = $Workspace.Name
        description                 = $Workspace.Description
        type                        = $Workspace.Type
        state                       = $Workspace.State
        isOnDedicatedCapacity       = $Workspace.IsOnDedicatedCapacity
        capacityId                  = $Workspace.CapacityId
        defaultDatasetStorageFormat = $Workspace.DefaultDatasetStorageFormat
        users                       = $users
    }
}

function Export-WorkspaceMetadata {
    <#
    .SYNOPSIS
        Exports an array of workspace metadata objects to a JSON file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object[]]$Metadata,

        [Parameter(Mandatory)]
        [string]$OutputPath,

        [string]$LogFilePath
    )

    $dir = Split-Path -Path $OutputPath -Parent
    if ($dir -and -not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    $Metadata | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $OutputPath -Encoding UTF8
    Write-Log -Message "Workspace metadata exported to: $OutputPath" -Level Success -LogFilePath $LogFilePath
}

function Import-WorkspaceMetadata {
    <#
    .SYNOPSIS
        Imports workspace metadata from a JSON file.
    .DESCRIPTION
        Reads a JSON file produced by Export-WorkspaceMetadata. If -Path is not
        provided, searches -LogDirectory for the latest metadata JSON file.
    .OUTPUTS
        An array of workspace metadata objects.
    #>
    [CmdletBinding()]
    param(
        [string]$Path,

        [string]$LogDirectory
    )

    if (-not $Path) {
        if (-not $LogDirectory) {
            throw "Either -Path or -LogDirectory must be specified."
        }

        $files = Get-ChildItem -Path $LogDirectory -Filter "Backup_*_workspace_metadata.json" -File -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending

        if (-not $files) {
            throw "No workspace metadata JSON files found in '$LogDirectory'."
        }

        $Path = $files[0].FullName
    }

    if (-not (Test-Path $Path)) {
        throw "Workspace metadata file not found: $Path"
    }

    $content = Get-Content -Path $Path -Raw | ConvertFrom-Json
    return @($content)
}

function New-OrUpdateWorkspace {
    <#
    .SYNOPSIS
        Creates a workspace if it doesn't exist, or updates its properties if it does.
    .DESCRIPTION
        Looks up the workspace by name. If missing, creates it via the REST API and
        optionally assigns it to a capacity. If it exists, updates the description.
    .OUTPUTS
        The workspace object (from Get-PowerBIWorkspace).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$WorkspaceMetadata,

        [string]$LogFilePath
    )

    $wsName = $WorkspaceMetadata.name
    $existing = Get-PowerBIWorkspace -Scope Organization -Name $wsName

    if (-not $existing) {
        Write-Log -Message "Workspace '$wsName' not found. Creating..." -Level Info -LogFilePath $LogFilePath

        $createBody = @{ name = $wsName } | ConvertTo-Json
        $createEndpoint = "https://api.powerbi.com/v1.0/myorg/groups"
        $created = Invoke-PowerBIRestMethod -Url $createEndpoint -Method Post -Body $createBody -ContentType "application/json" | ConvertFrom-Json

        Write-Log -Message "Workspace '$wsName' created (ID: $($created.id))." -Level Success -LogFilePath $LogFilePath

        # Assign to capacity if the backup had one
        if ($WorkspaceMetadata.capacityId -and $WorkspaceMetadata.isOnDedicatedCapacity) {
            try {
                $capacityBody = @{ capacityId = $WorkspaceMetadata.capacityId } | ConvertTo-Json
                $capacityEndpoint = "https://api.powerbi.com/v1.0/myorg/groups/$($created.id)/AssignToCapacity"
                Invoke-PowerBIRestMethod -Url $capacityEndpoint -Method Post -Body $capacityBody -ContentType "application/json" | Out-Null
                Write-Log -Message "Workspace '$wsName' assigned to capacity $($WorkspaceMetadata.capacityId)." -Level Success -LogFilePath $LogFilePath
            }
            catch {
                Write-Log -Message "Warning: Could not assign workspace '$wsName' to capacity. Error: $($_.Exception.Message)" -Level Warning -LogFilePath $LogFilePath
            }
        }

        $existing = Get-PowerBIWorkspace -Scope Organization -Name $wsName
    }
    else {
        Write-Log -Message "Workspace '$wsName' already exists (ID: $($existing.Id)). Updating properties..." -Level Info -LogFilePath $LogFilePath

        if ($WorkspaceMetadata.description) {
            try {
                $patchBody = @{ description = $WorkspaceMetadata.description } | ConvertTo-Json
                $patchEndpoint = "https://api.powerbi.com/v1.0/myorg/groups/$($existing.Id)"
                Invoke-PowerBIRestMethod -Url $patchEndpoint -Method Patch -Body $patchBody -ContentType "application/json" | Out-Null
                Write-Log -Message "Workspace '$wsName' description updated." -Level Success -LogFilePath $LogFilePath
            }
            catch {
                Write-Log -Message "Warning: Could not update workspace '$wsName' properties. Error: $($_.Exception.Message)" -Level Warning -LogFilePath $LogFilePath
            }
        }
    }

    return $existing
}

function Sync-WorkspaceUsers {
    <#
    .SYNOPSIS
        Additively syncs workspace role membership from backup metadata.
    .DESCRIPTION
        Compares the backed-up user list against the current workspace users.
        Adds missing users and updates roles where they differ. Never removes users.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$WorkspaceId,

        [Parameter(Mandatory)]
        [string]$WorkspaceName,

        [Parameter(Mandatory)]
        [object[]]$BackupUsers,

        [string]$LogFilePath
    )

    # Get current users
    $currentUsers = @()
    try {
        $endpoint = "https://api.powerbi.com/v1.0/myorg/admin/groups/$WorkspaceId/users"
        $response = Invoke-PowerBIRestMethod -Url $endpoint -Method Get | ConvertFrom-Json
        if ($response.value) {
            $currentUsers = @($response.value)
        }
    }
    catch {
        Write-Log -Message "Warning: Could not retrieve current users for workspace '$WorkspaceName'. Skipping user sync. Error: $($_.Exception.Message)" -Level Warning -LogFilePath $LogFilePath
        return
    }

    # Build lookup by identifier (email or objectId)
    $currentLookup = @{}
    foreach ($user in $currentUsers) {
        $key = if ($user.identifier) { $user.identifier } else { $user.emailAddress }
        if ($key) { $currentLookup[$key] = $user }
    }

    $added = 0
    $updated = 0

    foreach ($backupUser in $BackupUsers) {
        $key = if ($backupUser.identifier) { $backupUser.identifier } else { $backupUser.emailAddress }
        if (-not $key) { continue }

        $userBody = @{
            identifier           = $backupUser.identifier
            emailAddress         = $backupUser.emailAddress
            groupUserAccessRight = $backupUser.groupUserAccessRight
            principalType        = $backupUser.principalType
        } | ConvertTo-Json

        if ($currentLookup.ContainsKey($key)) {
            # User exists — check if role needs updating
            $currentRole = $currentLookup[$key].groupUserAccessRight
            if ($currentRole -ne $backupUser.groupUserAccessRight) {
                try {
                    $updateEndpoint = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/users"
                    Invoke-PowerBIRestMethod -Url $updateEndpoint -Method Put -Body $userBody -ContentType "application/json" | Out-Null
                    Write-Log -Message "  Updated role for '$key' in '$WorkspaceName': $currentRole -> $($backupUser.groupUserAccessRight)" -Level Success -LogFilePath $LogFilePath
                    $updated++
                }
                catch {
                    Write-Log -Message "  Warning: Could not update role for '$key' in '$WorkspaceName'. Error: $($_.Exception.Message)" -Level Warning -LogFilePath $LogFilePath
                }
            }
        }
        else {
            # User missing — add them
            try {
                $addEndpoint = "https://api.powerbi.com/v1.0/myorg/groups/$WorkspaceId/users"
                Invoke-PowerBIRestMethod -Url $addEndpoint -Method Post -Body $userBody -ContentType "application/json" | Out-Null
                Write-Log -Message "  Added '$key' to '$WorkspaceName' with role '$($backupUser.groupUserAccessRight)'." -Level Success -LogFilePath $LogFilePath
                $added++
            }
            catch {
                Write-Log -Message "  Warning: Could not add '$key' to '$WorkspaceName'. Error: $($_.Exception.Message)" -Level Warning -LogFilePath $LogFilePath
            }
        }
    }

    Write-Log -Message "User sync for '$WorkspaceName': $added added, $updated updated." -Level Info -LogFilePath $LogFilePath
}

function Test-WorkspaceHasXmlaEndpoint {
    <#
    .SYNOPSIS
        Checks whether a workspace supports XMLA endpoint operations.
    .DESCRIPTION
        Returns $true if the workspace is on a dedicated capacity (Premium, PPU, EM, or Fabric),
        which is required for XMLA backup/restore.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Workspace
    )

    return [bool]$Workspace.IsOnDedicatedCapacity
}

function Get-CapacityStatus {
    <#
    .SYNOPSIS
        Checks if a capacity is active and available for operations.
    .DESCRIPTION
        Queries the Power BI Admin API (list all capacities) to determine if a
        capacity is in an active state. Uses the list endpoint rather than the
        individual capacity endpoint, which does not support Fabric F-SKU capacities.
        Returns $true if active, $false if paused/inactive or if the check fails.
    .OUTPUTS
        Boolean indicating whether the capacity is active.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$CapacityId,

        [string]$LogFilePath
    )

    try {
        $response = Invoke-PowerBIRestMethod -Url "https://api.powerbi.com/v1.0/myorg/admin/capacities" -Method Get -ErrorAction Stop | ConvertFrom-Json
        $capacity = $response.value | Where-Object { $_.id -eq $CapacityId } | Select-Object -First 1

        if (-not $capacity) {
            Write-Log -Message "  Capacity $CapacityId not found in admin capacities list." -Level Warning -LogFilePath $LogFilePath
            return $true  # Not found in list — assume active, let individual calls fail with clear errors
        }

        if ($capacity.state -eq "Active") {
            return $true
        }
        else {
            Write-Log -Message "  Capacity $CapacityId ($($capacity.displayName)) is in state: $($capacity.state)" -Level Warning -LogFilePath $LogFilePath
            return $false
        }
    }
    catch {
        Write-Log -Message "  Warning: Could not retrieve capacity status for $CapacityId : $($_.Exception.Message)" -Level Warning -LogFilePath $LogFilePath
        return $true  # Assume active if admin API fails — individual calls will fail with meaningful errors
    }
}

Export-ModuleMember -Function @(
    'Write-Log'
    'Connect-PBIServiceAuthenticated'
    'Get-PBIAccessTokenString'
    'Get-TenantDataflowStorageId'
    'Connect-WorkspaceToDataflowStorage'
    'Test-WorkspaceMatchesFilter'
    'Test-DatasetMatchesFilter'
    'Import-BackupConfig'
    'Get-CapacityIdsByName'
    'Get-CapacityStatus'
    'Get-WorkspaceDetailedMetadata'
    'Export-WorkspaceMetadata'
    'Import-WorkspaceMetadata'
    'New-OrUpdateWorkspace'
    'Sync-WorkspaceUsers'
    'Test-WorkspaceHasXmlaEndpoint'
)
