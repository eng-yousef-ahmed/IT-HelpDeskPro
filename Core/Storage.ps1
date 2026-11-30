# ==========================================================
# IT HELP DESK PRO v9.1
# Core Storage Module
# PowerShell 5.1 Compatible
#
# IMPORTANT: this file is dot-sourced by the main script.
# Do NOT call Set-StrictMode at file level: it would leak into the
# caller and break property checks such as `if ($Result.Failed)`.
# Strict mode is enabled INSIDE each function instead.
# ==========================================================

$Script:AppStorageBase = $null

# ----------------------------------------------------------
# Defaults
# ----------------------------------------------------------
function Get-AppDefaultSettings {
    [CmdletBinding()]
    param()

    return [ordered]@{
        ConfirmActions      = $true
        CreateRestorePoint  = $true
        AutoScanOnStart     = $true
        LogRetentionDays    = 30
        ReportRetentionDays = 90
        DefaultPingHost     = '8.8.8.8'
        DefaultDnsHost      = 'google.com'
        LastFirewallFolder  = ''
        UpdateFolder        = ''
        AutoCheckUpdates    = $false
        Language            = 'en'
        SafeMode            = $false
        FavoriteFixes       = 'internet,dns,wifi,slowpc'
        StartPage           = 'Dashboard'
        UpdateMode          = 'Notify'
        UpdateUrl           = ''
        BrandName           = ''
        BrandLogoFile       = ''
    }
}

# ----------------------------------------------------------
# Storage location
#   Default : %LOCALAPPDATA%\ITHelpDeskPro
#   Portable: create an empty file named "portable.flag" next to the
#             main script -> data is kept in <app folder>\Data
# ----------------------------------------------------------
function Resolve-AppStorageBase {
    [CmdletBinding()]
    param([string]$AppRoot)

    Set-StrictMode -Version 2.0

    $LocalBase = Join-Path $env:LOCALAPPDATA 'ITHelpDeskPro'

    if ([string]::IsNullOrWhiteSpace($AppRoot)) { return $LocalBase }

    $Flag = Join-Path $AppRoot 'portable.flag'
    if (-not (Test-Path -LiteralPath $Flag -PathType Leaf)) { return $LocalBase }

    $DataPath = Join-Path $AppRoot 'Data'

    try {
        if (-not (Test-Path -LiteralPath $DataPath -PathType Container)) {
            New-Item -ItemType Directory -Path $DataPath -Force -ErrorAction Stop | Out-Null
        }

        $Probe = Join-Path $DataPath ('.write_test_{0}' -f [guid]::NewGuid().ToString('N'))
        Set-Content -LiteralPath $Probe -Value 'x' -ErrorAction Stop
        Remove-Item -LiteralPath $Probe -Force -ErrorAction SilentlyContinue

        return $DataPath
    }
    catch {
        # Read-only media (CD/USB write-protected): fall back to the profile.
        return $LocalBase
    }
}

function Get-AppStoragePaths {
    [CmdletBinding()]
    param()

    Set-StrictMode -Version 2.0

    $BasePath = $Script:AppStorageBase
    if ([string]::IsNullOrWhiteSpace($BasePath)) {
        $BasePath = Join-Path $env:LOCALAPPDATA 'ITHelpDeskPro'
    }

    [PSCustomObject]@{
        Base     = $BasePath
        Config   = Join-Path $BasePath 'Config'
        Logs     = Join-Path $BasePath 'Logs'
        Reports  = Join-Path $BasePath 'Reports'
        Backups  = Join-Path $BasePath 'Backups'
        Portable = ($BasePath -notlike (Join-Path $env:LOCALAPPDATA '*'))
    }
}

function Initialize-AppStorage {
    [CmdletBinding()]
    param([string]$AppRoot)

    Set-StrictMode -Version 2.0

    try {
        if ($PSBoundParameters.ContainsKey('AppRoot')) {
            $Script:AppStorageBase = Resolve-AppStorageBase -AppRoot $AppRoot
        }

        $Paths = Get-AppStoragePaths

        foreach ($Path in @($Paths.Base, $Paths.Config, $Paths.Logs, $Paths.Reports, $Paths.Backups)) {
            if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
                New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop | Out-Null
            }
        }

        return $Paths
    }
    catch {
        throw "Unable to initialize IT Help Desk Pro storage: $($_.Exception.Message)"
    }
}

# ----------------------------------------------------------
# Logging (never throws)
# ----------------------------------------------------------
function Write-AppLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Message,

        [ValidateSet('INFO', 'WARNING', 'ERROR', 'DEBUG')]
        [string]$Level = 'INFO',

        [string]$Source = 'ITHelpDeskPro'
    )

    Set-StrictMode -Version 2.0

    try {
        $Paths = Get-AppStoragePaths

        if (-not (Test-Path -LiteralPath $Paths.Logs -PathType Container)) {
            New-Item -ItemType Directory -Path $Paths.Logs -Force -ErrorAction Stop | Out-Null
        }

        $LogFile     = Join-Path $Paths.Logs ('App_{0}.log' -f (Get-Date -Format 'yyyyMMdd'))
        $Timestamp   = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        $SafeSource  = $Source  -replace '[\r\n\t]', ' '
        $SafeMessage = $Message -replace '[\r\n]+', ' '

        $Line = '[{0}] [{1}] [{2}] [{3}] {4}' -f $Timestamp, $Level, $env:USERNAME, $SafeSource, $SafeMessage

        Add-Content -LiteralPath $LogFile -Value $Line -Encoding UTF8 -ErrorAction Stop
    }
    catch {
        # Logging must never crash the main application (and a GUI has no console).
        Write-Verbose "IT Help Desk Pro logging failed: $($_.Exception.Message)"
    }
}

function Remove-AppOldFiles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Folder,
        [int]$OlderThanDays = 0,
        [string]$Filter = '*'
    )

    Set-StrictMode -Version 2.0

    if ($OlderThanDays -lt 1) { return 0 }
    if (-not (Test-Path -LiteralPath $Folder -PathType Container)) { return 0 }

    $Limit   = (Get-Date).AddDays(-$OlderThanDays)
    $Removed = 0

    foreach ($File in @(Get-ChildItem -LiteralPath $Folder -Filter $Filter -File -ErrorAction SilentlyContinue)) {
        if ($File.LastWriteTime -lt $Limit) {
            try {
                Remove-Item -LiteralPath $File.FullName -Force -ErrorAction Stop
                $Removed++
            }
            catch { }
        }
    }

    return $Removed
}

# ----------------------------------------------------------
# Configuration (Config\Settings.json)
# ----------------------------------------------------------
function Get-AppConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Name,

        $DefaultValue = $null
    )

    Set-StrictMode -Version 2.0

    $Paths      = Get-AppStoragePaths
    $ConfigFile = Join-Path $Paths.Config 'Settings.json'

    if (-not (Test-Path -LiteralPath $ConfigFile -PathType Leaf)) {
        return $DefaultValue
    }

    try {
        $Settings = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 -ErrorAction Stop |
            ConvertFrom-Json -ErrorAction Stop

        $Property = $Settings.PSObject.Properties[$Name]

        if ($null -eq $Property) { return $DefaultValue }

        return $Property.Value
    }
    catch {
        Write-AppLog -Level WARNING -Source 'Storage' `
            -Message "Could not read setting '$Name': $($_.Exception.Message)"
        return $DefaultValue
    }
}

function Set-AppConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Name,

        [AllowNull()]
        $Value
    )

    Set-StrictMode -Version 2.0

    $Paths      = Initialize-AppStorage
    $ConfigFile = Join-Path $Paths.Config 'Settings.json'

    try {
        $Settings = [ordered]@{}

        if (Test-Path -LiteralPath $ConfigFile -PathType Leaf) {
            try {
                $Existing = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 -ErrorAction Stop |
                    ConvertFrom-Json -ErrorAction Stop

                foreach ($Property in $Existing.PSObject.Properties) {
                    $Settings[$Property.Name] = $Property.Value
                }
            }
            catch {
                Write-AppLog -Level WARNING -Source 'Storage' `
                    -Message 'Existing settings file was invalid; a new settings file will be created.'
            }
        }

        $Settings[$Name] = $Value

        $Json     = $Settings | ConvertTo-Json -Depth 10
        $TempFile = "$ConfigFile.tmp"

        Set-Content -LiteralPath $TempFile -Value $Json -Encoding UTF8 -ErrorAction Stop
        Move-Item -LiteralPath $TempFile -Destination $ConfigFile -Force -ErrorAction Stop

        return $true
    }
    catch {
        Write-AppLog -Level ERROR -Source 'Storage' `
            -Message "Could not save setting '$Name': $($_.Exception.Message)"
        throw
    }
}

# All settings at once: defaults + saved values, with type coercion so a
# hand-edited Settings.json can never produce a wrong type.
function Get-AppSettings {
    [CmdletBinding()]
    param()

    Set-StrictMode -Version 2.0

    $Result = Get-AppDefaultSettings

    foreach ($Key in @($Result.Keys)) {
        $Default = $Result[$Key]
        $Saved   = Get-AppConfig -Name $Key -DefaultValue $Default

        try {
            if     ($Default -is [bool]) { $Result[$Key] = [System.Convert]::ToBoolean($Saved) }
            elseif ($Default -is [int])  { $Result[$Key] = [System.Convert]::ToInt32($Saved) }
            else                         { $Result[$Key] = [string]$Saved }
        }
        catch {
            $Result[$Key] = $Default
        }
    }

    return $Result
}

function Save-AppSettings {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)]$Settings)

    Set-StrictMode -Version 2.0

    foreach ($Key in @((Get-AppDefaultSettings).Keys)) {
        if ($Settings.Contains($Key)) {
            [void](Set-AppConfig -Name $Key -Value $Settings[$Key])
        }
    }
}
