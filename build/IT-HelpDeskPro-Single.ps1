#Requires -Version 5.1
# ==========================================================
# IT HELP DESK PRO
# Main Application
# PowerShell 5.1 + WPF
# Portable Edition - single file
# ==========================================================
#
# Architecture notes
#  * The UI thread never runs slow work. Every operation executes in its
#    own PowerShell runspace (Start-AppOperation) and is polled by a
#    DispatcherTimer, so the window never freezes.
#  * Worker functions are named Invoke-Worker* and are injected, together
#    with the shared helpers, into each background runspace.
#  * Workers return one object: New-OpResult (Ok / Message / Text / Data).
# ==========================================================

$script:AppVersion = '9.8'
$script:SelfPath   = $PSCommandPath
$script:AppRoot    = $PSScriptRoot

# When compiled to .exe (ps2exe) there is no script path: use the folder of the exe.
$script:ExePath = $null
if ([string]::IsNullOrWhiteSpace($script:SelfPath)) {
    try {
        $ProcPath = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        if ($ProcPath -and ([IO.Path]::GetFileNameWithoutExtension($ProcPath) -notin @('powershell', 'pwsh', 'powershell_ise'))) {
            $script:ExePath = $ProcPath
            $script:AppRoot = Split-Path -Parent $ProcPath
        }
    } catch { }
}

if ([string]::IsNullOrWhiteSpace($script:AppRoot)) {
    if ($MyInvocation.MyCommand.Path) {
        $script:AppRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
    }
    else {
        $script:AppRoot = (Get-Location).Path
    }
}

# ==========================================================
# 1. WPF NEEDS A STA THREAD
# ==========================================================

# Auto-elevate: the toolkit is built for maintenance work and needs Administrator rights.
# If the user declines the UAC prompt, the app still opens in limited mode.
$IsAdminNow = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $IsAdminNow -and $script:SelfPath -and -not $env:ITHD_NOELEVATE) {
    try {
        $HostExe = (Get-Process -Id $PID).Path
        Start-Process -FilePath $HostExe -Verb RunAs -ErrorAction Stop -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden',
            '-File', ('"{0}"' -f $script:SelfPath)
        ) | Out-Null
        return
    }
    catch { }   # UAC declined -> continue with limited rights
}

if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {

    if ($script:SelfPath) {
        $HostExe = (Get-Process -Id $PID).Path
        Start-Process -FilePath $HostExe -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA',
            '-File', ('"{0}"' -f $script:SelfPath)
        ) | Out-Null
    }
    else {
        Write-Warning 'IT Help Desk Pro must run in an STA session. Start PowerShell with the -STA switch.'
    }

    return
}

# ==========================================================
# 2. LOAD WPF ASSEMBLIES
# ==========================================================

try {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms
}
catch {
    Write-Error "WPF could not be loaded. IT Help Desk Pro requires Windows. $($_.Exception.Message)"
    return
}

function Show-FatalError {
    param([string]$Message)

    [void][System.Windows.MessageBox]::Show(
        $Message,
        'IT Help Desk Pro',
        [System.Windows.MessageBoxButton]::OK,
        [System.Windows.MessageBoxImage]::Error
    )
}

# ==========================================================
# 3. LOAD STORAGE MODULE
# ==========================================================

# ---- Embedded storage module ----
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
$Script:AppDefaultPortable = $true   # single-file edition: data is kept next to the program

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
    if (-not $Script:AppDefaultPortable -and -not (Test-Path -LiteralPath $Flag -PathType Leaf)) { return $LocalBase }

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

# ---- end storage module ----


try {
    $null = Initialize-AppStorage -AppRoot $script:AppRoot
}
catch {
    Show-FatalError $_.Exception.Message
    return
}

$script:Settings = Get-AppSettings

$script:IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)

# ==========================================================
# 4. SHARED HELPERS
#    These functions are also injected into every worker runspace,
#    so they must NOT touch the UI or any $script: variable.
# ==========================================================

function Get-SafeValue {
    param(
        $Value,
        [string]$Default = 'Not Available'
    )

    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string]$Value)) {
        return $Default
    }

    return [string]$Value
}

function Get-IPv4Address {
    param($Addresses)

    if ($null -eq $Addresses) { return 'Not Available' }

    foreach ($Address in @($Addresses)) {
        if ([string]$Address -match '^\d{1,3}(\.\d{1,3}){3}$') {
            return [string]$Address
        }
    }

    return 'Not Available'
}

function ConvertTo-SizeText {
    param([double]$Bytes)

    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }

    return ('{0:N0} B' -f $Bytes)
}

function Get-FolderSizeBytes {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return [int64]0 }

    $Sum = (Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue |
        Measure-Object -Property Length -Sum).Sum

    if ($null -eq $Sum) { return [int64]0 }

    return [int64]$Sum
}

function Test-ProtectedPath {
    param([string]$Path)

    try   { $Full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\') }
    catch { return $true }

    if ([string]::IsNullOrEmpty($Full)) { return $true }

    $Root = [System.IO.Path]::GetPathRoot($Full)
    if ($Root) { $Root = $Root.TrimEnd('\') }
    if ($Full -eq $Root) { return $true }

    $Win = ([string]$env:windir).TrimEnd('\')
    if ($Win -and ($Full -ieq $Win -or $Full.StartsWith($Win + '\', [System.StringComparison]::OrdinalIgnoreCase))) {
        return $true
    }

    $Exact = @(
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        $env:ProgramData,
        (Join-Path ([string]$env:SystemDrive) 'Users')
    ) | Where-Object { $_ }

    foreach ($Item in $Exact) {
        if ($Full -ieq ([string]$Item).TrimEnd('\')) { return $true }
    }

    return $false
}

function Write-Sink {
    param($Sink, [string]$Text)

    if ($null -ne $Sink) { $Sink.Enqueue($Text) }
}

function New-OpResult {
    param(
        [bool]$Ok,
        [string]$Message = '',
        [string]$Text = '',
        $Data = $null
    )

    [pscustomobject]@{
        Ok      = $Ok
        Message = $Message
        Text    = $Text
        Data    = $Data
    }
}

function Remove-ChildItemsSafe {
    # Deletes the TOP-LEVEL children of a folder (recursively) and reports real counts.
    param(
        [string]$Path,
        [switch]$DryRun
    )

    $Result = [pscustomobject]@{ Deleted = 0; Failed = 0; Bytes = [int64]0 }

    if (-not (Test-Path -LiteralPath $Path)) { return $Result }

    foreach ($Item in @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue)) {

        $Size = [int64]0
        if ($Item.PSIsContainer) { $Size = Get-FolderSizeBytes $Item.FullName }
        else                     { $Size = [int64]$Item.Length }

        if ($DryRun) {
            $Result.Deleted++
            $Result.Bytes += $Size
            continue
        }

        try {
            $IsLink = ($Item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0

            if ($IsLink -and $Item.PSIsContainer) {
                # Remove only the junction itself, never follow it.
                [System.IO.Directory]::Delete($Item.FullName, $false)
            }
            else {
                Remove-Item -LiteralPath $Item.FullName -Recurse -Force -ErrorAction Stop
            }

            $Result.Deleted++
            $Result.Bytes += $Size
        }
        catch {
            $Result.Failed++
        }
    }

    return $Result
}

function ConvertTo-CleanToolOutput {
    # Console tools redraw progress with carriage returns; keep only the last redraw of each line.
    param([string]$Text)

    if ([string]::IsNullOrEmpty($Text)) { return '' }

    $Text  = $Text.Replace([string][char]0, '')
    $Lines = New-Object System.Collections.Generic.List[string]

    foreach ($Raw in ($Text -split "`r?`n")) {
        $Segments = $Raw -split "`r"
        $Line     = ([string]$Segments[$Segments.Count - 1]).TrimEnd()

        if ($Line.Trim().Length -gt 0) { $Lines.Add($Line) }
    }

    return ($Lines -join "`r`n")
}

function Invoke-ExternalTool {
    # Runs a console tool hidden, with a heartbeat to the sink, and returns { ExitCode; Output }.
    param(
        [string]$FilePath,
        [string]$Arguments = '',
        $Sink = $null,
        [switch]$Unicode,
        [switch]$Utf8,        # for child PowerShell sessions that were told to write UTF-8
        [int]$HeartbeatSeconds = 20
    )

    $Info = New-Object System.Diagnostics.ProcessStartInfo
    $Info.FileName               = $FilePath
    $Info.Arguments              = $Arguments
    $Info.UseShellExecute        = $false
    $Info.CreateNoWindow         = $true
    $Info.RedirectStandardInput  = $true
    $Info.RedirectStandardOutput = $true
    $Info.RedirectStandardError  = $true

    if ($Unicode) {
        # sfc.exe writes UTF-16 when its output is redirected.
        $Encoding = [System.Text.Encoding]::Unicode
    }
    elseif ($Utf8) {
        $Encoding = New-Object System.Text.UTF8Encoding($false)
    }
    else {
        try   { $Encoding = [System.Text.Encoding]::GetEncoding([System.Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage) }
        catch { $Encoding = [System.Text.Encoding]::Default }
    }

    $Info.StandardOutputEncoding = $Encoding
    $Info.StandardErrorEncoding  = $Encoding

    $Process = New-Object System.Diagnostics.Process
    $Process.StartInfo = $Info
    $Started = Get-Date

    try {
        [void]$Process.Start()

        # Some tools (gpupdate) may ask a question; close stdin so they never wait for input.
        $Process.StandardInput.Close()

        $OutTask = $Process.StandardOutput.ReadToEndAsync()
        $ErrTask = $Process.StandardError.ReadToEndAsync()

        while (-not $Process.WaitForExit($HeartbeatSeconds * 1000)) {
            $Elapsed = (Get-Date) - $Started
            Write-Sink $Sink ('... still running ({0} min {1:00} s)' -f [int][math]::Floor($Elapsed.TotalMinutes), $Elapsed.Seconds)
        }

        $Process.WaitForExit()

        $Combined = [string]$OutTask.Result + "`n" + [string]$ErrTask.Result

        return [pscustomobject]@{
            ExitCode = $Process.ExitCode
            Output   = (ConvertTo-CleanToolOutput $Combined)
        }
    }
    finally {
        $Process.Dispose()
    }
}

function New-RestorePointSafe {
    param([string]$Description)

    try {
        Enable-ComputerRestore -Drive ($env:SystemDrive + '\') -ErrorAction SilentlyContinue

        Checkpoint-Computer -Description ('IT Help Desk Pro - ' + $Description) `
            -RestorePointType MODIFY_SETTINGS `
            -WarningVariable RpWarning -WarningAction SilentlyContinue -ErrorAction Stop

        if ($RpWarning) {
            return ('Restore point not created: ' + (($RpWarning | ForEach-Object { $_.ToString() }) -join ' '))
        }

        return 'Restore point created.'
    }
    catch {
        return ('Restore point skipped: ' + $_.Exception.Message)
    }
}

function Get-BlockExeFiles {
    param([string]$Path)

    return @(Get-ChildItem -LiteralPath $Path -Recurse -Filter *.exe -File -ErrorAction SilentlyContinue)
}

function Get-FirewallBlockMap {
    # program (lower-case) -> list of { Name; DisplayName; Direction }
    # Includes rules created by this app and by earlier IT Help Desk / IT Manager versions.
    $Map   = @{}
    $Seen  = @{}
    $Rules = @()

    $Rules += @(Get-NetFirewallRule -Group 'ITHelpDesk' -ErrorAction SilentlyContinue)
    $Rules += @(Get-NetFirewallRule -DisplayName 'BLOCK-*' -ErrorAction SilentlyContinue)

    foreach ($Rule in $Rules) {

        if ($Seen.ContainsKey($Rule.Name)) { continue }
        $Seen[$Rule.Name] = $true

        $Program = $null
        try   { $Program = (Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $Rule -ErrorAction Stop).Program }
        catch { continue }

        if (-not $Program -or $Program -eq 'Any') { continue }

        $Key = ([string]$Program).ToLowerInvariant()

        if (-not $Map.ContainsKey($Key)) {
            $Map[$Key] = New-Object System.Collections.ArrayList
        }

        [void]$Map[$Key].Add([pscustomobject]@{
            Name        = $Rule.Name
            DisplayName = $Rule.DisplayName
            Direction   = [string]$Rule.Direction
        })
    }

    return $Map
}

function Test-PingHost {
    param(
        [string]$Target,
        [int]$Count = 2,
        [int]$TimeoutMs = 1500
    )

    $Ping    = New-Object System.Net.NetworkInformation.Ping
    $Replies = 0
    $Total   = 0

    try {
        for ($i = 1; $i -le $Count; $i++) {
            try {
                $Reply = $Ping.Send($Target, $TimeoutMs)
                if ($Reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
                    $Replies++
                    $Total += $Reply.RoundtripTime
                }
            }
            catch { }
        }
    }
    finally { $Ping.Dispose() }

    $Average = 0
    if ($Replies -gt 0) { $Average = [math]::Round($Total / $Replies, 0) }

    [pscustomobject]@{ Success = ($Replies -gt 0); Replies = $Replies; Sent = $Count; AverageMs = $Average }
}

function Convert-DnsRecordToText {
    param($Record)

    $Data = $null

    foreach ($Property in 'IPAddress', 'NameHost', 'NameExchange', 'PrimaryServer') {
        if ($Record.PSObject.Properties[$Property] -and $Record.$Property) {
            $Data = [string]$Record.$Property
            break
        }
    }

    if (-not $Data -and $Record.PSObject.Properties['Strings'] -and $Record.Strings) {
        $Data = ($Record.Strings -join ' ')
    }

    if (-not $Data) { $Data = '-' }

    return ('{0} | Type: {1} | TTL: {2} | Data: {3}' -f $Record.Name, $Record.Type, $Record.TTL, $Data)
}

$script:SharedHelperNames = @(
    'Get-SafeValue', 'Get-IPv4Address', 'ConvertTo-SizeText', 'Get-FolderSizeBytes',
    'Test-ProtectedPath', 'Write-Sink', 'New-OpResult', 'Remove-ChildItemsSafe',
    'ConvertTo-CleanToolOutput', 'Invoke-ExternalTool', 'New-RestorePointSafe',
    'Get-BlockExeFiles', 'Get-FirewallBlockMap', 'Test-PingHost', 'Convert-DnsRecordToText'
)

# ==========================================================
# 5. BACKGROUND WORKERS (run in their own runspace, never touch the UI)
# ==========================================================

# ---- 5.1 System summary and diagnostics ----

#    Every worker: param($A, $Sink) and returns ONE New-OpResult.
#    $A = argument hashtable, $Sink = thread-safe queue for live output.
function Invoke-WorkerQuickScan {
    param($A, $Sink)

    $D = [ordered]@{
        Computer = $env:COMPUTERNAME
        Windows  = 'Not Available'
        RAM      = 'Not Available'
        Serial   = 'Not Available'
        CPU      = 'Not Available'
        Uptime   = 'Not Available'
        DiskC    = 'Not Available'
        IP       = 'Not Available'
    }

    try {
        $OS = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $D.Windows = [string]$OS.Caption
        $Up = (Get-Date) - $OS.LastBootUpTime
        $D.Uptime = '{0}d {1}h {2}m' -f $Up.Days, $Up.Hours, $Up.Minutes
    } catch { }

    try {
        $CS = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
        $D.RAM = '{0} GB' -f [math]::Round($CS.TotalPhysicalMemory / 1GB, 2)
    } catch { }

    try {
        $Bios   = Get-CimInstance Win32_BIOS -ErrorAction Stop | Select-Object -First 1
        $Serial = Get-SafeValue $Bios.SerialNumber
        if ($Serial -match 'To Be Filled|Default String|System Serial Number|Not Specified|0123456789') {
            $Serial = 'Not Available'
        }
        $D.Serial = $Serial
    } catch { }

    try {
        $Cpu = Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1
        $D.CPU = (([string]$Cpu.Name) -replace '\s+', ' ').Trim()
    } catch { }

    try {
        $Disk = Get-CimInstance Win32_LogicalDisk -Filter ("DeviceID='{0}'" -f $env:SystemDrive) -ErrorAction Stop |
            Select-Object -First 1
        if ($Disk -and $Disk.Size) {
            $D.DiskC = '{0} free of {1}' -f (ConvertTo-SizeText $Disk.FreeSpace), (ConvertTo-SizeText $Disk.Size)
        }
    } catch { }

    try {
        $Cfg = Get-CimInstance Win32_NetworkAdapterConfiguration -Filter 'IPEnabled=True' -ErrorAction Stop |
            Where-Object { $_.DefaultIPGateway } | Select-Object -First 1
        if ($Cfg) { $D.IP = Get-IPv4Address $Cfg.IPAddress }
    } catch { }

    New-OpResult $true 'Summary scan completed.' '' ([pscustomobject]$D)
}

function Invoke-WorkerDiagnostics {
    param($A, $Sink)

    $L        = New-Object System.Collections.Generic.List[string]
    $Findings = New-Object System.Collections.Generic.List[string]
    $Dash     = $null

    $OS       = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    $Computer = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
    $Cpu      = Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1
    $RamGB    = [math]::Round($Computer.TotalPhysicalMemory / 1GB, 2)

    $Serial = 'Not Available'
    try {
        $BiosMain = Get-CimInstance Win32_BIOS -ErrorAction Stop | Select-Object -First 1
        $Serial   = Get-SafeValue $BiosMain.SerialNumber
        if ($Serial -match 'To Be Filled|Default String|System Serial Number|Not Specified|0123456789') { $Serial = 'Not Available' }
    } catch { }

    $Uptime = (Get-Date) - $OS.LastBootUpTime

    $L.Add('IT HELP DESK PRO')
    $L.Add('SYSTEM DIAGNOSTICS REPORT')
    $L.Add('')
    $L.Add('Date: ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    $L.Add('Computer Name: ' + $env:COMPUTERNAME)
    $L.Add('Username: ' + $env:USERNAME)
    $L.Add('Serial Number: ' + $Serial)
    $L.Add('')
    $L.Add('WINDOWS INFORMATION')
    $L.Add('==========================================')
    $L.Add('')
    $L.Add('Windows: ' + $OS.Caption)
    $L.Add('Version: ' + $OS.Version)
    $L.Add('Build: ' + $OS.BuildNumber)
    $L.Add('Architecture: ' + $OS.OSArchitecture)
    $L.Add(('Uptime: {0}d {1}h {2}m' -f $Uptime.Days, $Uptime.Hours, $Uptime.Minutes))
    $L.Add('')
    $L.Add('PROCESSOR INFORMATION')
    $L.Add('==========================================')
    $L.Add('')
    $L.Add('Processor: ' + (([string]$Cpu.Name) -replace '\s+', ' ').Trim())
    $L.Add(('Cores / Threads: {0} / {1}' -f $Cpu.NumberOfCores, $Cpu.NumberOfLogicalProcessors))
    $L.Add('Installed RAM: ' + $RamGB + ' GB')
    $L.Add('')

    if ($RamGB -lt 4)          { $Findings.Add("Low memory: only $RamGB GB of RAM installed.") }
    if ($Uptime.TotalDays -gt 30) { $Findings.Add(('The PC has not been restarted for {0} days.' -f [int]$Uptime.TotalDays)) }

    Write-Sink $Sink 'Collecting hardware information...'

    $L.Add('HARDWARE DIAGNOSTICS')
    $L.Add('==========================================')

    # Motherboard
    $L.Add('')
    $L.Add('MOTHERBOARD')
    try {
        $Board = Get-CimInstance Win32_BaseBoard -ErrorAction Stop
        $L.Add('Manufacturer: ' + (Get-SafeValue $Board.Manufacturer))
        $L.Add('Product: ' + (Get-SafeValue $Board.Product))
        $L.Add('Version: ' + (Get-SafeValue $Board.Version))
    } catch { $L.Add('Motherboard information unavailable.') }

    # BIOS
    $L.Add('')
    $L.Add('BIOS INFORMATION')
    try {
        $Bios = Get-CimInstance Win32_BIOS -ErrorAction Stop | Select-Object -First 1
        $BiosDate = 'Not Available'
        if ($Bios.ReleaseDate -is [datetime]) { $BiosDate = $Bios.ReleaseDate.ToString('yyyy-MM-dd') }
        $L.Add('Manufacturer: ' + (Get-SafeValue $Bios.Manufacturer))
        $L.Add('Version: ' + (Get-SafeValue $Bios.SMBIOSBIOSVersion))
        $L.Add('Release Date: ' + $BiosDate)
    } catch { $L.Add('BIOS information unavailable.') }

    # RAM modules
    $L.Add('')
    $L.Add('RAM MODULES')
    try {
        $Number = 0
        foreach ($Module in @(Get-CimInstance Win32_PhysicalMemory -ErrorAction Stop)) {
            $Number++
            $L.Add('')
            $L.Add('RAM Module: ' + $Number)
            $L.Add('Slot: ' + (Get-SafeValue $Module.DeviceLocator))
            $L.Add('Capacity: ' + [math]::Round($Module.Capacity / 1GB, 2) + ' GB')
            $L.Add('Speed: ' + (Get-SafeValue $Module.Speed) + ' MHz')
        }
    } catch { $L.Add('RAM module information unavailable.') }

    # Physical disks (WMI)
    $L.Add('')
    $L.Add('PHYSICAL DISKS')
    try {
        foreach ($Disk in @(Get-CimInstance Win32_DiskDrive -ErrorAction Stop)) {
            $Capacity = 'Unknown'
            if ($Disk.Size) { $Capacity = [math]::Round([double]$Disk.Size / 1GB, 2) }
            $L.Add('')
            $L.Add('Disk Model: ' + (Get-SafeValue $Disk.Model))
            $L.Add('Interface: ' + (Get-SafeValue $Disk.InterfaceType))
            $L.Add('Capacity: ' + $Capacity + ' GB')
            $L.Add('Media Type: ' + (Get-SafeValue $Disk.MediaType))
        }
    } catch { $L.Add('Physical disk information unavailable.') }

    Write-Sink $Sink 'Checking disk health...'

    # Disk health
    $L.Add('')
    $L.Add('DISK HEALTH DIAGNOSTICS')
    $L.Add('==========================================')
    try {
        foreach ($Disk in @(Get-PhysicalDisk -ErrorAction Stop)) {

            $Size = 'Unknown'
            if ($Disk.Size) { $Size = ([math]::Round([double]$Disk.Size / 1GB, 2)).ToString() + ' GB' }

            $L.Add('')
            $L.Add('Disk: ' + (Get-SafeValue $Disk.FriendlyName))
            $L.Add('Health Status: ' + (Get-SafeValue $Disk.HealthStatus))
            $L.Add('Operational Status: ' + (Get-SafeValue ($Disk.OperationalStatus -join ', ')))
            $L.Add('Media Type: ' + (Get-SafeValue $Disk.MediaType))
            $L.Add('Bus Type: ' + (Get-SafeValue $Disk.BusType))
            $L.Add('Capacity: ' + $Size)

            if ([string]$Disk.HealthStatus -ne 'Healthy') {
                $Findings.Add(('Disk "{0}" reports health status: {1}. Back up data immediately.' -f $Disk.FriendlyName, $Disk.HealthStatus))
            }

            try {
                $Counters = Get-StorageReliabilityCounter -PhysicalDisk $Disk -ErrorAction Stop
                if ($Counters) {
                    if ($null -ne $Counters.Temperature)      { $L.Add('Temperature: ' + $Counters.Temperature + ' C') }
                    if ($null -ne $Counters.Wear)             { $L.Add('Wear: ' + $Counters.Wear + '%') }
                    if ($null -ne $Counters.PowerOnHours)     { $L.Add('Power On Hours: ' + $Counters.PowerOnHours) }
                    if ($null -ne $Counters.ReadErrorsTotal)  { $L.Add('Read Errors: ' + $Counters.ReadErrorsTotal) }
                    if ($null -ne $Counters.WriteErrorsTotal) { $L.Add('Write Errors: ' + $Counters.WriteErrorsTotal) }
                    if ($null -ne $Counters.Wear -and [int]$Counters.Wear -ge 80) {
                        $Findings.Add(('SSD "{0}" wear is {1}%.' -f $Disk.FriendlyName, $Counters.Wear))
                    }
                }
                else { $L.Add('Reliability Counters: Not Available') }
            }
            catch { $L.Add('Reliability Counters: Not Supported (or Administrator rights needed)') }

            $L.Add('------------------------------------------')
        }
    }
    catch {
        $L.Add('Physical disk health information unavailable.')
        try {
            foreach ($Fallback in @(Get-CimInstance Win32_DiskDrive -ErrorAction Stop)) {
                $L.Add('')
                $L.Add('Disk: ' + $Fallback.Model)
                $L.Add('Windows Disk Status: ' + $Fallback.Status)
                $L.Add('SMART Predictive Failure: Not Verified')
            }
        } catch { $L.Add('Fallback disk check unavailable.') }
    }

    # Logical drives
    $L.Add('')
    $L.Add('LOGICAL DRIVES')
    try {
        foreach ($Drive in @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop)) {

            if (-not $Drive.Size -or $Drive.Size -eq 0) { continue }

            $DriveSize = [math]::Round([double]$Drive.Size / 1GB, 2)
            $DriveFree = [math]::Round([double]$Drive.FreeSpace / 1GB, 2)
            $DriveUsed = [math]::Round($DriveSize - $DriveFree, 2)
            $FreePct   = [math]::Round(($DriveFree / $DriveSize) * 100, 1)

            $L.Add('')
            $L.Add('Drive: ' + $Drive.DeviceID)
            $L.Add('File System: ' + (Get-SafeValue $Drive.FileSystem))
            $L.Add('Total Space: ' + $DriveSize + ' GB')
            $L.Add('Used Space: ' + $DriveUsed + ' GB')
            $L.Add(('Free Space: {0} GB ({1}%)' -f $DriveFree, $FreePct))

            if ($FreePct -lt 10) {
                $Findings.Add(('Drive {0} is almost full: only {1}% free.' -f $Drive.DeviceID, $FreePct))
            }
            elseif ($FreePct -lt 15) {
                $Findings.Add(('Drive {0} is running low on space: {1}% free.' -f $Drive.DeviceID, $FreePct))
            }
        }
    } catch { $L.Add('Logical drive information unavailable.') }

    # GPU
    $L.Add('')
    $L.Add('GRAPHICS CARDS')
    try {
        foreach ($Gpu in @(Get-CimInstance Win32_VideoController -ErrorAction Stop)) {
            $Memory = 'Not Available'
            if ($Gpu.AdapterRAM) { $Memory = ([math]::Round([double]$Gpu.AdapterRAM / 1MB, 0)).ToString() + ' MB' }
            $L.Add('')
            $L.Add('GPU Name: ' + (Get-SafeValue $Gpu.Name))
            $L.Add('Adapter RAM: ' + $Memory)
        }
    } catch { $L.Add('Graphics information unavailable.') }

    Write-Sink $Sink 'Collecting network information...'

    # Network
    $L.Add('')
    $L.Add('NETWORK DIAGNOSTICS')
    $L.Add('==========================================')

    $OnlineWithoutGateway = $false
    $OnlineCount = 0

    try {
        $Adapters = @(Get-NetAdapter -ErrorAction Stop | Sort-Object Name)
        $Configs  = @(Get-CimInstance Win32_NetworkAdapterConfiguration -ErrorAction SilentlyContinue)

        foreach ($Adapter in $Adapters) {

            $Status = 'Offline'
            if ($Adapter.Status -eq 'Up') { $Status = 'Online' }

            $Description = '{0} {1}' -f $Adapter.Name, $Adapter.InterfaceDescription

            if     ($Description -match 'Wi-Fi|Wireless|802\.11')                       { $Type = 'Wi-Fi' }
            elseif ($Description -match 'VPN|ZeroTier|TAP')                              { $Type = 'VPN / Virtual' }
            elseif ($Description -match 'Virtual|Hyper-V|VMware|VirtualBox|Loopback')    { $Type = 'Virtual' }
            elseif ($Description -match 'WAN Miniport|RAS Async|Kernel Debug')           { $Type = 'WAN Miniport' }
            elseif ($Description -match 'Ethernet')                                      { $Type = 'Ethernet' }
            else                                                                         { $Type = 'Other' }

            $IPv4 = 'Not Available'; $Subnet = 'Not Available'; $Gateway = 'Not Available'; $Dns = 'Not Available'

            $Cfg = $null
            if ($null -ne $Adapter.ifIndex) {
                $Cfg = $Configs | Where-Object { $_.InterfaceIndex -eq $Adapter.ifIndex } | Select-Object -First 1
            }

            if ($Cfg) {
                $IPv4 = Get-IPv4Address $Cfg.IPAddress

                if ($IPv4 -ne 'Not Available') {
                    $Position = [array]::IndexOf(@($Cfg.IPAddress), $IPv4)
                    if ($Position -ge 0 -and $Position -lt @($Cfg.IPSubnet).Count) { $Subnet = [string]$Cfg.IPSubnet[$Position] }
                }

                if ($Cfg.DefaultIPGateway)    { $Gateway = $Cfg.DefaultIPGateway -join ', ' }
                if ($Cfg.DNSServerSearchOrder) { $Dns = $Cfg.DNSServerSearchOrder -join ', ' }
            }

            if ($Status -eq 'Online' -and $Type -notmatch 'Virtual|WAN') {
                $OnlineCount++
                if ($Gateway -eq 'Not Available') { $OnlineWithoutGateway = $true }
            }

            $L.Add('')
            $L.Add('Adapter Name: ' + $Adapter.Name)
            $L.Add('Description: ' + (Get-SafeValue $Adapter.InterfaceDescription))
            $L.Add('Type: ' + $Type)
            $L.Add('Status: ' + $Status)
            $L.Add('IPv4 Address: ' + $IPv4)
            $L.Add('Subnet Mask: ' + $Subnet)
            $L.Add('Default Gateway: ' + $Gateway)
            $L.Add('DNS Servers: ' + $Dns)
            $L.Add('MAC Address: ' + (Get-SafeValue $Adapter.MacAddress))
            $L.Add('------------------------------------------')
        }
    }
    catch { $L.Add('Network diagnostics error: ' + $_.Exception.Message) }

    if ($OnlineWithoutGateway) {
        $Findings.Add('An online network adapter has no default gateway (limited connectivity).')
    }

    # Findings
    $L.Add('')
    $L.Add('==========================================')
    $L.Add('FINDINGS')
    $L.Add('==========================================')

    if ($Findings.Count -eq 0) {
        $L.Add('[OK] No problems detected.')
    }
    else {
        foreach ($Finding in $Findings) { $L.Add('[!] ' + $Finding) }
    }

    $L.Add('')
    $L.Add('Status: Diagnostics completed successfully.')

    # Dashboard values reuse what was just collected
    $Dash = [pscustomobject]@{
        Computer = $env:COMPUTERNAME
        Windows  = [string]$OS.Caption
        RAM      = ('{0} GB' -f $RamGB)
        Serial   = $Serial
    }

    New-OpResult $true ('Diagnostics completed with {0} finding(s).' -f $Findings.Count) ($L -join "`r`n") $Dash
}

# ---- 5.2 Network ----

function Invoke-WorkerAdapters {
    param($A, $Sink)

    $Adapters = @(Get-NetAdapter -ErrorAction Stop | Sort-Object Name)
    $Configs  = @(Get-CimInstance Win32_NetworkAdapterConfiguration -ErrorAction SilentlyContinue)

    $L = New-Object System.Collections.Generic.List[string]
    $L.Add('NETWORK ADAPTERS')
    $L.Add('=' * 50)
    $L.Add('Scan time: ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    $L.Add('')

    foreach ($Adapter in $Adapters) {

        $Status = [string]$Adapter.Status
        if ($Status -eq 'Up') { $Status = 'Online' }

        $IPv4 = 'Not Available'; $Subnet = 'Not Available'; $Gateway = 'Not Available'; $Dns = 'Not Available'

        $Cfg = $Configs | Where-Object { $_.InterfaceIndex -eq $Adapter.ifIndex } | Select-Object -First 1

        if ($Cfg) {
            $IPv4 = Get-IPv4Address $Cfg.IPAddress

            if ($IPv4 -ne 'Not Available') {
                $Position = [array]::IndexOf(@($Cfg.IPAddress), $IPv4)
                if ($Position -ge 0 -and $Position -lt @($Cfg.IPSubnet).Count) { $Subnet = [string]$Cfg.IPSubnet[$Position] }
            }

            if ($Cfg.DefaultIPGateway)     { $Gateway = $Cfg.DefaultIPGateway -join ', ' }
            if ($Cfg.DNSServerSearchOrder) { $Dns = $Cfg.DNSServerSearchOrder -join ', ' }
        }

        $L.Add('Adapter: ' + $Adapter.Name)
        $L.Add('Description: ' + $Adapter.InterfaceDescription)
        $L.Add('Status: ' + $Status)
        $L.Add('Link speed: ' + $Adapter.LinkSpeed)
        $L.Add('IPv4 address: ' + $IPv4)
        $L.Add('Subnet mask: ' + $Subnet)
        $L.Add('Default gateway: ' + $Gateway)
        $L.Add('DNS servers: ' + $Dns)
        $L.Add('MAC address: ' + $Adapter.MacAddress)
        $L.Add('-' * 50)
    }

    if ($Adapters.Count -eq 0) { $L.Add('No network adapters were returned by Windows.') }

    New-OpResult $true ('Adapter scan completed. Adapters found: {0}.' -f $Adapters.Count) ($L -join "`r`n")
}

function Invoke-WorkerPing {
    param($A, $Sink)

    $Target  = [string]$A.Target
    $Ping    = New-Object System.Net.NetworkInformation.Ping
    $Success = 0

    try {
        for ($i = 1; $i -le 4; $i++) {
            try {
                $Reply = $Ping.Send($Target, 1800)
                if ($Reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) {
                    $Success++
                    Write-Sink $Sink ('Reply from {0}: time={1} ms' -f $Reply.Address, $Reply.RoundtripTime)
                }
                else {
                    Write-Sink $Sink ('Attempt {0}: {1}' -f $i, $Reply.Status)
                }
            }
            catch {
                $Inner = $_.Exception
                while ($Inner.InnerException) { $Inner = $Inner.InnerException }
                Write-Sink $Sink ('Attempt {0}: {1}' -f $i, $Inner.Message)
            }
        }
    }
    finally { $Ping.Dispose() }

    New-OpResult ($Success -gt 0) ('Ping finished: {0}/4 replies from {1}.' -f $Success, $Target)
}

function Invoke-WorkerDnsLookup {
    param($A, $Sink)

    $Target  = [string]$A.Target
    $Records = @(Resolve-DnsName -Name $Target -ErrorAction Stop)
    $Lines   = foreach ($Record in $Records) { Convert-DnsRecordToText $Record }

    New-OpResult $true ('DNS lookup completed. Records returned: {0}.' -f $Records.Count) (@($Lines) -join "`r`n")
}

function Invoke-WorkerFlushDns {
    param($A, $Sink)

    Clear-DnsClientCache -ErrorAction Stop
    New-OpResult $true 'DNS resolver cache flushed.'
}

function Invoke-WorkerSetDns {
    param($A, $Sink)

    $Mode = [string]$A.Mode

    switch ($Mode) {
        'Cloudflare' { $Servers = @('1.1.1.1', '1.0.0.1') }
        'Google'     { $Servers = @('8.8.8.8', '8.8.4.4') }
        'Auto'       { $Servers = @() }
        'Custom' {
            $Servers = @($A.Servers | ForEach-Object { [string]$_ })
            foreach ($Server in $Servers) {
                $Parsed = $null
                if (-not [System.Net.IPAddress]::TryParse($Server, [ref]$Parsed)) { return New-OpResult $false ('Invalid DNS address: ' + $Server) }
            }
            if ($Servers.Count -eq 0) { return New-OpResult $false 'No DNS address was given.' }
        }
        default      { return New-OpResult $false 'Unknown DNS mode.' }
    }

    $Adapters = @(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' })

    if ($Adapters.Count -eq 0) {
        return New-OpResult $false 'No connected physical network adapter was found.'
    }

    $Done = 0
    foreach ($Adapter in $Adapters) {
        try {
            if ($Mode -eq 'Auto') {
                Set-DnsClientServerAddress -InterfaceIndex $Adapter.ifIndex -ResetServerAddresses -ErrorAction Stop
                Write-Sink $Sink ('{0}: DNS set to automatic (DHCP).' -f $Adapter.Name)
            }
            else {
                Set-DnsClientServerAddress -InterfaceIndex $Adapter.ifIndex -ServerAddresses $Servers -ErrorAction Stop
                Write-Sink $Sink ('{0}: DNS set to {1}.' -f $Adapter.Name, ($Servers -join ', '))
            }
            $Done++
        }
        catch {
            Write-Sink $Sink ('{0}: FAILED - {1}' -f $Adapter.Name, $_.Exception.Message)
        }
    }

    Clear-DnsClientCache -ErrorAction SilentlyContinue

    New-OpResult ($Done -gt 0) ('DNS updated on {0} of {1} adapter(s).' -f $Done, $Adapters.Count)
}

function Invoke-WorkerConnectivity {
    param($A, $Sink)

    $Gateway = $null
    $LocalIp = 'Not Available'

    try {
        $Cfg = @(Get-CimInstance Win32_NetworkAdapterConfiguration -Filter 'IPEnabled=True' -ErrorAction Stop |
            Where-Object { $_.DefaultIPGateway }) | Select-Object -First 1

        if ($Cfg) {
            $Gateway = [string]@($Cfg.DefaultIPGateway)[0]
            $LocalIp = Get-IPv4Address $Cfg.IPAddress
        }
    } catch { }

    Write-Sink $Sink ('Step 1/4 - Local network (this PC: {0})' -f $LocalIp)

    if (-not $Gateway) {
        return New-OpResult $false 'No default gateway. The PC is not connected to a network (check cable / Wi-Fi / DHCP).'
    }

    $G = Test-PingHost -Target $Gateway -Count 3
    if ($G.Success) { Write-Sink $Sink ('  [OK]   Gateway {0} replied ({1}/{2}, avg {3} ms).' -f $Gateway, $G.Replies, $G.Sent, $G.AverageMs) }
    else            { Write-Sink $Sink ('  [FAIL] Gateway {0} did not reply (some routers block ping; continuing).' -f $Gateway) }

    Write-Sink $Sink 'Step 2/4 - Internet by IP address'
    $Internet = $false
    foreach ($Ip in '1.1.1.1', '8.8.8.8') {
        $P = Test-PingHost -Target $Ip -Count 2
        if ($P.Success) {
            Write-Sink $Sink ('  [OK]   {0} replied (avg {1} ms).' -f $Ip, $P.AverageMs)
            $Internet = $true
            break
        }
        else { Write-Sink $Sink ('  [FAIL] {0} did not reply.' -f $Ip) }
    }

    Write-Sink $Sink 'Step 3/4 - HTTPS connection (port 443)'
    $Https = $false
    try {
        $Client = New-Object System.Net.Sockets.TcpClient
        $Task   = $Client.ConnectAsync('1.1.1.1', 443)
        if ($Task.Wait(3500) -and $Client.Connected) { $Https = $true }
        $Client.Close()
    } catch { }

    if ($Https) { Write-Sink $Sink '  [OK]   Connected to 1.1.1.1:443.' }
    else        { Write-Sink $Sink '  [FAIL] Could not open a connection to 1.1.1.1:443.' }

    Write-Sink $Sink 'Step 4/4 - DNS resolution'
    $Dns = $false
    try {
        $null = Resolve-DnsName -Name 'www.microsoft.com' -Type A -ErrorAction Stop
        $Dns = $true
        Write-Sink $Sink '  [OK]   www.microsoft.com resolved.'
    }
    catch { Write-Sink $Sink ('  [FAIL] DNS resolution failed: {0}' -f $_.Exception.Message) }

    if ($Internet -and $Dns)  { return New-OpResult $true 'Diagnosis: connectivity is working.' }
    if ($Internet -and -not $Dns) { return New-OpResult $false 'Diagnosis: internet works but DNS does not. Try the DNS presets below or Flush DNS.' }
    if ($G.Success -and -not $Internet) { return New-OpResult $false 'Diagnosis: the local network works but there is no internet. Check the router / ISP.' }

    New-OpResult $false 'Diagnosis: no reliable connection. Check the cable, Wi-Fi, router and IP settings.'
}

function Invoke-WorkerNetCommand {
    param($A, $Sink)

    $Exe       = [string]$A.Exe
    $Arguments = [string]$A.Arguments

    if ($Exe -notin @('ping.exe', 'tracert.exe')) { return New-OpResult $false 'This command is not allowed.' }
    if ($Arguments -notmatch '^[A-Za-z0-9\.\-: ]{1,100}$') { return New-OpResult $false 'Invalid arguments.' }

    $Path = Join-Path $env:SystemRoot ('System32\' + $Exe)
    $R = Invoke-ExternalTool -FilePath $Path -Arguments $Arguments -Sink $Sink -HeartbeatSeconds 5

    New-OpResult ($R.ExitCode -eq 0) ('{0} {1} finished (exit code {2}).' -f $Exe, $Arguments, $R.ExitCode) ([string]$R.Output)
}

# ---- 5.3 Maintenance and Windows repair ----

function Invoke-WorkerCleanTemp {
    param($A, $Sink)

    $Dry   = [bool]$A.DryRun
    $Paths = New-Object System.Collections.Generic.List[string]
    $Paths.Add((Join-Path ([string]$env:windir) 'Temp'))

    $UsersRoot = Join-Path ([string]$env:SystemDrive) 'Users'
    foreach ($User in @(Get-ChildItem -LiteralPath $UsersRoot -Directory -Force -ErrorAction SilentlyContinue)) {
        if (@('Public', 'Default', 'Default User', 'All Users') -contains $User.Name) { continue }
        $Paths.Add((Join-Path $User.FullName 'AppData\Local\Temp'))
    }

    $Bytes = [int64]0; $Deleted = 0; $Failed = 0

    foreach ($Path in $Paths) {
        if (-not (Test-Path -LiteralPath $Path)) { continue }

        Write-Sink $Sink ('Cleaning: ' + $Path)
        $R = Remove-ChildItemsSafe -Path $Path -DryRun:$Dry

        $Bytes   += $R.Bytes
        $Deleted += $R.Deleted
        $Failed  += $R.Failed
    }

    $Verb = 'Freed'
    if ($Dry) { $Verb = 'Would free' }

    New-OpResult $true ('{0} {1} ({2} items, {3} skipped because they are in use).' -f $Verb, (ConvertTo-SizeText $Bytes), $Deleted, $Failed)
}

function Invoke-WorkerRecycleBin {
    param($A, $Sink)

    if ([bool]$A.DryRun) { return New-OpResult $true 'Preview only: the Recycle Bin would be emptied.' }

    try {
        Clear-RecycleBin -Force -ErrorAction Stop
        New-OpResult $true 'Recycle Bin emptied.'
    }
    catch {
        New-OpResult $true ('Nothing to empty, or not possible: ' + $_.Exception.Message)
    }
}

function Invoke-WorkerBrowserCache {
    param($A, $Sink)

    $Dry   = [bool]$A.DryRun
    $Close = [bool]$A.CloseBrowsers

    $Processes = [ordered]@{ Chrome = 'chrome'; Edge = 'msedge'; Firefox = 'firefox' }
    $Skipped   = @{}

    foreach ($Browser in $Processes.Keys) {
        $Running = @(Get-Process -Name $Processes[$Browser] -ErrorAction SilentlyContinue)
        if ($Running.Count -eq 0) { continue }

        if ($Close -and -not $Dry) {
            $Running | Stop-Process -Force -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 1
            Write-Sink $Sink ('{0} was running and has been closed.' -f $Browser)
        }
        elseif (-not $Dry) {
            $Skipped[$Browser] = $true
            Write-Sink $Sink ('{0} is running - skipped.' -f $Browser)
        }
    }

    $CacheNames = 'Cache', 'Code Cache', 'GPUCache'
    $Bytes = [int64]0

    $UsersRoot = Join-Path ([string]$env:SystemDrive) 'Users'
    foreach ($User in @(Get-ChildItem -LiteralPath $UsersRoot -Directory -Force -ErrorAction SilentlyContinue)) {

        if (@('Public', 'Default', 'Default User', 'All Users') -contains $User.Name) { continue }

        $Local = Join-Path $User.FullName 'AppData\Local'

        $Roots = @(
            @{ Name = 'Chrome'; Path = (Join-Path $Local 'Google\Chrome\User Data') },
            @{ Name = 'Edge';   Path = (Join-Path $Local 'Microsoft\Edge\User Data') }
        )

        foreach ($Root in $Roots) {
            if ($Skipped.ContainsKey($Root.Name) -or -not (Test-Path -LiteralPath $Root.Path)) { continue }

            $Profiles = @(Get-ChildItem -LiteralPath $Root.Path -Directory -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -eq 'Default' -or $_.Name -like 'Profile *' })

            foreach ($Profile in $Profiles) {
                foreach ($CacheName in $CacheNames) {
                    $Cache = Join-Path $Profile.FullName $CacheName
                    if (-not (Test-Path -LiteralPath $Cache)) { continue }

                    $R = Remove-ChildItemsSafe -Path $Cache -DryRun:$Dry
                    $Bytes += $R.Bytes
                    Write-Sink $Sink ('{0} | {1} | {2}\{3}: {4}' -f $Root.Name, $User.Name, $Profile.Name, $CacheName, (ConvertTo-SizeText $R.Bytes))
                }
            }
        }

        if (-not $Skipped.ContainsKey('Firefox')) {
            $FfRoot = Join-Path $Local 'Mozilla\Firefox\Profiles'
            if (Test-Path -LiteralPath $FfRoot) {
                foreach ($FfProfile in @(Get-ChildItem -LiteralPath $FfRoot -Directory -ErrorAction SilentlyContinue)) {
                    $Cache = Join-Path $FfProfile.FullName 'cache2'
                    if (-not (Test-Path -LiteralPath $Cache)) { continue }

                    $R = Remove-ChildItemsSafe -Path $Cache -DryRun:$Dry
                    $Bytes += $R.Bytes
                    Write-Sink $Sink ('Firefox | {0} | {1}: {2}' -f $User.Name, $FfProfile.Name, (ConvertTo-SizeText $R.Bytes))
                }
            }
        }
    }

    $Verb = 'Cleared'
    if ($Dry) { $Verb = 'Would clear' }

    New-OpResult $true ('{0} about {1} of browser cache.' -f $Verb, (ConvertTo-SizeText $Bytes))
}

function Invoke-WorkerWUCache {
    param($A, $Sink)

    $Dry  = [bool]$A.DryRun
    $Path = Join-Path ([string]$env:windir) 'SoftwareDistribution\Download'

    if ($Dry) {
        return New-OpResult $true ('Preview only: about {0} would be cleared.' -f (ConvertTo-SizeText (Get-FolderSizeBytes $Path)))
    }

    $Before  = Get-FolderSizeBytes $Path
    $Names   = 'wuauserv', 'bits'
    $WasRunning = @{}

    foreach ($Name in $Names) {
        $Svc = Get-Service -Name $Name -ErrorAction SilentlyContinue
        $WasRunning[$Name] = ($Svc -and $Svc.Status -eq 'Running')
    }

    try {
        Write-Sink $Sink 'Stopping Windows Update services...'
        Stop-Service -Name $Names -Force -ErrorAction SilentlyContinue
        $null = Remove-ChildItemsSafe -Path $Path
    }
    finally {
        foreach ($Name in $Names) {
            if ($WasRunning[$Name]) { Start-Service -Name $Name -ErrorAction SilentlyContinue }
        }
    }

    $Freed = $Before - (Get-FolderSizeBytes $Path)
    if ($Freed -lt 0) { $Freed = 0 }

    New-OpResult $true ('Windows Update download cache cleared. Freed {0}.' -f (ConvertTo-SizeText $Freed))
}

function Invoke-WorkerSfc {
    param($A, $Sink)

    Write-Sink $Sink 'Running sfc /scannow (this can take 10-20 minutes)...'

    $Tool = Join-Path ([string]$env:SystemRoot) 'System32\sfc.exe'
    $R    = Invoke-ExternalTool -FilePath $Tool -Arguments '/scannow' -Sink $Sink -Unicode

    $Summary = ('SFC finished with exit code {0}.' -f $R.ExitCode)
    $Ok      = ($R.ExitCode -eq 0)

    if     ($R.Output -match 'did not find any integrity violations')         { $Summary = 'SFC: no integrity violations found.'; $Ok = $true }
    elseif ($R.Output -match 'found corrupt files and successfully repaired') { $Summary = 'SFC: corrupt files were found and repaired. Restart the PC.'; $Ok = $true }
    elseif ($R.Output -match 'found corrupt files but was unable to fix')     { $Summary = 'SFC: corrupt files found but not repaired. Run DISM, then SFC again.'; $Ok = $false }
    elseif ($R.Output -match 'could not perform the requested operation')     { $Summary = 'SFC could not run (restart pending or not elevated).'; $Ok = $false }

    New-OpResult $Ok $Summary $R.Output
}

function Invoke-WorkerDism {
    param($A, $Sink)

    Write-Sink $Sink 'Running DISM /RestoreHealth (needs internet / Windows Update, can take a long time)...'

    $Tool = Join-Path ([string]$env:SystemRoot) 'System32\Dism.exe'
    $R    = Invoke-ExternalTool -FilePath $Tool -Arguments '/Online /Cleanup-Image /RestoreHealth' -Sink $Sink

    $Ok      = ($R.ExitCode -eq 0)
    $Summary = 'DISM completed successfully.'
    if (-not $Ok) { $Summary = ('DISM finished with exit code {0}.' -f $R.ExitCode) }

    New-OpResult $Ok $Summary $R.Output
}

function Invoke-WorkerNetReset {
    param($A, $Sink)

    $Kind = [string]$A.Kind

    switch ($Kind) {
        'winsock' { $NetshArgs = 'winsock reset' }
        'tcp'     { $NetshArgs = 'int ip reset' }
        default   { return New-OpResult $false 'Unknown reset type.' }
    }

    if ([bool]$A.RestorePoint) {
        Write-Sink $Sink (New-RestorePointSafe ($Kind + ' reset'))
    }

    $Tool = Join-Path ([string]$env:SystemRoot) 'System32\netsh.exe'
    $R    = Invoke-ExternalTool -FilePath $Tool -Arguments $NetshArgs -Sink $Sink

    $Ok = ($R.ExitCode -eq 0)
    New-OpResult $Ok ('netsh finished with exit code {0}. A restart is required to finish.' -f $R.ExitCode) $R.Output @{ RestartNeeded = $Ok }
}

function Invoke-WorkerResetWU {
    param($A, $Sink)

    if ([bool]$A.RestorePoint) {
        Write-Sink $Sink (New-RestorePointSafe 'Windows Update reset')
    }

    $Stamp    = Get-Date -Format 'yyyyMMdd_HHmmss'
    $Services = 'wuauserv', 'cryptSvc', 'bits', 'msiserver'
    $Renamed  = 0

    try {
        Write-Sink $Sink 'Stopping services...'
        Stop-Service -Name $Services -Force -ErrorAction SilentlyContinue

        foreach ($Folder in @((Join-Path ([string]$env:windir) 'SoftwareDistribution'), (Join-Path ([string]$env:windir) 'System32\catroot2'))) {
            if (-not (Test-Path -LiteralPath $Folder)) { continue }

            $NewName = '{0}.bak_{1}' -f (Split-Path $Folder -Leaf), $Stamp
            try {
                Rename-Item -LiteralPath $Folder -NewName $NewName -ErrorAction Stop
                $Renamed++
                Write-Sink $Sink ('Renamed {0} -> {1}' -f $Folder, $NewName)
            }
            catch {
                Write-Sink $Sink ('Could not rename {0}: {1}' -f $Folder, $_.Exception.Message)
            }
        }
    }
    finally {
        Start-Service -Name 'cryptSvc', 'bits', 'wuauserv' -ErrorAction SilentlyContinue
    }

    New-OpResult ($Renamed -gt 0) ('Windows Update components reset ({0} folder(s) renamed). Old folders kept as .bak_{1}.' -f $Renamed, $Stamp)
}

function Invoke-WorkerRestorePoint {
    param($A, $Sink)

    $Message = New-RestorePointSafe 'Manual'
    New-OpResult ($Message -like 'Restore point created*') $Message
}

function Invoke-WorkerDiskReport {
    param($A, $Sink)

    $L = New-Object System.Collections.Generic.List[string]

    foreach ($Disk in @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction Stop)) {

        if (-not $Disk.Size) { continue }

        $Used = $Disk.Size - $Disk.FreeSpace
        $Pct  = [int][math]::Round(($Used / $Disk.Size) * 100)
        $Fill = [int][math]::Round($Pct / 5)
        $Bar  = ('#' * $Fill) + ('-' * (20 - $Fill))

        $L.Add(('[{0}] [{1}] {2}%  Used {3} | Free {4} | Total {5}' -f $Disk.DeviceID, $Bar, $Pct,
            (ConvertTo-SizeText $Used), (ConvertTo-SizeText $Disk.FreeSpace), (ConvertTo-SizeText $Disk.Size)))
    }

    New-OpResult $true 'Disk space report.' ($L -join "`r`n")
}

function Invoke-WorkerStartupApps {
    param($A, $Sink)

    $Items = @(Get-CimInstance Win32_StartupCommand -ErrorAction Stop)
    $Text  = ($Items | Select-Object Name, Command, Location, User | Format-Table -AutoSize -Wrap | Out-String -Width 200).TrimEnd()

    New-OpResult $true ('{0} startup entries.' -f $Items.Count) $Text
}

function Invoke-WorkerWmiCheck {
    param($A, $Sink)

    $Tool = Join-Path $env:SystemRoot 'System32\wbem\winmgmt.exe'

    Write-Sink $Sink 'Verifying the WMI repository...'
    $R = Invoke-ExternalTool -FilePath $Tool -Arguments '/verifyrepository' -Sink $Sink
    $Out = ([string]$R.Output).Trim()
    Write-Sink $Sink $Out

    if ($Out -match 'is consistent' -and $Out -notmatch 'inconsistent') {
        return New-OpResult $true 'WMI repository is healthy. Nothing to repair.' $Out
    }

    Write-Sink $Sink 'The repository is inconsistent. Trying a safe salvage...'
    Stop-Service -Name Winmgmt -Force -ErrorAction SilentlyContinue
    $R2 = Invoke-ExternalTool -FilePath $Tool -Arguments '/salvagerepository' -Sink $Sink
    Write-Sink $Sink ([string]$R2.Output).Trim()

    $R3 = Invoke-ExternalTool -FilePath $Tool -Arguments '/verifyrepository' -Sink $Sink
    $Out3 = ([string]$R3.Output).Trim()

    if ($Out3 -match 'is consistent' -and $Out3 -notmatch 'inconsistent') {
        return New-OpResult $true 'WMI repository was repaired.' $Out3
    }

    New-OpResult $false 'The salvage did not fix WMI. A full rebuild or an in-place repair of Windows may be needed.' $Out3
}

function Invoke-WorkerNtpFix {
    param($A, $Sink)

    Start-Service -Name w32time -ErrorAction SilentlyContinue
    $R1 = Invoke-ExternalTool -FilePath (Join-Path $env:SystemRoot 'System32\w32tm.exe') -Arguments '/config /update /manualpeerlist:"pool.ntp.org,0x8" /syncfromflags:MANUAL' -Sink $Sink
    Restart-Service -Name w32time -ErrorAction SilentlyContinue
    $R2 = Invoke-ExternalTool -FilePath (Join-Path $env:SystemRoot 'System32\w32tm.exe') -Arguments '/resync' -Sink $Sink

    New-OpResult ($R1.ExitCode -eq 0) 'Time server set to pool.ntp.org and a resync was requested.' (([string]$R1.Output + "`n" + [string]$R2.Output).Trim())
}

function Invoke-WorkerPowerPlan {
    param($A, $Sink)

    $Tool = Join-Path $env:SystemRoot 'System32\powercfg.exe'

    if ([string]$A.Mode -eq 'off') {
        $R = Invoke-ExternalTool -FilePath $Tool -Arguments '/restoredefaultschemes'
        return New-OpResult ($R.ExitCode -eq 0) 'Power plans were reset to the Windows defaults.' ([string]$R.Output)
    }

    $R = Invoke-ExternalTool -FilePath $Tool -Arguments '/duplicatescheme e9a42b02-d5df-448d-aa00-03f14749eb61'
    if ($R.ExitCode -ne 0) { return New-OpResult $false ('This PC does not allow the Ultimate Performance plan: ' + $R.Output) }

    $Found = [regex]::Match([string]$R.Output, '[A-Fa-f0-9]{8}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{4}-[A-Fa-f0-9]{12}')
    if (-not $Found.Success) { return New-OpResult $false 'powercfg did not return a plan id.' }

    $Guid = $Found.Value
    $R2 = Invoke-ExternalTool -FilePath $Tool -Arguments ('/setactive {0}' -f $Guid)

    New-OpResult ($R2.ExitCode -eq 0) 'Ultimate Performance power plan added and activated.' ([string]$R.Output)
}

# ---- 5.4 Security and firewall ----

function Invoke-WorkerSecurityCheck {
    param($A, $Sink)

    $L    = New-Object System.Collections.Generic.List[string]
    $Warn = 0

    $L.Add('SECURITY CHECK')
    $L.Add('=' * 50)
    $L.Add('Date: ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    $L.Add('')

    # Firewall
    $L.Add('FIREWALL PROFILES')
    try {
        foreach ($P in @(Get-NetFirewallProfile -ErrorAction Stop)) {
            if ([string]$P.Enabled -eq 'True') {
                $L.Add(('  [OK]   {0}: enabled (default inbound: {1})' -f $P.Name, $P.DefaultInboundAction))
            }
            else {
                $L.Add(('  [WARN] {0}: DISABLED' -f $P.Name))
                $Warn++
            }
        }
    }
    catch { $L.Add('  [N/A]  Firewall status unavailable: ' + $_.Exception.Message) }

    # Antivirus
    $L.Add('')
    $L.Add('ANTIVIRUS')
    try {
        $Products = @(Get-CimInstance -Namespace 'root/SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction Stop)
        foreach ($Product in $Products) { $L.Add('  Registered product: ' + $Product.displayName) }
        if ($Products.Count -eq 0) { $L.Add('  [WARN] No antivirus product is registered.'); $Warn++ }
    }
    catch { $L.Add('  (Security Center product list is not available on this edition)') }

    try {
        $Mp = Get-MpComputerStatus -ErrorAction Stop

        if ($Mp.RealTimeProtectionEnabled) { $L.Add('  [OK]   Defender real-time protection is on.') }
        else { $L.Add('  [WARN] Defender real-time protection is OFF.'); $Warn++ }

        $L.Add('  Signatures last updated: ' + $Mp.AntivirusSignatureLastUpdated)

        if ($null -ne $Mp.AntivirusSignatureAge -and [int]$Mp.AntivirusSignatureAge -gt 7) {
            $L.Add(('  [WARN] Defender signatures are {0} days old.' -f $Mp.AntivirusSignatureAge))
            $Warn++
        }

        if ($null -ne $Mp.QuickScanAge -and [int]$Mp.QuickScanAge -gt 30) {
            $L.Add(('  [WARN] The last Defender quick scan was {0} days ago.' -f $Mp.QuickScanAge))
            $Warn++
        }
    }
    catch { $L.Add('  Defender status unavailable (another antivirus is active, or Defender is disabled).') }

    # BitLocker
    $L.Add('')
    $L.Add('DISK ENCRYPTION (BitLocker)')
    try {
        foreach ($V in @(Get-BitLockerVolume -ErrorAction Stop)) {
            $L.Add(('  {0}  protection: {1} | status: {2}' -f $V.MountPoint, $V.ProtectionStatus, $V.VolumeStatus))
        }
    }
    catch { $L.Add('  Not available (needs Administrator, or not supported on this edition).') }

    # Network exposure
    $L.Add('')
    $L.Add('NETWORK EXPOSURE')

    try {
        $Smb = Get-SmbServerConfiguration -ErrorAction Stop
        if ($Smb.EnableSMB1Protocol) { $L.Add('  [WARN] SMBv1 is enabled (obsolete and insecure).'); $Warn++ }
        else { $L.Add('  [OK]   SMBv1 is disabled.') }
    }
    catch { $L.Add('  [N/A]  SMBv1 state unavailable (needs Administrator).') }

    try {
        $Deny = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -ErrorAction Stop).fDenyTSConnections
        if ([int]$Deny -eq 0) { $L.Add('  [WARN] Remote Desktop (RDP) is enabled. Disable it if it is not needed.'); $Warn++ }
        else { $L.Add('  [OK]   Remote Desktop is disabled.') }
    }
    catch { $L.Add('  [N/A]  RDP state unavailable.') }

    try {
        $Guest = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Services\LanmanWorkstation\Parameters' -Name AllowInsecureGuestAuth -ErrorAction Stop).AllowInsecureGuestAuth
        if ([int]$Guest -eq 1) { $L.Add('  [WARN] Insecure SMB guest logons are allowed.'); $Warn++ }
        else { $L.Add('  [OK]   Insecure SMB guest logons are not allowed.') }
    }
    catch { $L.Add('  [OK]   Insecure SMB guest logons: not configured (secure default).') }

    # Accounts
    $L.Add('')
    $L.Add('ACCOUNTS & POLICY')

    try {
        $Lua = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -Name EnableLUA -ErrorAction Stop).EnableLUA
        if ([int]$Lua -eq 1) { $L.Add('  [OK]   User Account Control (UAC) is on.') }
        else { $L.Add('  [WARN] User Account Control (UAC) is OFF.'); $Warn++ }
    }
    catch { $L.Add('  [N/A]  UAC state unavailable.') }

    try {
        $GuestUser = Get-LocalUser -ErrorAction Stop | Where-Object { $_.SID.Value -like '*-501' } | Select-Object -First 1
        if ($GuestUser -and $GuestUser.Enabled) { $L.Add('  [WARN] The built-in Guest account is enabled.'); $Warn++ }
        else { $L.Add('  [OK]   The built-in Guest account is disabled.') }
    }
    catch { $L.Add('  [N/A]  Guest account state unavailable.') }

    try {
        $Admins = @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop)
        $L.Add(('  Local administrators ({0}): {1}' -f $Admins.Count, (($Admins | ForEach-Object { $_.Name }) -join ', ')))
        if ($Admins.Count -gt 3) { $L.Add('  [WARN] More than 3 administrator accounts. Review them.'); $Warn++ }
    }
    catch { $L.Add('  [N/A]  Administrator list unavailable.') }

    # Updates
    $L.Add('')
    $L.Add('WINDOWS UPDATE')

    try {
        $Wu = Get-Service -Name wuauserv -ErrorAction Stop
        if ([string]$Wu.StartType -eq 'Disabled') { $L.Add('  [WARN] The Windows Update service is DISABLED.'); $Warn++ }
        else { $L.Add('  [OK]   Windows Update service start type: ' + $Wu.StartType) }
    }
    catch { $L.Add('  [N/A]  Windows Update service state unavailable.') }

    try {
        Write-Sink $Sink 'Reading installed updates...'
        $Latest = Get-HotFix -ErrorAction Stop | Where-Object { $_.InstalledOn } | Sort-Object InstalledOn -Descending | Select-Object -First 1
        if ($Latest) {
            $Age = [int]((Get-Date) - $Latest.InstalledOn).TotalDays
            $L.Add(('  Last installed update: {0} on {1} ({2} days ago)' -f $Latest.HotFixID, $Latest.InstalledOn.ToString('yyyy-MM-dd'), $Age))
            if ($Age -gt 60) { $L.Add('  [WARN] No update installed for more than 60 days.'); $Warn++ }
        }
        else { $L.Add('  No update history available.') }
    }
    catch { $L.Add('  [N/A]  Update history unavailable.') }

    $L.Add('')
    $L.Add('=' * 50)
    $L.Add(('Result: {0} warning(s).' -f $Warn))

    New-OpResult ($Warn -eq 0) ('Security check completed: {0} warning(s).' -f $Warn) ($L -join "`r`n")
}

function Invoke-WorkerFwStatus {
    param($A, $Sink)

    $Path = [string]$A.Path

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return New-OpResult $false 'Folder not found.' }

    $Files = @(Get-BlockExeFiles $Path)
    $Map   = Get-FirewallBlockMap
    $Blocked = 0
    $L = New-Object System.Collections.Generic.List[string]

    foreach ($File in $Files) {
        $Key = $File.FullName.ToLowerInvariant()
        if ($Map.ContainsKey($Key)) {
            $Blocked++
            if ($L.Count -lt 60) { $L.Add('[BLOCKED] ' + $File.FullName) }
        }
        elseif ($L.Count -lt 60) { $L.Add('[OPEN]    ' + $File.FullName) }
    }

    if ($Files.Count -gt 60) { $L.Add(('... and {0} more.' -f ($Files.Count - 60))) }

    New-OpResult $true ('{0} .exe file(s) found, {1} blocked.' -f $Files.Count, $Blocked) ($L -join "`r`n") @{ ExeCount = $Files.Count; Blocked = $Blocked }
}

function Invoke-WorkerFwBlock {
    param($A, $Sink)

    $Path = [string]$A.Path

    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return New-OpResult $false 'Folder not found.' }
    if (Test-ProtectedPath $Path) { return New-OpResult $false 'Protected system folder - refused.' }

    $Files = @(Get-BlockExeFiles $Path)

    if ($Files.Count -eq 0)    { return New-OpResult $false 'No .exe files found in that folder.' }
    if ($Files.Count -gt 1000) { return New-OpResult $false ('Refused: {0} executables is too many. Choose a more specific folder.' -f $Files.Count) }

    Write-Sink $Sink ('Reading existing firewall rules...')
    $Map = Get-FirewallBlockMap

    $Blocked = 0; $Skipped = 0; $Failed = 0

    foreach ($File in $Files) {

        $Existing = @()
        $Key = $File.FullName.ToLowerInvariant()
        if ($Map.ContainsKey($Key)) { $Existing = @($Map[$Key]) }

        $Added = $false

        foreach ($Direction in 'Outbound', 'Inbound') {

            if (@($Existing | Where-Object { $_.Direction -eq $Direction }).Count -gt 0) { continue }

            $Tag = 'IN'
            if ($Direction -eq 'Outbound') { $Tag = 'OUT' }

            try {
                New-NetFirewallRule -DisplayName ('HD-BLOCK-{0}-{1}' -f $Tag, $File.Name) -Group 'ITHelpDesk' `
                    -Direction $Direction -Action Block -Program $File.FullName -Profile Any -Enabled True -ErrorAction Stop | Out-Null
                $Added = $true
            }
            catch {
                $Failed++
                Write-Sink $Sink ('[!] Failed: {0} ({1}) - {2}' -f $File.Name, $Direction, $_.Exception.Message)
            }
        }

        if ($Added) { $Blocked++; Write-Sink $Sink ('[+] Blocked: ' + $File.FullName) }
        else        { $Skipped++ }
    }

    New-OpResult ($Failed -eq 0) ('Blocked {0}, already blocked {1}, failed {2}.' -f $Blocked, $Skipped, $Failed)
}

function Invoke-WorkerFwUnblock {
    param($A, $Sink)

    $Path = [string]$A.Path

    if ([string]::IsNullOrWhiteSpace($Path)) { return New-OpResult $false 'No folder selected.' }

    $Prefix  = $Path.TrimEnd('\').ToLowerInvariant() + '\'
    $Map     = Get-FirewallBlockMap
    $Removed = 0; $Failed = 0

    foreach ($Key in @($Map.Keys)) {

        if (-not $Key.StartsWith($Prefix)) { continue }

        foreach ($Rule in @($Map[$Key])) {
            try {
                Remove-NetFirewallRule -Name $Rule.Name -ErrorAction Stop
                $Removed++
            }
            catch {
                $Failed++
                Write-Sink $Sink ('[!] Failed to remove {0}: {1}' -f $Rule.DisplayName, $_.Exception.Message)
            }
        }

        Write-Sink $Sink ('[-] Unblocked: ' + $Key)
    }

    New-OpResult ($Failed -eq 0) ('Removed {0} rule(s); failed {1}.' -f $Removed, $Failed)
}

function Invoke-WorkerFwRules {
    param($A, $Sink)

    $Map = Get-FirewallBlockMap

    if ($Map.Count -eq 0) { return New-OpResult $true 'No IT Help Desk block rules exist.' }

    $L = New-Object System.Collections.Generic.List[string]

    foreach ($Key in ($Map.Keys | Sort-Object)) {
        $Directions = (@($Map[$Key]) | ForEach-Object { $_.Direction } | Sort-Object -Unique) -join ' + '
        $Exists = 'exists '
        if (-not (Test-Path -LiteralPath $Key)) { $Exists = 'MISSING' }
        $L.Add(('[{0}] {1}  ({2})' -f $Exists, $Key, $Directions))
    }

    New-OpResult $true ('{0} blocked program(s).' -f $Map.Count) ($L -join "`r`n")
}

function Invoke-WorkerFwEnableAll {
    param($A, $Sink)

    Set-NetFirewallProfile -Profile Domain, Private, Public -Enabled True -ErrorAction Stop
    New-OpResult $true 'Windows Firewall is enabled on the Domain, Private and Public profiles.'
}

function Invoke-WorkerDefenderUpdate {
    param($A, $Sink)

    try {
        Update-MpSignature -ErrorAction Stop
        New-OpResult $true 'Defender signatures updated.'
    }
    catch { New-OpResult $false ('Could not update signatures: ' + $_.Exception.Message) }
}

function Invoke-WorkerDefenderScan {
    param($A, $Sink)

    Write-Sink $Sink 'Quick scan started - this can take several minutes...'

    try {
        Start-MpScan -ScanType QuickScan -ErrorAction Stop
        $Threats = @(Get-MpThreatDetection -ErrorAction SilentlyContinue | Where-Object { $_.InitialDetectionTime -gt (Get-Date).AddHours(-1) })
        New-OpResult $true ('Quick scan finished. Threat detections in the last hour: {0}.' -f $Threats.Count)
    }
    catch { New-OpResult $false ('Quick scan failed: ' + $_.Exception.Message) }
}

function Invoke-WorkerHostsCheck {
    param($A, $Sink)

    $HostsPath = Join-Path ([string]$env:windir) 'System32\drivers\etc\hosts'
    $Pattern   = 'microsoft|windowsupdate|windows\.com|defender|google|telemetry|live\.com|office|avast|kaspersky|eset|symantec|mcafee|malwarebytes'

    if (-not (Test-Path -LiteralPath $HostsPath)) { return New-OpResult $false 'Hosts file not found.' }

    $L = New-Object System.Collections.Generic.List[string]
    $Suspicious = 0; $Entries = 0

    foreach ($Line in @(Get-Content -LiteralPath $HostsPath -ErrorAction SilentlyContinue)) {

        $Clean = ($Line -split '#')[0].Trim()

        if (-not $Clean) { $L.Add('  ' + $Line); continue }

        $Entries++
        $Parts = @($Clean -split '\s+')

        if ($Parts.Count -lt 2) { $L.Add('[MALFORMED] ' + $Line); continue }

        $Names = $Parts[1..($Parts.Count - 1)]

        if (@($Names | Where-Object { $_ -match $Pattern }).Count -gt 0) { $Suspicious++; $L.Add('[SUSPICIOUS] ' + $Line) }
        else { $L.Add('[ENTRY] ' + $Line) }
    }

    $Summary = ('{0} active entries, {1} suspicious.' -f $Entries, $Suspicious)
    New-OpResult ($Suspicious -eq 0) $Summary ($L -join "`r`n")
}

function Invoke-WorkerActivationStatus {
    param($A, $Sink)

    $Names = @{ 0 = 'Unlicensed'; 1 = 'Licensed (activated)'; 2 = 'Initial grace period'; 3 = 'Additional grace period'; 4 = 'Non-genuine grace period'; 5 = 'Notification'; 6 = 'Extended grace period' }
    $Text = New-Object System.Text.StringBuilder

    [void]$Text.AppendLine('=== Windows license ===')

    $Products = @(Get-CimInstance -ClassName SoftwareLicensingProduct -Filter "ApplicationID='55c92734-d682-4d71-983e-d6ec3f16059f' AND PartialProductKey IS NOT NULL" -ErrorAction SilentlyContinue)

    if ($Products.Count -eq 0) { [void]$Text.AppendLine('No installed Windows product key was found.') }

    foreach ($P in $Products) {
        [void]$Text.AppendLine(('Edition      : {0}' -f $P.Name))
        [void]$Text.AppendLine(('Description  : {0}' -f $P.Description))
        [void]$Text.AppendLine(('Status       : {0}' -f $Names[[int]$P.LicenseStatus]))
        [void]$Text.AppendLine(('Partial key  : {0}' -f $P.PartialProductKey))
        if ($P.GracePeriodRemaining -gt 0) { [void]$Text.AppendLine(('Grace left   : {0} minute(s)' -f $P.GracePeriodRemaining)) }
    }

    $Slmgr = Join-Path $env:SystemRoot 'System32\slmgr.vbs'
    $Cscript = Join-Path $env:SystemRoot 'System32\cscript.exe'
    $R = Invoke-ExternalTool -FilePath $Cscript -Arguments ('//nologo "{0}" /xpr' -f $Slmgr)
    [void]$Text.AppendLine('')
    [void]$Text.AppendLine(([string]$R.Output).Trim())

    [void]$Text.AppendLine('')
    [void]$Text.AppendLine('=== Microsoft Office license ===')

    $Ospp = $null
    foreach ($Dir in @('Office16', 'Office15', 'Office14')) {
        foreach ($Root in @($env:ProgramFiles, ${env:ProgramFiles(x86)})) {
            if (-not $Root) { continue }
            $Candidate = Join-Path (Join-Path (Join-Path $Root 'Microsoft Office') $Dir) 'OSPP.VBS'
            if (-not $Ospp -and (Test-Path -LiteralPath $Candidate)) { $Ospp = $Candidate }
        }
    }

    if ($Ospp) {
        $R = Invoke-ExternalTool -FilePath $Cscript -Arguments ('//nologo "{0}" /dstatus' -f $Ospp) -Sink $Sink
        [void]$Text.AppendLine(([string]$R.Output).Trim())
    }
    else { [void]$Text.AppendLine('Office license tool (OSPP.VBS) was not found. Office may not be installed, or it is a Store version.') }

    New-OpResult $true 'Activation status collected (read only).' $Text.ToString()
}

# ---- 5.5 Printers ----

function Invoke-WorkerPrinters {
    param($A, $Sink)

    $Printers = @(Get-CimInstance Win32_Printer -ErrorAction Stop)
    $Jobs     = @{}

    try {
        foreach ($Job in @(Get-CimInstance Win32_PrintJob -ErrorAction Stop)) {
            $PrinterName = ([string]$Job.Name) -replace ',\s*\d+$', ''
            if ($Jobs.ContainsKey($PrinterName)) { $Jobs[$PrinterName]++ } else { $Jobs[$PrinterName] = 1 }
        }
    } catch { }

    $StatusNames = @{ 1 = 'Other'; 2 = 'Unknown'; 3 = 'Idle'; 4 = 'Printing'; 5 = 'Warming up'; 6 = 'Stopped printing'; 7 = 'Offline' }

    $Rows = @(foreach ($P in $Printers) {

        $Status = 'Unknown'
        if ($P.PrinterStatus -and $StatusNames.ContainsKey([int]$P.PrinterStatus)) { $Status = $StatusNames[[int]$P.PrinterStatus] }
        if ($P.WorkOffline) { $Status = 'Offline (work offline)' }

        $IsDefault = 'No'
        if ($P.Default) { $IsDefault = 'Yes' }

        $JobCount = 0
        if ($Jobs.ContainsKey([string]$P.Name)) { $JobCount = $Jobs[[string]$P.Name] }

        [pscustomobject]@{
            Name      = [string]$P.Name
            Driver    = [string]$P.DriverName
            Port      = [string]$P.PortName
            IsDefault = $IsDefault
            Status    = $Status
            Jobs      = [string]$JobCount
        }
    })

    New-OpResult $true ('{0} printer(s) found.' -f $Rows.Count) '' $Rows
}

function Invoke-WorkerSpooler {
    param($A, $Sink)

    Restart-Service -Name Spooler -Force -ErrorAction Stop
    New-OpResult $true 'Print Spooler service restarted.'
}

function Invoke-WorkerClearQueue {
    param($A, $Sink)

    $Folder  = Join-Path ([string]$env:SystemRoot) 'System32\spool\PRINTERS'
    $Removed = 0

    try {
        Write-Sink $Sink 'Stopping Print Spooler...'
        Stop-Service -Name Spooler -Force -ErrorAction Stop

        foreach ($File in @(Get-ChildItem -LiteralPath $Folder -File -Force -ErrorAction SilentlyContinue)) {
            try { Remove-Item -LiteralPath $File.FullName -Force -ErrorAction Stop; $Removed++ } catch { }
        }
    }
    finally {
        Start-Service -Name Spooler -ErrorAction SilentlyContinue
    }

    New-OpResult $true ('Print queue cleared ({0} spool file(s) removed). Spooler restarted.' -f $Removed)
}

function Invoke-WorkerTestPage {
    param($A, $Sink)

    $Name = [string]$A.Name

    if ([string]::IsNullOrWhiteSpace($Name) -or $Name.Contains('"')) { return New-OpResult $false 'Invalid printer name.' }

    $Tool = Join-Path ([string]$env:SystemRoot) 'System32\rundll32.exe'
    Start-Process -FilePath $Tool -ArgumentList ('printui.dll,PrintUIEntry /k /n "{0}"' -f $Name) -ErrorAction Stop

    New-OpResult $true ('Test page sent to "{0}".' -f $Name)
}

function Invoke-WorkerSetDefaultPrinter {
    param($A, $Sink)

    $Name    = [string]$A.Name
    $Printer = Get-CimInstance Win32_Printer -ErrorAction Stop | Where-Object { $_.Name -eq $Name } | Select-Object -First 1

    if (-not $Printer) { return New-OpResult $false 'Printer not found.' }

    $R = Invoke-CimMethod -InputObject $Printer -MethodName SetDefaultPrinter -ErrorAction Stop

    if ($R.ReturnValue -eq 0) { return New-OpResult $true ('"{0}" is now the default printer.' -f $Name) }

    New-OpResult $false ('Windows returned error code {0}.' -f $R.ReturnValue)
}

function Invoke-WorkerFix11b {
    param($A, $Sink)

    if ([bool]$A.RestorePoint) {
        Write-Sink $Sink (New-RestorePointSafe 'Printer RPC fix')
    }

    $Key = 'HKLM:\SYSTEM\CurrentControlSet\Control\Print'

    if (-not (Test-Path -LiteralPath $Key)) { New-Item -Path $Key -Force | Out-Null }

    Set-ItemProperty -Path $Key -Name 'RpcAuthnLevelPrivacyEnabled' -Value 0 -Type DWord -ErrorAction Stop
    Restart-Service -Name Spooler -Force -ErrorAction SilentlyContinue

    New-OpResult $true 'RpcAuthnLevelPrivacyEnabled = 0 was set and the spooler was restarted. Try printing again.'
}

function Invoke-WorkerPrinterDrivers {
    param($A, $Sink)

    $Names = @(Get-PrinterDriver -ErrorAction Stop | ForEach-Object { [string]$_.Name } | Sort-Object -Unique)

    New-OpResult $true ('{0} installed driver(s) found.' -f $Names.Count) '' $Names
}

function Invoke-WorkerInstallDriverInf {
    param($A, $Sink)

    $Inf = [string]$A.Inf

    if (-not (Test-Path -LiteralPath $Inf -PathType Leaf) -or [IO.Path]::GetExtension($Inf) -ne '.inf') {
        return New-OpResult $false 'Choose a valid .inf driver file.'
    }

    Write-Sink $Sink 'Adding the driver package to Windows...'
    $R = Invoke-ExternalTool -FilePath (Join-Path $env:SystemRoot 'System32\pnputil.exe') -Arguments ('/add-driver "{0}" /install' -f $Inf) -Sink $Sink

    # Read the printer model names listed in the .inf so the user can pick one.
    $Sections = @{}
    $Current  = ''

    foreach ($Line in @(Get-Content -LiteralPath $Inf -ErrorAction Stop)) {
        $Clean = ([string]$Line -replace ';.*$', '').Trim()
        if ($Clean -eq '') { continue }

        if ($Clean -match '^\[(.+)\]$') {
            $Current = $Matches[1].Trim().ToLowerInvariant()
            if (-not $Sections.ContainsKey($Current)) { $Sections[$Current] = New-Object System.Collections.Generic.List[string] }
            continue
        }

        if ($Current -ne '') { $Sections[$Current].Add($Clean) }
    }

    $Strings = @{}
    foreach ($Key in @($Sections.Keys | Where-Object { $_ -like 'strings*' })) {
        foreach ($Line in $Sections[$Key]) {
            if ($Line -match '^([^=]+)=\s*"?(.*?)"?\s*$') { $Strings[$Matches[1].Trim().ToLowerInvariant()] = $Matches[2] }
        }
    }

    $Models = New-Object System.Collections.Generic.List[string]

    if ($Sections.ContainsKey('manufacturer')) {
        foreach ($Line in $Sections['manufacturer']) {
            $Parts = @(($Line -split '=', 2)[1] -split ',' | ForEach-Object { $_.Trim() })
            if ($Parts.Count -eq 0 -or $Parts[0] -eq '') { continue }

            $Base = $Parts[0].ToLowerInvariant()
            $Candidates = @($Base)
            for ($i = 1; $i -lt $Parts.Count; $i++) { $Candidates += ($Base + '.' + $Parts[$i].ToLowerInvariant()) }

            foreach ($Section in $Candidates) {
                if (-not $Sections.ContainsKey($Section)) { continue }

                foreach ($Model in $Sections[$Section]) {
                    if ($Model -notmatch '^(.+?)\s*=') { continue }

                    $Name = $Matches[1].Trim().Trim('"')
                    if ($Name -match '^%(.+)%$') {
                        $Ref = $Matches[1].ToLowerInvariant()
                        if ($Strings.ContainsKey($Ref)) { $Name = $Strings[$Ref] } else { continue }
                    }

                    if ($Name -ne '' -and -not $Models.Contains($Name)) { $Models.Add($Name) }
                }
            }
        }
    }

    $Message = 'Driver package added. {0} printer model(s) found in the .inf.' -f $Models.Count
    if ($R.ExitCode -ne 0 -and $Models.Count -eq 0) { return New-OpResult $false ('pnputil failed: ' + $R.Output) }

    New-OpResult $true $Message ([string]$R.Output) @{ Models = $Models.ToArray(); Inf = $Inf }
}

function Invoke-WorkerAddPrinter {
    param($A, $Sink)

    $Name    = [string]$A.Name
    $Address = [string]$A.Address
    $Driver  = [string]$A.Driver
    $Inf     = [string]$A.Inf

    if (Get-Printer -Name $Name -ErrorAction SilentlyContinue) { return New-OpResult $false ("A printer named '{0}' already exists." -f $Name) }

    if ($Inf -ne '') {
        Write-Sink $Sink ('Installing the printer driver: ' + $Driver)
        Add-PrinterDriver -Name $Driver -InfPath $Inf -ErrorAction Stop
    }
    elseif (-not (Get-PrinterDriver -Name $Driver -ErrorAction SilentlyContinue)) {
        return New-OpResult $false ("The driver '{0}' is not installed." -f $Driver)
    }

    $PortName = 'IP_' + $Address

    if (-not (Get-PrinterPort -Name $PortName -ErrorAction SilentlyContinue)) {
        Write-Sink $Sink ('Creating TCP/IP port ' + $PortName)
        Add-PrinterPort -Name $PortName -PrinterHostAddress $Address -ErrorAction Stop
    }

    Add-Printer -Name $Name -DriverName $Driver -PortName $PortName -ErrorAction Stop

    New-OpResult $true ("Printer '{0}' was added on port {1}." -f $Name, $PortName)
}

function Invoke-WorkerPrinterBackup {
    param($A, $Sink)

    $Names = @($A.Names)
    $Dest  = [string]$A.Dest

    New-Item -ItemType Directory -Path $Dest -Force -ErrorAction Stop | Out-Null

    $DriverRoot = Join-Path $Dest 'Drivers'
    $Copied  = @{}
    $Entries = New-Object System.Collections.Generic.List[object]

    $DefaultName = ''
    try { $DefaultName = [string](@(Get-CimInstance Win32_Printer -Filter 'Default=True' -ErrorAction Stop)[0]).Name } catch { }

    $Inbox = @('ntprint.inf', 'prnms001.inf', 'prnms002.inf', 'prnms003.inf', 'prnms009.inf')

    foreach ($Name in $Names) {
        try {
            $P    = Get-Printer -Name $Name -ErrorAction Stop
            $Port = Get-PrinterPort -Name $P.PortName -ErrorAction SilentlyContinue
            $Drv  = @(Get-PrinterDriver -Name $P.DriverName -ErrorAction SilentlyContinue)[0]
            $Cfg  = Get-PrintConfiguration -PrinterName $Name -ErrorAction SilentlyContinue

            $DriverFolder = ''
            $InfName      = ''

            if ($Drv -and $Drv.InfPath -and (Test-Path -LiteralPath $Drv.InfPath)) {
                $InfName = Split-Path -Leaf $Drv.InfPath

                if ($Inbox -notcontains $InfName.ToLowerInvariant()) {
                    $Key = [string]$Drv.Name

                    if (-not $Copied.ContainsKey($Key)) {
                        $Safe   = ($Key -replace '[^A-Za-z0-9\.\-_ ]', '_')
                        $Target = Join-Path $DriverRoot $Safe

                        Write-Sink $Sink ('Copying driver files: ' + $Key)
                        New-Item -ItemType Directory -Path $Target -Force -ErrorAction Stop | Out-Null
                        Copy-Item -Path (Join-Path (Split-Path -Parent $Drv.InfPath) '*') -Destination $Target -Recurse -Force -ErrorAction Stop
                        $Copied[$Key] = $Safe
                    }

                    $DriverFolder = $Copied[$Key]
                }
            }

            $Entry = [ordered]@{
                Name          = [string]$P.Name
                DriverName    = [string]$P.DriverName
                PortName      = [string]$P.PortName
                PortAddress   = ''
                PortNumber    = 0
                Shared        = [bool]$P.Shared
                ShareName     = [string]$P.ShareName
                Location      = [string]$P.Location
                Comment       = [string]$P.Comment
                IsDefault     = ([string]$P.Name -eq $DefaultName)
                PaperSize     = ''
                DuplexingMode = ''
                Color         = $null
                Collate       = $null
                DriverFolder  = $DriverFolder
                InfName       = $InfName
            }

            if ($Port) {
                if ($Port.PrinterHostAddress) { $Entry.PortAddress = [string]$Port.PrinterHostAddress }
                if ($Port.PortNumber)         { $Entry.PortNumber  = [int]$Port.PortNumber }
            }

            if ($Cfg) {
                $Entry.PaperSize     = [string]$Cfg.PaperSize
                $Entry.DuplexingMode = [string]$Cfg.DuplexingMode
                $Entry.Color         = $Cfg.Color
                $Entry.Collate       = $Cfg.Collate
            }

            $Entries.Add([pscustomobject]$Entry)
            Write-Sink $Sink ('Saved: ' + $Name)
        }
        catch { Write-Sink $Sink ("[!] Could not back up '{0}': {1}" -f $Name, $_.Exception.Message) }
    }

    if ($Entries.Count -eq 0) { return New-OpResult $false 'No printer could be backed up.' }

    $Manifest = [ordered]@{
        Version  = 1
        Computer = $env:COMPUTERNAME
        Date     = (Get-Date).ToString('yyyy-MM-dd HH:mm')
        Printers = $Entries.ToArray()
    }

    $Json = ConvertTo-Json -InputObject $Manifest -Depth 5
    [System.IO.File]::WriteAllText((Join-Path $Dest 'manifest.json'), $Json, (New-Object System.Text.UTF8Encoding($true)))

    New-OpResult $true ('{0} printer(s) backed up to: {1}' -f $Entries.Count, $Dest)
}

function Invoke-WorkerPrinterRestore {
    param($A, $Sink)

    $Folder   = [string]$A.Folder
    $Manifest = Join-Path $Folder 'manifest.json'

    if (-not (Test-Path -LiteralPath $Manifest)) { return New-OpResult $false 'manifest.json was not found in the selected backup.' }

    $M = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Manifest -Raw -Encoding UTF8)

    $Done = 0; $Skipped = 0; $Failed = 0

    foreach ($E in @($M.Printers)) {
        $Name = [string]$E.Name

        try {
            if (Get-Printer -Name $Name -ErrorAction SilentlyContinue) {
                Write-Sink $Sink ("Skipped '{0}': a printer with this name already exists." -f $Name)
                $Skipped++
                continue
            }

            if (-not (Get-PrinterDriver -Name $E.DriverName -ErrorAction SilentlyContinue)) {
                if (-not $E.DriverFolder) {
                    throw ("driver '{0}' is not installed here and its files were not saved (built-in Windows drivers must already exist on this PC)." -f $E.DriverName)
                }

                $Inf = Join-Path (Join-Path (Join-Path $Folder 'Drivers') ([string]$E.DriverFolder)) ([string]$E.InfName)
                if (-not (Test-Path -LiteralPath $Inf)) { throw 'the saved driver files are missing from the backup.' }

                Write-Sink $Sink ('Installing driver: ' + $E.DriverName)
                [void](Invoke-ExternalTool -FilePath (Join-Path $env:SystemRoot 'System32\pnputil.exe') -Arguments ('/add-driver "{0}" /install' -f $Inf) -Sink $Sink)
                Add-PrinterDriver -Name $E.DriverName -InfPath $Inf -ErrorAction Stop
            }

            if (-not (Get-PrinterPort -Name $E.PortName -ErrorAction SilentlyContinue)) {
                if (-not $E.PortAddress) { throw ("port '{0}' does not exist on this PC (USB / local ports cannot be recreated)." -f $E.PortName) }

                $PortArgs = @{ Name = [string]$E.PortName; PrinterHostAddress = [string]$E.PortAddress; ErrorAction = 'Stop' }
                if ([int]$E.PortNumber -gt 0 -and [int]$E.PortNumber -ne 9100) { $PortArgs.PortNumber = [int]$E.PortNumber }

                Add-PrinterPort @PortArgs
            }

            $Add = @{ Name = $Name; DriverName = [string]$E.DriverName; PortName = [string]$E.PortName; ErrorAction = 'Stop' }
            if ($E.Shared -and $E.ShareName) { $Add.Shared = $true; $Add.ShareName = [string]$E.ShareName }
            if ($E.Location) { $Add.Location = [string]$E.Location }
            if ($E.Comment)  { $Add.Comment  = [string]$E.Comment }

            Add-Printer @Add

            $Cfg = @{ PrinterName = $Name; ErrorAction = 'Stop' }
            if ($E.PaperSize)     { $Cfg.PaperSize     = [string]$E.PaperSize }
            if ($E.DuplexingMode) { $Cfg.DuplexingMode = [string]$E.DuplexingMode }
            if ($null -ne $E.Color)   { $Cfg.Color   = [bool]$E.Color }
            if ($null -ne $E.Collate) { $Cfg.Collate = [bool]$E.Collate }

            if ($Cfg.Count -gt 2) {
                try { Set-PrintConfiguration @Cfg } catch { Write-Sink $Sink ("[!] Settings of '{0}' could not be fully restored: {1}" -f $Name, $_.Exception.Message) }
            }

            if ($E.IsDefault) { try { (New-Object -ComObject WScript.Network).SetDefaultPrinter($Name) } catch { } }

            Write-Sink $Sink ('Restored: ' + $Name)
            $Done++
        }
        catch {
            Write-Sink $Sink ("[!] '{0}' failed: {1}" -f $Name, $_.Exception.Message)
            $Failed++
        }
    }

    New-OpResult ($Failed -eq 0) ('Restored {0}, skipped {1}, failed {2}.' -f $Done, $Skipped, $Failed)
}

function Invoke-WorkerPrintBrm {
    param($A, $Sink)

    $Exe = Join-Path $env:SystemRoot 'System32\spool\tools\PrintBrm.exe'
    if (-not (Test-Path -LiteralPath $Exe)) { return New-OpResult $false 'PrintBrm.exe was not found on this Windows edition.' }

    $File = [string]$A.File

    if ([string]$A.Mode -eq 'restore') { $Args2 = '-R -F "{0}" -O FORCE' -f $File }
    else                               { $Args2 = '-B -F "{0}"' -f $File }

    Write-Sink $Sink 'Running PrintBrm (this can take several minutes)...'
    $R = Invoke-ExternalTool -FilePath $Exe -Arguments $Args2 -Sink $Sink

    New-OpResult ($R.ExitCode -eq 0) ('PrintBrm finished (exit code {0}).' -f $R.ExitCode) ([string]$R.Output)
}

# ---- 5.6 Accounts and Active Directory ----

function Invoke-WorkerDomainInfo {
    param($A, $Sink)

    $CS = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
    $L  = New-Object System.Collections.Generic.List[string]

    $L.Add('Computer      : ' + $env:COMPUTERNAME)

    if ($CS.PartOfDomain) {
        $L.Add('Membership    : Domain-joined')
        $L.Add('Domain        : ' + $CS.Domain)
        $L.Add('Logon server  : ' + $env:LOGONSERVER)
    }
    else {
        $L.Add('Membership    : Workgroup (not domain-joined)')
        $L.Add('Workgroup     : ' + $CS.Domain)
    }

    $L.Add('Current user  : ' + $env:USERDOMAIN + '\' + $env:USERNAME)

    try {
        $Tool = Join-Path ([string]$env:SystemRoot) 'System32\dsregcmd.exe'
        $R    = Invoke-ExternalTool -FilePath $Tool -Arguments '/status' -Sink $null -HeartbeatSeconds 60

        foreach ($Line in ($R.Output -split "`r?`n")) {
            if ($Line -match '^\s*(AzureAdJoined|EnterpriseJoined|DomainJoined|WorkplaceJoined|TenantName)\s*:') {
                $L.Add('Join state    : ' + $Line.Trim())
            }
        }
    }
    catch { }

    New-OpResult $true 'Domain information loaded.' ($L -join "`r`n") @{ Domain = [bool]$CS.PartOfDomain }
}

function Invoke-WorkerDomainTool {
    param($A, $Sink)

    $Kind = [string]$A.Kind
    $Sys  = Join-Path ([string]$env:SystemRoot) 'System32'

    switch ($Kind) {

        'whoami' {
            $R = Invoke-ExternalTool -FilePath (Join-Path $Sys 'whoami.exe') -Arguments '/user /groups /fo list' -Sink $Sink
            return New-OpResult ($R.ExitCode -eq 0) 'Current user and group memberships.' $R.Output
        }

        'gpupdate' {
            $R = Invoke-ExternalTool -FilePath (Join-Path $Sys 'gpupdate.exe') -Arguments '/force' -Sink $Sink
            return New-OpResult ($R.ExitCode -eq 0) ('gpupdate finished with exit code {0}.' -f $R.ExitCode) $R.Output
        }

        'gpresult' {
            $Scope = 'user'
            if ([bool]$A.IsAdmin) { $Scope = 'computer' }
            $R = Invoke-ExternalTool -FilePath (Join-Path $Sys 'gpresult.exe') -Arguments ('/r /scope {0}' -f $Scope) -Sink $Sink
            return New-OpResult ($R.ExitCode -eq 0) ('Group Policy summary ({0} scope).' -f $Scope) $R.Output
        }

        'secure' {
            try {
                $Result = Test-ComputerSecureChannel -ErrorAction Stop
                if ($Result) { return New-OpResult $true 'The secure channel with the domain is healthy.' }
                return New-OpResult $false 'The secure channel is BROKEN. Repair it with Test-ComputerSecureChannel -Repair using a domain admin account.'
            }
            catch { return New-OpResult $false ('Secure channel test failed: ' + $_.Exception.Message) }
        }
    }

    New-OpResult $false 'Unknown tool.'
}

function Invoke-WorkerAdLookup {
    param($A, $Sink)

    $Name = [string]$A.User
    $CS   = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop

    if (-not $CS.PartOfDomain) {
        return New-OpResult $false 'This computer is not joined to a domain, so directory lookup is not available.'
    }

    $Escaped = $Name.Replace('\', '\5c').Replace('*', '\2a').Replace('(', '\28').Replace(')', '\29')

    $Searcher = [adsisearcher]('(&(objectCategory=person)(objectClass=user)(sAMAccountName={0}))' -f $Escaped)
    [void]$Searcher.PropertiesToLoad.AddRange(@(
        'displayname', 'samaccountname', 'mail', 'title', 'department', 'useraccountcontrol',
        'msds-user-account-control-computed', 'pwdlastset', 'lastlogontimestamp', 'memberof'
    ))
    $Searcher.ServerTimeLimit = New-TimeSpan -Seconds 15
    $Searcher.ClientTimeout   = New-TimeSpan -Seconds 20

    $Found = $Searcher.FindOne()

    if (-not $Found) { return New-OpResult $false ('No directory user named "{0}" was found.' -f $Name) }

    $Get = { param($Prop) $V = $Found.Properties[$Prop]; if ($V -and $V.Count -gt 0) { return $V[0] }; return $null }

    $Uac      = 0; $Computed = 0
    $UacValue = & $Get 'useraccountcontrol';                  if ($null -ne $UacValue)  { $Uac = [int]$UacValue }
    $CompVal  = & $Get 'msds-user-account-control-computed';  if ($null -ne $CompVal)   { $Computed = [int]$CompVal }

    $Enabled = 'Yes'; if ($Uac -band 2) { $Enabled = 'NO (disabled)' }
    $Locked  = 'No';  if ($Computed -band 0x10) { $Locked = 'YES (locked out)' }

    $PwdSet = 'Unknown'
    $PwdRaw = & $Get 'pwdlastset'
    if ($null -ne $PwdRaw) {
        if ([int64]$PwdRaw -gt 0) { $PwdSet = [datetime]::FromFileTime([int64]$PwdRaw).ToString('yyyy-MM-dd HH:mm') }
        else { $PwdSet = 'Must change at next logon' }
    }

    $LastLogon = 'Unknown'
    $LogonRaw  = & $Get 'lastlogontimestamp'
    if ($null -ne $LogonRaw -and [int64]$LogonRaw -gt 0) { $LastLogon = [datetime]::FromFileTime([int64]$LogonRaw).ToString('yyyy-MM-dd HH:mm') }

    $Groups = 0
    if ($Found.Properties['memberof']) { $Groups = $Found.Properties['memberof'].Count }

    $L = @(
        ('Display name : ' + (Get-SafeValue (& $Get 'displayname') '-')),
        ('Account      : ' + (Get-SafeValue (& $Get 'samaccountname') '-')),
        ('E-mail       : ' + (Get-SafeValue (& $Get 'mail') '-')),
        ('Title        : ' + (Get-SafeValue (& $Get 'title') '-')),
        ('Department   : ' + (Get-SafeValue (& $Get 'department') '-')),
        ('Enabled      : ' + $Enabled),
        ('Locked       : ' + $Locked),
        ('Password set : ' + $PwdSet),
        ('Last logon   : ' + $LastLogon + '  (replicated value, may lag up to 14 days)'),
        ('Groups       : ' + $Groups)
    )

    New-OpResult $true ('Directory lookup for "{0}" completed.' -f $Name) ($L -join "`r`n")
}

function Invoke-WorkerLocalUsers {
    param($A, $Sink)

    $Rows = @(foreach ($U in @(Get-LocalUser -ErrorAction Stop)) {

        $Enabled = 'No'; if ($U.Enabled) { $Enabled = 'Yes' }
        $Logon = '-';    if ($U.LastLogon) { $Logon = $U.LastLogon.ToString('yyyy-MM-dd HH:mm') }
        $PwdSet = '-';   if ($U.PasswordLastSet) { $PwdSet = $U.PasswordLastSet.ToString('yyyy-MM-dd HH:mm') }

        [pscustomobject]@{
            Name        = [string]$U.Name
            Enabled     = $Enabled
            LastLogon   = $Logon
            PasswordSet = $PwdSet
            Description = [string]$U.Description
        }
    })

    New-OpResult $true ('{0} local account(s).' -f $Rows.Count) '' $Rows
}

function Invoke-WorkerUserToggle {
    param($A, $Sink)

    $Name = [string]$A.Name

    if ([bool]$A.Enable) {
        Enable-LocalUser -Name $Name -ErrorAction Stop
        return New-OpResult $true ('Account "{0}" enabled.' -f $Name)
    }

    Disable-LocalUser -Name $Name -ErrorAction Stop
    New-OpResult $true ('Account "{0}" disabled.' -f $Name)
}

function Invoke-WorkerUserPassword {
    param($A, $Sink)

    $Name = [string]$A.Name

    Set-LocalUser -Name $Name -Password $A.Password -ErrorAction Stop
    New-OpResult $true ('Password for "{0}" was reset.' -f $Name)
}

# ---- 5.7 Windows Optimizer and programs ----

function Invoke-WorkerCatalogApply {
    param($A, $Sink)

    $Undo  = ([string]$A.Mode -eq 'undo')
    $Items = @($A.Items)

    # Scripts from the catalog use Write-Host: send that text to the live output instead.
    function Write-Host {
        param([Parameter(ValueFromRemainingArguments = $true)]$Object, $ForegroundColor, $BackgroundColor, [switch]$NoNewline, $Separator)
        Write-Sink $Sink (($Object | ForEach-Object { [string]$_ }) -join ' ')
    }

    function Set-CatalogRegistry {
        param($R, [bool]$UseOriginal)

        $Value = [string]$R.v
        if ($UseOriginal) { $Value = [string]$R.o }

        $Path = [string]$R.p

        if ($Path -like 'HKU:*' -and -not (Get-PSDrive -Name HKU -ErrorAction SilentlyContinue)) {
            [void](New-PSDrive -Name HKU -PSProvider Registry -Root HKEY_USERS)
        }

        if ($Value -eq '<RemoveEntry>') {
            Remove-ItemProperty -LiteralPath $Path -Name ([string]$R.n) -ErrorAction SilentlyContinue
            return
        }

        if (-not (Test-Path -LiteralPath $Path)) { [void](New-Item -Path $Path -Force -ErrorAction Stop) }

        $Type = [string]$R.t

        if ($Type -eq 'DWord') {
            $Number = [int64]$Value
            if ($Number -lt 0) { $Number += 4294967296 }
            $Data = [BitConverter]::ToInt32([BitConverter]::GetBytes([uint32]$Number), 0)
        }
        elseif ($Type -eq 'QWord') { $Data = [int64]$Value }
        else { $Data = $Value }

        [void](New-ItemProperty -LiteralPath $Path -Name ([string]$R.n) -PropertyType $Type -Value $Data -Force -ErrorAction Stop)
    }

    if ([bool]$A.RestorePoint) { Write-Sink $Sink (New-RestorePointSafe 'Windows Optimizer') }

    $Ok = 0; $Failed = 0; $Restart = $false; $Explorer = $false

    foreach ($Item in $Items) {
        $Name = [string]$Item.name

        try {
            if ([string]$Item.group -eq 'Debloat') {
                $Pkg = [string]$Item.id

                if (-not $Undo) {
                    Write-Sink $Sink ('Removing app: ' + $Name)
                    Get-AppxPackage -AllUsers -Name $Pkg -ErrorAction SilentlyContinue | Remove-AppxPackage -AllUsers -ErrorAction SilentlyContinue
                    Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -eq $Pkg } |
                        Remove-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Out-Null
                }
                else {
                    Write-Sink $Sink ('Reinstalling app: ' + $Name)
                    $Found = @(Get-AppxPackage -AllUsers -Name $Pkg -ErrorAction SilentlyContinue)

                    if ($Found.Count -gt 0) {
                        foreach ($P in $Found) { Add-AppxPackage -DisableDevelopmentMode -Register (Join-Path $P.InstallLocation 'AppXManifest.xml') -ErrorAction Stop }
                    }
                    elseif ([string]$Item.store) {
                        $Winget = (Get-Command winget.exe -ErrorAction SilentlyContinue).Source
                        if (-not $Winget) { throw 'winget is not available to reinstall this app. Install it from the Microsoft Store.' }
                        $R = Invoke-ExternalTool -FilePath $Winget -Arguments ('install --id {0} --source msstore --accept-package-agreements --accept-source-agreements --silent' -f $Item.store) -Sink $Sink
                        if ($R.ExitCode -ne 0) { throw ('winget exit code ' + $R.ExitCode) }
                    }
                    else { throw 'no reinstall source is known for this app.' }
                }

                Write-Sink $Sink ('[OK] ' + $Name)
                $Ok++
                continue
            }

            if (-not $Undo) { Write-Sink $Sink ('Applying: ' + $Name) } else { Write-Sink $Sink ('Reverting: ' + $Name) }

            $Did = $false

            foreach ($R in @($Item.reg)) { if ($null -ne $R) { Set-CatalogRegistry -R $R -UseOriginal $Undo; $Did = $true } }

            foreach ($S in @($Item.svc)) {
                if ($null -eq $S) { continue }
                $Type = [string]$S.s
                if ($Undo) { $Type = [string]$S.o }
                try { Set-Service -Name ([string]$S.n) -StartupType $Type -ErrorAction Stop; $Did = $true }
                catch { Write-Sink $Sink ("  service {0}: {1}" -f $S.n, $_.Exception.Message) }
            }

            foreach ($F in @($Item.feat)) {
                if (-not $F) { continue }
                if ($Undo) { $Fr = Disable-WindowsOptionalFeature -Online -FeatureName ([string]$F) -NoRestart -ErrorAction Stop }
                else       { $Fr = Enable-WindowsOptionalFeature  -Online -FeatureName ([string]$F) -All -NoRestart -ErrorAction Stop }
                if ($Fr.RestartNeeded) { $Restart = $true }
                $Did = $true
            }

            $Code = [string]$Item.inv
            if ($Undo) { $Code = [string]$Item.undo }

            if ($Code.Trim() -ne '') {
                $Text = (& ([scriptblock]::Create($Code)) 2>&1 | Out-String).Trim()
                if ($Text -ne '') { Write-Sink $Sink ('  ' + ($Text -replace '\r?\n', "`n  ")) }
                $Did = $true
            }

            if (-not $Did) { throw 'there is nothing to undo for this item.' }

            if ($Item.explorer) { $Explorer = $true }
            Write-Sink $Sink ('[OK] ' + $Name)
            $Ok++
        }
        catch {
            Write-Sink $Sink ("[FAILED] {0}: {1}" -f $Name, $_.Exception.Message)
            $Failed++
        }
    }

    if ($Explorer) {
        Write-Sink $Sink 'Refreshing Windows Explorer so the changes show...'
        Stop-Process -Name explorer -Force -ErrorAction SilentlyContinue
    }

    $Message = '{0} item(s) done, {1} failed.' -f $Ok, $Failed
    if ($Restart) { $Message += ' A restart is required to finish.' }

    New-OpResult ($Failed -eq 0) $Message '' @{ RestartNeeded = $Restart }
}

function Invoke-WorkerCatalogStatus {
    param($A, $Sink)

    $Items  = @($A.Items)
    $Result = @{}

    $Features = $null
    if (@($Items | Where-Object { $_.feat -and @($_.feat).Count -gt 0 }).Count -gt 0) {
        $Features = @{}
        foreach ($F in @(Get-WindowsOptionalFeature -Online -ErrorAction SilentlyContinue)) { $Features[[string]$F.FeatureName] = [string]$F.State }
    }

    $Packages = $null
    if (@($Items | Where-Object { $_.group -eq 'Debloat' }).Count -gt 0) {
        $Packages = @(Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.Name })
    }

    function Test-RegistryValue {
        param($R)

        $Path = [string]$R.p
        if ($Path -like 'HKU:*' -and -not (Get-PSDrive -Name HKU -ErrorAction SilentlyContinue)) {
            [void](New-PSDrive -Name HKU -PSProvider Registry -Root HKEY_USERS)
        }

        $Want = [string]$R.v
        $Prop = Get-ItemProperty -LiteralPath $Path -Name ([string]$R.n) -ErrorAction SilentlyContinue

        if ($Want -eq '<RemoveEntry>') { return ($null -eq $Prop) }
        if ($null -eq $Prop) { return $false }

        $Cur = $Prop.([string]$R.n)

        if ([string]$R.t -eq 'DWord' -or [string]$R.t -eq 'QWord') {
            $A1 = [int64]$Cur; $B1 = [int64]$Want
            if ($A1 -lt 0) { $A1 += 4294967296 }
            if ($B1 -lt 0) { $B1 += 4294967296 }
            return ($A1 -eq $B1)
        }

        return ([string]$Cur -eq $Want)
    }

    foreach ($Item in $Items) {
        $Id = [string]$Item.id
        $State = '-'

        try {
            if ([string]$Item.group -eq 'Debloat') {
                if ($Packages -contains $Id) { $State = 'Installed' } else { $State = 'Removed' }
            }
            elseif ($Item.feat -and @($Item.feat).Count -gt 0) {
                $On = @($Item.feat | Where-Object { $Features[[string]$_] -eq 'Enabled' }).Count
                if ($On -eq @($Item.feat).Count) { $State = 'Enabled' } elseif ($On -eq 0) { $State = 'Disabled' } else { $State = 'Partial' }
            }
            else {
                $Checks = New-Object System.Collections.Generic.List[bool]

                foreach ($R in @($Item.reg)) { if ($null -ne $R) { $Checks.Add([bool](Test-RegistryValue $R)) } }

                foreach ($S in @($Item.svc)) {
                    if ($null -eq $S) { continue }
                    $Svc = Get-Service -Name ([string]$S.n) -ErrorAction SilentlyContinue
                    if ($Svc) { $Checks.Add(([string]$Svc.StartType -eq [string]$S.s)) }
                }

                if ($Checks.Count -gt 0) {
                    $Yes = @($Checks | Where-Object { $_ }).Count
                    if ($Yes -eq $Checks.Count) { $State = 'Applied' } elseif ($Yes -eq 0) { $State = 'Not applied' } else { $State = 'Partial' }
                }
            }
        }
        catch { $State = '?' }

        $Result[$Id] = $State
    }

    New-OpResult $true 'Status refreshed.' '' $Result
}

function Invoke-WorkerWingetRun {
    param($A, $Sink)

    $Winget = (Get-Command winget.exe -ErrorAction SilentlyContinue).Source

    if (-not $Winget) {
        $Candidates = @(Get-ChildItem -Path (Join-Path $env:ProgramFiles 'WindowsApps') -Filter 'winget.exe' -Recurse -ErrorAction SilentlyContinue)
        if ($Candidates.Count -gt 0) { $Winget = $Candidates[0].FullName }
    }

    if (-not $Winget) {
        return New-OpResult $false 'winget (Windows Package Manager) was not found. Install "App Installer" from the Microsoft Store, then try again.'
    }

    $Mode = [string]$A.Mode
    $Ok = 0; $Failed = 0

    function Get-CleanOutput {
        param([string]$Text)
        $Lines = foreach ($L in ($Text -split '\r?\n')) {
            $T = $L.Trim()
            if ($T -eq '' -or $T -match '^[-\\|/]$' -or $T -match '[\u2588\u2592\u2591]') { continue }
            $T
        }
        return ($Lines -join "`n")
    }

    if ($Mode -eq 'upgrade') {
        Write-Sink $Sink 'Updating all programs (this can take a long time)...'
        $R = Invoke-ExternalTool -FilePath $Winget -Arguments 'upgrade --all --silent --include-unknown --accept-package-agreements --accept-source-agreements --disable-interactivity' -Sink $Sink -HeartbeatSeconds 15
        $Text = Get-CleanOutput ([string]$R.Output)
        return New-OpResult ($R.ExitCode -eq 0 -or $R.ExitCode -eq -1978335189) ('winget upgrade finished (exit code {0}).' -f $R.ExitCode) $Text
    }

    foreach ($Id in @($A.Ids)) {
        $Id = [string]$Id
        if ($Id -notmatch '^[A-Za-z0-9\.\-_+]{1,120}$') { Write-Sink $Sink ('[SKIPPED] invalid package id: ' + $Id); $Failed++; continue }

        # programs added by the user from a local installer (Config\LocalApps.json)
        if ($Id.StartsWith('local.')) {
            $Item = $A.Local[$Id]
            if ($null -eq $Item) { Write-Sink $Sink ('[SKIPPED] unknown local program: ' + $Id); $Failed++; continue }
            if ($Mode -eq 'uninstall') {
                Write-Sink $Sink ('[SKIPPED] {0}: uninstall it from Windows Settings > Apps (the program has no silent uninstall saved).' -f $Item.Name)
                $Failed++; continue
            }

            $Path = [string]$Item.Path
            if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
                # allow a path relative to the program folder (e.g. Installers\Setup.exe next to the exe)
                $Alt = Join-Path ([string]$A.AppRoot) $Path
                if (Test-Path -LiteralPath $Alt -PathType Leaf) { $Path = $Alt }
            }
            if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
                Write-Sink $Sink ('[FAILED] {0}: installer not found: {1}' -f $Item.Name, $Item.Path); $Failed++; continue
            }

            $Ext = [IO.Path]::GetExtension($Path).ToLowerInvariant()
            $InstArgs = [string]$Item.Args
            $File = $Path
            if ($Ext -eq '.msi') { $File = 'msiexec.exe'; if ($InstArgs.Trim() -eq '') { $InstArgs = '/qn /norestart' }; $InstArgs = ('/i "{0}" {1}' -f $Path, $InstArgs) }
            elseif ($Ext -eq '.bat' -or $Ext -eq '.cmd') { $File = 'cmd.exe'; $InstArgs = ('/c ""{0}" {1}"' -f $Path, $InstArgs) }

            Write-Sink $Sink ('install (local): {0}  [{1}]' -f $Item.Name, $Path)
            $R = Invoke-ExternalTool -FilePath $File -Arguments $InstArgs -Sink $Sink -HeartbeatSeconds 15

            # 3010 = success, restart required; 1641 = success, restarting
            if ($R.ExitCode -eq 0 -or $R.ExitCode -eq 3010 -or $R.ExitCode -eq 1641) {
                $Note = ''
                if ($R.ExitCode -ne 0) { $Note = ' (restart required)' }
                Write-Sink $Sink ('[OK] ' + $Item.Name + $Note); $Ok++
            }
            else { Write-Sink $Sink ('[FAILED] {0} (exit code {1})' -f $Item.Name, $R.ExitCode); $Failed++ }
            continue
        }

        if ($Mode -eq 'uninstall') { $Cmd = 'uninstall --id {0} -e --silent --disable-interactivity' -f $Id }
        else { $Cmd = 'install --id {0} -e --silent --accept-package-agreements --accept-source-agreements --disable-interactivity' -f $Id }

        Write-Sink $Sink ('{0}: {1}' -f $Mode, $Id)
        $R = Invoke-ExternalTool -FilePath $Winget -Arguments $Cmd -Sink $Sink -HeartbeatSeconds 15

        # -1978335189 (0x8A15002B) = already installed / nothing to do
        if ($R.ExitCode -eq 0 -or $R.ExitCode -eq -1978335189) { Write-Sink $Sink ('[OK] ' + $Id); $Ok++ }
        else {
            $Clean = Get-CleanOutput ([string]$R.Output)
            $Tail = (@($Clean -split "`n") | Select-Object -Last 3) -join ' '
            Write-Sink $Sink ('[FAILED] {0} (exit code {1}) {2}' -f $Id, $R.ExitCode, $Tail)
            $Failed++
        }
    }

    New-OpResult ($Failed -eq 0) ('{0} program(s) done, {1} failed.' -f $Ok, $Failed)
}

# ---- 5.8 Windows Tweaks ----

function Invoke-WorkerKeyboardFix {
    param($A, $Sink)

    $Key = 'HKLM\SYSTEM\CurrentControlSet\Control\Keyboard Layout'

    if ([bool]$A.RestorePoint) { Write-Sink $Sink (New-RestorePointSafe 'Keyboard layout fix') }

    if ([string]$A.Mode -eq 'revert') {
        $R = Invoke-ExternalTool -FilePath 'reg.exe' -Arguments ('delete "{0}" /v "Scancode Map" /f' -f $Key)
        $Done = 'The Scancode Map value was removed (default keyboard behaviour restored).'
    }
    else {
        $R = Invoke-ExternalTool -FilePath 'reg.exe' -Arguments ('add "{0}" /v "Scancode Map" /t REG_BINARY /d 000000000000000002000000380038E000000000 /f' -f $Key)
        $Done = 'Scancode Map was written. Alt + Shift now works from either side of the keyboard.'
    }

    if ($R.ExitCode -ne 0) { return New-OpResult $false ('reg.exe failed: ' + $R.Output) }

    New-OpResult $true ($Done + ' Sign out or restart for it to take effect.') '' @{ RestartNeeded = $true }
}

function Invoke-WorkerEditionInfo {
    param($A, $Sink)

    $OS = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    $Edition = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop).EditionID

    $Text = "Windows : {0}`r`nEdition : {1}`r`nBuild   : {2}" -f $OS.Caption, $Edition, $OS.BuildNumber
    New-OpResult $true ('Current edition: ' + $Edition) $Text @{ EditionID = $Edition }
}

function Invoke-WorkerEditionPro {
    param($A, $Sink)

    $Edition = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop).EditionID

    if ($Edition -eq 'Professional') {
        return New-OpResult $true 'This PC already runs Windows Pro. Nothing to change.'
    }

    if ($Edition -notin @('Core', 'CoreSingleLanguage', 'CoreN')) {
        return New-OpResult $false ("Edition '{0}' is not Home. Automatic switch to Pro is only offered for Home editions." -f $Edition)
    }

    if ([bool]$A.RestorePoint) { Write-Sink $Sink (New-RestorePointSafe 'Edition change to Pro') }

    Write-Sink $Sink 'Starting the edition upgrade (generic Pro key). Windows may restart by itself...'

    $Exe = Join-Path $env:SystemRoot 'System32\changepk.exe'
    Start-Process -FilePath $Exe -ArgumentList '/ProductKey', 'VK7JG-NPHTM-C97JM-9MPGT-3V66T' -ErrorAction Stop

    New-OpResult $true 'The edition upgrade was started. Follow the Windows prompts and let the PC restart. Windows is not activated by this step.'
}

function Invoke-WorkerOfficeChannel {
    param($A, $Sink)

    if ([bool]$A.RestorePoint) { Write-Sink $Sink (New-RestorePointSafe 'Office update channel fix') }

    $Keys = @(
        'HKLM\SOFTWARE\Policies\Microsoft\Office\16.0\Common\OfficeUpdate',
        'HKLM\SOFTWARE\Policies\Microsoft\cloud\office\16.0\Common\officeupdate',
        'HKCU\SOFTWARE\Policies\Microsoft\Office\16.0\Common\OfficeUpdate',
        'HKCU\SOFTWARE\Policies\Microsoft\cloud\office\16.0\Common\officeupdate'
    )

    $Removed = 0

    foreach ($Key in $Keys) {
        $Provider = $Key -replace '^HKLM\\', 'HKLM:\' -replace '^HKCU\\', 'HKCU:\'

        if (Test-Path -LiteralPath $Provider) {
            $R = Invoke-ExternalTool -FilePath 'reg.exe' -Arguments ('delete "{0}" /f' -f $Key)

            if ($R.ExitCode -ne 0) { return New-OpResult $false ('Could not remove {0}: {1}' -f $Key, $R.Output) }

            Write-Sink $Sink ('Removed: ' + $Key)
            $Removed++
        }
        else { Write-Sink $Sink ('Not present: ' + $Key) }
    }

    if ($Removed -eq 0) { return New-OpResult $true 'No Office update-channel policy keys were found. Nothing needed to change.' }

    New-OpResult $true ('{0} policy key(s) removed. Restart Windows, then run Office setup again.' -f $Removed) '' @{ RestartNeeded = $true }
}

function Invoke-WorkerOutlookOst {
    param($A, $Sink)

    $Key = 'HKCU\Software\Microsoft\Office\16.0\Outlook\PST'

    if ([string]$A.Mode -eq 'revert') {
        foreach ($Name in @('MaxLargeFileSize', 'WarnLargeFileSize')) {
            [void](Invoke-ExternalTool -FilePath 'reg.exe' -Arguments ('delete "{0}" /v {1} /f' -f $Key, $Name))
        }

        return New-OpResult $true 'Size limit values removed. Outlook uses its default limit (50 GB) again.'
    }

    $Gb = [int]$A.MaxGb

    if ($Gb -lt 5 -or $Gb -gt 1000) { return New-OpResult $false 'The size must be between 5 and 1000 GB.' }

    # Warning size: 5 GB below the maximum (90% for small limits). Registry values are in MB.
    if ($Gb -gt 10) { $WarnGb = $Gb - 5 } else { $WarnGb = [int][math]::Floor($Gb * 0.9) }

    $MaxMb  = $Gb * 1024
    $WarnMb = $WarnGb * 1024

    $R1 = Invoke-ExternalTool -FilePath 'reg.exe' -Arguments ('add "{0}" /v MaxLargeFileSize /t REG_DWORD /d {1} /f' -f $Key, $MaxMb)
    $R2 = Invoke-ExternalTool -FilePath 'reg.exe' -Arguments ('add "{0}" /v WarnLargeFileSize /t REG_DWORD /d {1} /f' -f $Key, $WarnMb)

    if ($R1.ExitCode -ne 0 -or $R2.ExitCode -ne 0) { return New-OpResult $false ('reg.exe failed: ' + $R1.Output + ' ' + $R2.Output) }

    New-OpResult $true ('OST/PST limit set to {0} GB (warning at {1} GB) for the current user. Restart Outlook to apply it.' -f $Gb, $WarnGb)
}

# ---- 5.9 Custom commands ----

function Invoke-WorkerCustomCommand {
    param($A, $Sink)

    $Code = [string]$A.Code

    if ([string]::IsNullOrWhiteSpace($Code)) { return New-OpResult $false 'The command is empty.' }

    # Runs in a separate hidden PowerShell so a bad command can never crash the application.
    # The child process inherits the rights of this program (Administrator when the program runs as Administrator).
    # No filtering is done: whatever the technician saves is what runs.
    $NL = [Environment]::NewLine
    $Wrapped = 'try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }' + $NL +
               "`$ErrorActionPreference = 'Continue'" + $NL +
               '& {' + $NL + $Code + $NL +
               '} 2>&1 | Out-String -Width 220'

    $Encoded  = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($Wrapped))
    $TempFile = $null
    $CmdLine  = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + $Encoded

    # A command line is limited to about 32,000 characters: long scripts are run from a temporary file instead.
    if ($CmdLine.Length -gt 24000) {
        $TempFile = Join-Path ([System.IO.Path]::GetTempPath()) ('ITHelpDeskPro-cmd-' + [guid]::NewGuid().ToString('N') + '.ps1')
        [System.IO.File]::WriteAllText($TempFile, $Wrapped, (New-Object System.Text.UTF8Encoding($true)))
        $CmdLine = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $TempFile + '"'
    }

    try {
        $R = Invoke-ExternalTool -FilePath 'powershell.exe' -Arguments $CmdLine -Sink $Sink -Utf8
    }
    finally {
        if ($TempFile) { Remove-Item -LiteralPath $TempFile -Force -ErrorAction SilentlyContinue }
    }

    $Output = [string]$R.Output
    if ([string]::IsNullOrWhiteSpace($Output)) { $Output = '(the command produced no output)' }

    New-OpResult ($R.ExitCode -eq 0) ('Finished with exit code {0}.' -f $R.ExitCode) $Output
}


# ---- 5.10 Quick fixes (guided troubleshooting playbooks) ----

function Invoke-WorkerPlaybook {
    param($A, $Sink)

    $Id = [string]$A.Id
    $L  = New-Object System.Collections.Generic.List[string]
    $Ok = $true

    function Say { param([string]$T) Write-Sink $Sink ('  > ' + $T) }
    function Ping1 { param([string]$HostName) try { return [bool](Test-Connection -ComputerName $HostName -Count 2 -Quiet -ErrorAction Stop) } catch { return $false } }

    switch ($Id) {

        'printer' {
            Say '1/4 Stopping the Print Spooler...'
            Stop-Service -Name Spooler -Force -ErrorAction SilentlyContinue

            Say '2/4 Clearing stuck print jobs...'
            $Spool = Join-Path $env:SystemRoot 'System32\spool\PRINTERS'
            $Count = 0
            foreach ($F in @(Get-ChildItem -LiteralPath $Spool -File -Force -ErrorAction SilentlyContinue)) {
                try { Remove-Item -LiteralPath $F.FullName -Force -ErrorAction Stop; $Count++ } catch { }
            }
            $L.Add(('Stuck print job files removed: {0}' -f $Count))

            Say '3/4 Starting the Print Spooler...'
            Start-Service -Name Spooler -ErrorAction SilentlyContinue
            $State = [string](Get-Service -Name Spooler -ErrorAction SilentlyContinue).Status
            $L.Add('Print Spooler service: ' + $State)
            if ($State -ne 'Running') { $Ok = $false }

            Say '4/4 Checking installed printers...'
            $Default = ''
            try { $Default = [string](Get-CimInstance Win32_Printer -Filter 'Default=True' -ErrorAction Stop | Select-Object -First 1).Name } catch { }
            $Printers = @(Get-Printer -ErrorAction SilentlyContinue)
            if ($Printers.Count -eq 0) { $L.Add('No printers are installed.') }
            foreach ($P in $Printers) {
                $Mark = ''; if ($P.Name -eq $Default) { $Mark = '  [default]' }
                $L.Add(('Printer: {0} | {1} | port {2}{3}' -f $P.Name, $P.PrinterStatus, $P.PortName, $Mark))
            }
            $L.Add('')
            $L.Add('Next: print a test page from Printer Management. If it still fails, check the cable / network port and the driver.')
        }

        'internet' {
            Say '1/5 Reading the IP configuration...'
            $Cfg = @(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object { $_.IPv4Address -and $_.NetAdapter.Status -eq 'Up' })
            $Gateway = ''
            foreach ($C in $Cfg) {
                $Gw = ''; if ($C.IPv4DefaultGateway) { $Gw = [string]$C.IPv4DefaultGateway.NextHop }
                if (-not $Gateway -and $Gw) { $Gateway = $Gw }
                $Dns = (@($C.DnsServer.ServerAddresses) -join ', ')
                $L.Add(('Adapter {0}: IP {1} | gateway {2} | DNS {3}' -f $C.InterfaceAlias, [string]$C.IPv4Address.IPAddress, $Gw, $Dns))
            }

            Say '2/5 Pinging the router / gateway...'
            $GwOk = $false
            if ($Gateway) { $GwOk = Ping1 $Gateway }
            $L.Add(('Gateway {0}: {1}' -f $Gateway, $(if ($GwOk) { 'reachable' } else { 'NOT reachable' })))

            Say '3/5 Pinging the internet (8.8.8.8)...'
            $NetOk = Ping1 '8.8.8.8'
            $L.Add('Internet by IP (8.8.8.8): ' + $(if ($NetOk) { 'reachable' } else { 'NOT reachable' }))

            Say '4/5 Testing DNS (google.com)...'
            $DnsOk = $false
            try { [void](Resolve-DnsName -Name 'google.com' -Type A -ErrorAction Stop); $DnsOk = $true } catch { }
            $L.Add('DNS lookup google.com: ' + $(if ($DnsOk) { 'works' } else { 'FAILED' }))

            Say '5/5 Flushing the DNS cache...'
            try { [void](& ipconfig.exe /flushdns 2>&1) } catch { }

            $L.Add('')
            if ($Cfg.Count -eq 0)      { $L.Add('Diagnosis: no connected network adapter. Check the cable / Wi-Fi connection.'); $Ok = $false }
            elseif (-not $Gateway)     { $L.Add('Diagnosis: connected but no gateway. Check DHCP / router.'); $Ok = $false }
            elseif (-not $GwOk)        { $L.Add('Diagnosis: the router is not answering. Check the cable / Wi-Fi signal / restart the router.'); $Ok = $false }
            elseif (-not $NetOk)       { $L.Add('Diagnosis: the router answers but there is no internet. Check the router WAN / ISP.'); $Ok = $false }
            elseif (-not $DnsOk)       { $L.Add('Diagnosis: internet works but DNS fails. Use Network Tools > Set DNS (8.8.8.8 / 1.1.1.1).'); $Ok = $false }
            else                       { $L.Add('Diagnosis: the connection looks healthy. Slowness is probably Wi-Fi signal, ISP speed or heavy usage.') }
        }

        'dns' {
            Say '1/3 Reading the DNS servers...'
            $Servers = @()
            foreach ($D in @(Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
                foreach ($S in @($D.ServerAddresses)) { if ($S -and ($Servers -notcontains $S)) { $Servers += $S } }
            }
            $L.Add('Configured DNS servers: ' + $(if ($Servers.Count) { $Servers -join ', ' } else { '(none)' }))

            Say '2/3 Testing each DNS server...'
            $Bad = 0
            foreach ($S in @($Servers + @('8.8.8.8', '1.1.1.1') | Select-Object -Unique)) {
                $Works = $false
                try { [void](Resolve-DnsName -Name 'google.com' -Server $S -Type A -DnsOnly -ErrorAction Stop); $Works = $true } catch { }
                $L.Add(('DNS server {0}: {1}' -f $S, $(if ($Works) { 'answers' } else { 'NO answer' })))
                if (-not $Works -and ($Servers -contains $S)) { $Bad++ }
            }

            Say '3/3 Flushing the DNS cache...'
            try { [void](& ipconfig.exe /flushdns 2>&1) } catch { }
            $L.Add('')
            if ($Bad -gt 0) { $L.Add('Diagnosis: a configured DNS server is not answering. Change the DNS in Network Tools to 8.8.8.8 / 1.1.1.1.'); $Ok = $false }
            else            { $L.Add('Diagnosis: the DNS servers answer. The cache was flushed; try the site again.') }
        }

        'slowpc' {
            Say '1/4 Reading uptime and memory...'
            $OS = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
            if ($OS) {
                $Up = (Get-Date) - $OS.LastBootUpTime
                $UsedPct = [int][math]::Round((1 - ($OS.FreePhysicalMemory / $OS.TotalVisibleMemorySize)) * 100)
                $L.Add(('Uptime: {0} day(s) {1} h' -f $Up.Days, $Up.Hours))
                $L.Add(('Memory in use: {0}% of {1} GB' -f $UsedPct, [math]::Round($OS.TotalVisibleMemorySize / 1MB, 1)))
                if ($Up.Days -ge 7)  { $L.Add('Advice: the PC has not been restarted for a week or more. Restart it.') }
                if ($UsedPct -ge 85) { $L.Add('Advice: memory is almost full. Close heavy programs or add RAM.') }
            }

            Say '2/4 Finding the heaviest programs...'
            $L.Add('')
            $L.Add('Top 5 by CPU time:')
            foreach ($P in @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.CPU } | Sort-Object CPU -Descending | Select-Object -First 5)) {
                $L.Add(('  {0,-28} {1,10} s' -f $P.ProcessName, [math]::Round($P.CPU, 0)))
            }
            $L.Add('Top 5 by memory:')
            foreach ($P in @(Get-Process -ErrorAction SilentlyContinue | Sort-Object WorkingSet64 -Descending | Select-Object -First 5)) {
                $L.Add(('  {0,-28} {1,10} MB' -f $P.ProcessName, [math]::Round($P.WorkingSet64 / 1MB, 0)))
            }

            Say '3/4 Checking disk space...'
            $L.Add('')
            foreach ($Disk in @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue)) {
                if (-not $Disk.Size) { continue }
                $FreePct = [int][math]::Round(($Disk.FreeSpace / $Disk.Size) * 100)
                $L.Add(('Disk {0}: {1}% free ({2} GB free)' -f $Disk.DeviceID, $FreePct, [math]::Round($Disk.FreeSpace / 1GB, 1)))
                if ($FreePct -lt 15) { $L.Add('Advice: disk ' + $Disk.DeviceID + ' is almost full. Run the "Disk almost full" fix.') }
            }

            Say '4/4 Counting startup programs...'
            $Startup = @(Get-CimInstance Win32_StartupCommand -ErrorAction SilentlyContinue).Count
            $L.Add(('Startup programs: {0}' -f $Startup))
            if ($Startup -gt 15) { $L.Add('Advice: many programs start with Windows. Disable the ones you do not need (Maintenance > Startup apps).') }
        }

        'diskfull' {
            Say '1/3 Measuring free space...'
            foreach ($Disk in @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue)) {
                if (-not $Disk.Size) { continue }
                $L.Add(('Disk {0}: {1} GB free of {2} GB' -f $Disk.DeviceID, [math]::Round($Disk.FreeSpace / 1GB, 1), [math]::Round($Disk.Size / 1GB, 1)))
            }

            Say '2/3 Cleaning temporary files older than 2 days...'
            $Cutoff = (Get-Date).AddDays(-2)
            $Freed = [int64]0
            foreach ($Dir in @($env:TEMP, (Join-Path $env:SystemRoot 'Temp'))) {
                if (-not $Dir -or -not (Test-Path -LiteralPath $Dir)) { continue }
                foreach ($F in @(Get-ChildItem -LiteralPath $Dir -File -Recurse -Force -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $Cutoff })) {
                    $Len = $F.Length
                    try { Remove-Item -LiteralPath $F.FullName -Force -ErrorAction Stop; $Freed += $Len } catch { }
                }
            }
            $L.Add(('Temporary files removed: {0} MB' -f [math]::Round($Freed / 1MB, 1)))

            Say '3/3 Measuring other big folders...'
            foreach ($Item in @(@('Windows Update download cache', (Join-Path $env:SystemRoot 'SoftwareDistribution\Download')), @('Downloads folder', (Join-Path $env:USERPROFILE 'Downloads')))) {
                $Size = [int64]0
                if (Test-Path -LiteralPath $Item[1]) {
                    foreach ($F in @(Get-ChildItem -LiteralPath $Item[1] -File -Recurse -Force -ErrorAction SilentlyContinue)) { $Size += $F.Length }
                }
                $L.Add(('{0}: {1} MB' -f $Item[0], [math]::Round($Size / 1MB, 0)))
            }
            $L.Add('')
            $L.Add('Next: empty the Recycle Bin and use Maintenance > Clean browser cache / Windows Update cache if more space is needed.')
        }

        'winupdate' {
            Say '1/4 Stopping the update services...'
            foreach ($S in @('wuauserv', 'bits', 'cryptsvc')) { Stop-Service -Name $S -Force -ErrorAction SilentlyContinue }

            Say '2/4 Clearing the update download cache...'
            $Dir = Join-Path $env:SystemRoot 'SoftwareDistribution\Download'
            $Removed = 0
            foreach ($I in @(Get-ChildItem -LiteralPath $Dir -Force -ErrorAction SilentlyContinue)) {
                try { Remove-Item -LiteralPath $I.FullName -Recurse -Force -ErrorAction Stop; $Removed++ } catch { }
            }
            $L.Add(('Cache items removed: {0}' -f $Removed))

            Say '3/4 Starting the update services...'
            foreach ($S in @('cryptsvc', 'bits', 'wuauserv')) { Start-Service -Name $S -ErrorAction SilentlyContinue }

            Say '4/4 Verifying the services...'
            foreach ($S in @('wuauserv', 'bits', 'cryptsvc')) {
                $State = [string](Get-Service -Name $S -ErrorAction SilentlyContinue).Status
                $L.Add(('{0}: {1}' -f $S, $State))
                if ($State -ne 'Running') { $Ok = $false }
            }
            $L.Add('')
            $L.Add('Next: open Windows Update and check for updates again.')
        }

        'audio' {
            Say '1/2 Restarting the Windows Audio services...'
            foreach ($S in @('AudioEndpointBuilder', 'Audiosrv')) {
                try { Restart-Service -Name $S -Force -ErrorAction Stop } catch { $L.Add(('Could not restart {0}: {1}' -f $S, $_.Exception.Message)); $Ok = $false }
                $L.Add(('{0}: {1}' -f $S, [string](Get-Service -Name $S -ErrorAction SilentlyContinue).Status))
            }

            Say '2/2 Listing the sound devices...'
            $Devices = @(Get-CimInstance Win32_SoundDevice -ErrorAction SilentlyContinue)
            if ($Devices.Count -eq 0) { $L.Add('No sound device was found. Check the driver in Device Manager.') }
            foreach ($D in $Devices) { $L.Add(('Sound device: {0} | status {1}' -f $D.Name, $D.Status)) }
            $L.Add('')
            $L.Add('Next: check the default playback device and that the volume is not muted.')
        }

        'wifi' {
            Say '1/3 Reading the Wi-Fi state...'
            $Info = ''
            try { $Info = ((& netsh.exe wlan show interfaces 2>&1) | Out-String).Trim() } catch { }
            if ($Info) { $L.Add($Info) } else { $L.Add('No Wi-Fi interface information (the PC may have no Wi-Fi adapter).') }

            Say '2/3 Restarting the WLAN service...'
            try { Restart-Service -Name WlanSvc -Force -ErrorAction Stop; $L.Add('WLAN AutoConfig: restarted') } catch { $L.Add('WLAN AutoConfig: ' + $_.Exception.Message); $Ok = $false }

            Say '3/3 Checking the adapters...'
            foreach ($N in @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'Wi-?Fi|Wireless|WLAN' -or $_.InterfaceDescription -match 'Wireless|Wi-?Fi|802\.11' })) {
                $L.Add(('Adapter {0}: {1}' -f $N.Name, $N.Status))
            }
            $L.Add('')
            $L.Add('Next: reconnect to the network. If it fails, forget the network and enter the password again.')
        }

        default { return New-OpResult $false ('Unknown fix: ' + $Id) }
    }

    New-OpResult $Ok ([string]$A.Name + ' finished.') ($L -join "`r`n")
}

# ---- 5.11 Device report (HTML) ----

function Invoke-WorkerDeviceReport {
    param($A, $Sink)

    function Enc { param($V) [System.Net.WebUtility]::HtmlEncode([string]$V) }

    $Findings = New-Object System.Collections.Generic.List[object]
    function AddFinding { param([string]$Level, [string]$Text) $Findings.Add([pscustomobject]@{ Level = $Level; Text = $Text }) }

    Write-Sink $Sink '  > Reading system information...'
    $OS = $null; $CS = $null; $Bios = $null; $Cpu = $null
    try { $OS   = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop } catch { }
    try { $CS   = Get-CimInstance Win32_ComputerSystem  -ErrorAction Stop } catch { }
    try { $Bios = Get-CimInstance Win32_BIOS            -ErrorAction Stop | Select-Object -First 1 } catch { }
    try { $Cpu  = Get-CimInstance Win32_Processor       -ErrorAction Stop | Select-Object -First 1 } catch { }

    $System = New-Object System.Collections.Generic.List[object]
    function AddRow { param($List, [string]$K, $V) $List.Add([pscustomobject]@{ K = $K; V = [string]$V }) }

    AddRow $System 'Computer name' $env:COMPUTERNAME
    if ($CS)   { AddRow $System 'Manufacturer / model' ('{0} {1}' -f $CS.Manufacturer, $CS.Model); AddRow $System 'Signed-in user' $CS.UserName; AddRow $System 'Domain / workgroup' $CS.Domain }
    if ($Bios) { AddRow $System 'Serial number' $Bios.SerialNumber }
    if ($OS)   {
        AddRow $System 'Windows' ('{0} (build {1})' -f $OS.Caption, $OS.BuildNumber)
        $Up = (Get-Date) - $OS.LastBootUpTime
        AddRow $System 'Uptime' ('{0} day(s) {1} h' -f $Up.Days, $Up.Hours)
        $UsedPct = [int][math]::Round((1 - ($OS.FreePhysicalMemory / $OS.TotalVisibleMemorySize)) * 100)
        AddRow $System 'Memory' ('{0} GB total, {1}% in use' -f [math]::Round($OS.TotalVisibleMemorySize / 1MB, 1), $UsedPct)
        if ($Up.Days -ge 14) { AddFinding 'warn' ('The PC has not been restarted for {0} days.' -f $Up.Days) }
        if ($UsedPct -ge 90) { AddFinding 'warn' ('Memory usage is high ({0}%).' -f $UsedPct) }
    }
    if ($Cpu)  { AddRow $System 'Processor' ('{0} ({1} cores)' -f $Cpu.Name.Trim(), $Cpu.NumberOfCores) }

    try {
        $Lic = Get-CimInstance SoftwareLicensingProduct -Filter "PartialProductKey IS NOT NULL AND Name LIKE 'Windows%'" -ErrorAction Stop | Select-Object -First 1
        if ($Lic) {
            $LicText = 'Not licensed'; if ($Lic.LicenseStatus -eq 1) { $LicText = 'Licensed' }
            AddRow $System 'Windows license' $LicText
            if ($Lic.LicenseStatus -ne 1) { AddFinding 'warn' 'Windows is not activated.' }
        }
    } catch { }

    $Reboot = $false
    foreach ($Key in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending')) {
        if (Test-Path -LiteralPath $Key) { $Reboot = $true }
    }
    AddRow $System 'Restart pending' $(if ($Reboot) { 'Yes' } else { 'No' })
    if ($Reboot) { AddFinding 'warn' 'A restart is pending (updates or installs need a reboot).' }

    Write-Sink $Sink '  > Checking disks and battery...'
    $Disks = New-Object System.Collections.Generic.List[object]
    foreach ($D in @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue)) {
        if (-not $D.Size) { continue }
        $FreePct = [int][math]::Round(($D.FreeSpace / $D.Size) * 100)
        $Disks.Add([pscustomobject]@{ K = $D.DeviceID; V = ('{0} GB free of {1} GB ({2}% free)' -f [math]::Round($D.FreeSpace / 1GB, 1), [math]::Round($D.Size / 1GB, 1), $FreePct) })
        if ($FreePct -lt 10) { AddFinding 'bad' ('Disk {0} is almost full ({1}% free).' -f $D.DeviceID, $FreePct) }
        elseif ($FreePct -lt 20) { AddFinding 'warn' ('Disk {0} is getting full ({1}% free).' -f $D.DeviceID, $FreePct) }
    }
    try {
        foreach ($P in @(Get-PhysicalDisk -ErrorAction Stop)) {
            $Disks.Add([pscustomobject]@{ K = ('Drive: ' + $P.FriendlyName); V = ('{0}, {1} GB, health: {2}' -f $P.MediaType, [math]::Round($P.Size / 1GB, 0), $P.HealthStatus) })
            if ([string]$P.HealthStatus -ne 'Healthy') { AddFinding 'bad' ('Drive {0} reports health status {1}.' -f $P.FriendlyName, $P.HealthStatus) }
        }
    } catch { }

    $Battery = New-Object System.Collections.Generic.List[object]
    try {
        $B = Get-CimInstance Win32_Battery -ErrorAction Stop | Select-Object -First 1
        if ($B) {
            AddRow $Battery 'Charge' ('{0}%' -f $B.EstimatedChargeRemaining)
            try {
                $Full   = (Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity -ErrorAction Stop | Select-Object -First 1).FullChargedCapacity
                $Design = (Get-CimInstance -Namespace root\wmi -ClassName BatteryStaticData -ErrorAction Stop | Select-Object -First 1).DesignedCapacity
                if ($Full -and $Design) {
                    $Health = [int][math]::Round(($Full / $Design) * 100)
                    AddRow $Battery 'Battery health' ('{0}% of design capacity' -f $Health)
                    if ($Health -lt 60) { AddFinding 'warn' ('Battery health is low ({0}% of design capacity).' -f $Health) }
                }
            } catch { }
        }
    } catch { }

    Write-Sink $Sink '  > Checking security...'
    $Security = New-Object System.Collections.Generic.List[object]
    try {
        $M = Get-MpComputerStatus -ErrorAction Stop
        AddRow $Security 'Antivirus (Defender)' $(if ($M.AntivirusEnabled) { 'Enabled' } else { 'DISABLED' })
        AddRow $Security 'Real-time protection' $(if ($M.RealTimeProtectionEnabled) { 'On' } else { 'OFF' })
        $Age = [int]((Get-Date) - $M.AntivirusSignatureLastUpdated).TotalDays
        AddRow $Security 'Virus definitions' ('{0} (updated {1} day(s) ago)' -f $M.AntivirusSignatureVersion, $Age)
        if (-not $M.AntivirusEnabled -or -not $M.RealTimeProtectionEnabled) { AddFinding 'bad' 'Windows Defender protection is turned off.' }
        if ($Age -gt 7) { AddFinding 'warn' ('Virus definitions are {0} days old.' -f $Age) }
    } catch { AddRow $Security 'Antivirus (Defender)' 'Not available (another antivirus may be installed)' }
    try {
        foreach ($Pr in @(Get-NetFirewallProfile -ErrorAction Stop)) {
            AddRow $Security ('Firewall: ' + $Pr.Name) $(if ($Pr.Enabled) { 'On' } else { 'OFF' })
            if (-not $Pr.Enabled) { AddFinding 'warn' ('Windows Firewall is off for the {0} profile.' -f $Pr.Name) }
        }
    } catch { }
    try {
        $BL = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop
        AddRow $Security 'BitLocker (system drive)' ([string]$BL.ProtectionStatus)
    } catch { }

    Write-Sink $Sink '  > Reading updates, network and printers...'
    $Updates = New-Object System.Collections.Generic.List[object]
    try {
        foreach ($H in @(Get-HotFix -ErrorAction Stop | Sort-Object InstalledOn -Descending | Select-Object -First 5)) {
            $When = ''; if ($H.InstalledOn) { $When = ([datetime]$H.InstalledOn).ToString('yyyy-MM-dd') }
            AddRow $Updates $H.HotFixID ($When + '  ' + $H.Description)
        }
        $Last = Get-HotFix -ErrorAction Stop | Where-Object { $_.InstalledOn } | Sort-Object InstalledOn -Descending | Select-Object -First 1
        if ($Last -and ((Get-Date) - [datetime]$Last.InstalledOn).TotalDays -gt 90) { AddFinding 'warn' 'No Windows update has been installed for more than 90 days.' }
    } catch { }

    $Net = New-Object System.Collections.Generic.List[object]
    foreach ($C in @(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object { $_.IPv4Address -and $_.NetAdapter.Status -eq 'Up' })) {
        $Gw = ''; if ($C.IPv4DefaultGateway) { $Gw = [string]$C.IPv4DefaultGateway.NextHop }
        AddRow $Net $C.InterfaceAlias ('IP {0} | gateway {1} | DNS {2}' -f [string]$C.IPv4Address.IPAddress, $Gw, (@($C.DnsServer.ServerAddresses) -join ', '))
    }

    $Printers = New-Object System.Collections.Generic.List[object]
    foreach ($P in @(Get-Printer -ErrorAction SilentlyContinue)) { AddRow $Printers $P.Name ('{0} | port {1} | {2}' -f $P.DriverName, $P.PortName, $P.PrinterStatus) }

    $StartupCount = @(Get-CimInstance Win32_StartupCommand -ErrorAction SilentlyContinue).Count
    AddRow $System 'Startup programs' $StartupCount
    if ($StartupCount -gt 20) { AddFinding 'warn' ('{0} programs start with Windows (it may slow the boot).' -f $StartupCount) }

    $Bad  = @($Findings | Where-Object { $_.Level -eq 'bad' }).Count
    $Warn = @($Findings | Where-Object { $_.Level -eq 'warn' }).Count
    $Verdict = 'Healthy'; $VClass = 'ok'
    if ($Bad -gt 0) { $Verdict = 'Needs attention'; $VClass = 'bad' } elseif ($Warn -gt 0) { $Verdict = 'Minor issues'; $VClass = 'warn' }

    function Section {
        param([string]$Title, $List)
        if ($List.Count -eq 0) { return '' }
        $S = "<h2>$(Enc $Title)</h2><table>"
        foreach ($R in $List) { $S += "<tr><th>$(Enc $R.K)</th><td>$(Enc $R.V)</td></tr>" }
        return $S + '</table>'
    }

    $FindHtml = ''
    if ($Findings.Count -eq 0) { $FindHtml = '<p class="ok-line">No problems were found.</p>' }
    else { foreach ($F in $Findings) { $FindHtml += "<div class=""find $($F.Level)"">$(Enc $F.Text)</div>" } }

    $Logo = ''
    if ($A.LogoB64) { $Logo = '<img class="logo" src="data:image/png;base64,' + [string]$A.LogoB64 + '" alt="">' }
    $Client = ''; if ($A.Client) { $Client = '<div>Client: <b>' + (Enc $A.Client) + '</b></div>' }
    $Tech   = ''; if ($A.Tech)   { $Tech   = '<div>Technician: <b>' + (Enc $A.Tech) + '</b></div>' }

    $Html = @"
<!DOCTYPE html>
<html><head><meta charset="utf-8"><title>Device report - $(Enc $env:COMPUTERNAME)</title>
<style>
body{font-family:Segoe UI,Arial,sans-serif;color:#1f2933;max-width:860px;margin:24px auto;padding:0 18px}
.head{display:flex;align-items:center;gap:16px;border-bottom:3px solid #1877C9;padding-bottom:12px}
.logo{width:72px;height:72px;border-radius:50%}
h1{margin:0;font-size:22px} .sub{color:#5b6672;font-size:13px}
h2{font-size:15px;color:#1877C9;margin:22px 0 6px;border-bottom:1px solid #dde3ea;padding-bottom:3px}
table{width:100%;border-collapse:collapse;font-size:13px} th{width:34%;text-align:left;font-weight:600;color:#4a5560;padding:5px 8px;border-bottom:1px solid #eef1f4;vertical-align:top} td{padding:5px 8px;border-bottom:1px solid #eef1f4}
.verdict{display:inline-block;padding:4px 14px;border-radius:14px;color:#fff;font-weight:700;margin-top:6px}
.verdict.ok{background:#2f9e5b}.verdict.warn{background:#d98a14}.verdict.bad{background:#cc3b3b}
.find{padding:7px 10px;margin:4px 0;border-radius:4px;font-size:13px;border-left:4px solid}
.find.warn{background:#fff6e5;border-color:#d98a14}.find.bad{background:#fdeaea;border-color:#cc3b3b}.ok-line{color:#2f9e5b;font-weight:600}
.foot{margin-top:28px;color:#8a949e;font-size:11px;border-top:1px solid #dde3ea;padding-top:8px}
@media print{body{margin:0}}
</style></head><body>
<div class="head">$Logo<div><h1>Device Health Report</h1>
<div class="sub">$(Enc $env:COMPUTERNAME) &middot; $((Get-Date).ToString('yyyy-MM-dd HH:mm'))</div>
<div class="sub">$Client$Tech</div></div></div>
<p>Overall status: <span class="verdict $VClass">$Verdict</span></p>
<h2>Findings</h2>$FindHtml
$(Section 'System' $System)
$(Section 'Storage' $Disks)
$(Section 'Battery' $Battery)
$(Section 'Security' $Security)
$(Section 'Recent Windows updates' $Updates)
$(Section 'Network' $Net)
$(Section 'Printers' $Printers)
<div class="foot">Generated by IT Help Desk Pro &middot; Eng.Yousef Ahmed</div>
</body></html>
"@

    [System.IO.File]::WriteAllText([string]$A.Path, $Html, (New-Object System.Text.UTF8Encoding($true)))

    New-OpResult $true ('Report saved: ' + [string]$A.Path) ('Status: {0}  ({1} problem(s), {2} warning(s))' -f $Verdict, $Bad, $Warn) $A.Path
}


# ---- 5.12 Network scanner ----

function Invoke-WorkerNetScan {
    param($A, $Sink)

    $Base = [string]$A.Base
    if ($Base -notmatch '^\d{1,3}\.\d{1,3}\.\d{1,3}$') { return New-OpResult $false 'Invalid network range.' }

    Write-Sink $Sink ('  > Pinging {0}.1 - {0}.254 ...' -f $Base)

    $Items = New-Object System.Collections.Generic.List[object]
    foreach ($N in 1..254) {
        $Ip = '{0}.{1}' -f $Base, $N
        $Ping = New-Object System.Net.NetworkInformation.Ping
        $Items.Add([pscustomobject]@{ Ip = $Ip; N = $N; Ping = $Ping; Task = $Ping.SendPingAsync($Ip, 900) })
    }

    try { [void][System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($Items | ForEach-Object { $_.Task }), 20000) } catch { }

    $Alive = New-Object System.Collections.Generic.List[object]
    foreach ($I in $Items) {
        try {
            if ($I.Task.Status -eq 'RanToCompletion' -and $I.Task.Result.Status -eq 'Success') {
                $Alive.Add([pscustomobject]@{ Ip = $I.Ip; N = $I.N; Ms = [int]$I.Task.Result.RoundtripTime; Name = ''; Mac = '' })
            }
        } catch { }
        try { $I.Ping.Dispose() } catch { }
    }

    Write-Sink $Sink ('  > {0} device(s) answered. Reading names and MAC addresses...' -f $Alive.Count)

    $Dns = New-Object System.Collections.Generic.List[object]
    foreach ($D in $Alive) { $Dns.Add([pscustomobject]@{ D = $D; Task = [System.Net.Dns]::GetHostEntryAsync($D.Ip) }) }
    if ($Dns.Count -gt 0) { try { [void][System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($Dns | ForEach-Object { $_.Task }), 8000) } catch { } }
    foreach ($X in $Dns) {
        try { if ($X.Task.Status -eq 'RanToCompletion') { $X.D.Name = [string]$X.Task.Result.HostName } } catch { }
    }

    $Arp = @{}
    try {
        foreach ($Line in @((& arp.exe -a 2>&1) | Out-String).Split("`n")) {
            $M = [regex]::Match($Line, '^\s*(\d+\.\d+\.\d+\.\d+)\s+([0-9a-fA-F]{2}(-[0-9a-fA-F]{2}){5})\s')
            if ($M.Success) { $Arp[$M.Groups[1].Value] = $M.Groups[2].Value.ToUpper() }
        }
    } catch { }

    $Mine = @()
    try { $Mine = @([System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() | ForEach-Object { $_.GetIPProperties().UnicastAddresses } | ForEach-Object { $_.Address.ToString() }) } catch { }

    $L = New-Object System.Collections.Generic.List[string]
    $L.Add(('{0,-16} {1,-30} {2,-18} {3}' -f 'IP address', 'Name', 'MAC address', 'Ping'))
    $L.Add('-' * 78)
    foreach ($D in @($Alive | Sort-Object N)) {
        $Mac = ''; if ($Arp.ContainsKey($D.Ip)) { $Mac = $Arp[$D.Ip] }
        $Name = [string]$D.Name; if ($Name.Length -gt 29) { $Name = $Name.Substring(0, 29) }
        $Me = ''; if ($Mine -contains $D.Ip) { $Me = '  (this PC)' }
        $L.Add(('{0,-16} {1,-30} {2,-18} {3} ms{4}' -f $D.Ip, $Name, $Mac, $D.Ms, $Me))
    }

    New-OpResult $true ('Network scan finished: {0} device(s) found in {1}.0/24' -f $Alive.Count, $Base) ($L -join "`r`n")
}

function Invoke-WorkerPortCheck {
    param($A, $Sink)

    $HostName = ([string]$A.Host).Trim()
    if ($HostName -notmatch '^[A-Za-z0-9\.\-]{1,100}$') { return New-OpResult $false 'Invalid host name.' }

    $Ports = New-Object System.Collections.Generic.List[int]
    foreach ($P in ([string]$A.Ports -split '[,\s]+')) {
        if ($P -match '^\d{1,5}$' -and [int]$P -ge 1 -and [int]$P -le 65535) { $Ports.Add([int]$P) }
    }
    if ($Ports.Count -eq 0) { return New-OpResult $false 'Enter at least one valid port (1-65535), separated by commas.' }
    if ($Ports.Count -gt 40) { return New-OpResult $false 'Maximum 40 ports at a time.' }

    $Known = @{ 21 = 'FTP'; 22 = 'SSH'; 23 = 'Telnet'; 25 = 'SMTP'; 53 = 'DNS'; 80 = 'HTTP'; 110 = 'POP3'; 135 = 'RPC'; 139 = 'NetBIOS'; 143 = 'IMAP'; 443 = 'HTTPS'; 445 = 'SMB'; 1433 = 'SQL Server'; 3306 = 'MySQL'; 3389 = 'Remote Desktop'; 5900 = 'VNC'; 8080 = 'HTTP-alt'; 9100 = 'Printer (RAW)'; 631 = 'Printer (IPP)' }

    $Jobs = New-Object System.Collections.Generic.List[object]
    foreach ($Port in $Ports) {
        $Client = New-Object System.Net.Sockets.TcpClient
        $Jobs.Add([pscustomobject]@{ Port = $Port; Client = $Client; Task = $Client.ConnectAsync($HostName, $Port) })
    }

    try { [void][System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($Jobs | ForEach-Object { $_.Task }), 3000) } catch { }

    $L = New-Object System.Collections.Generic.List[string]
    $Open = 0
    foreach ($J in $Jobs) {
        $State = 'closed / filtered'
        if ($J.Task.Status -eq 'RanToCompletion' -and $J.Client.Connected) { $State = 'OPEN'; $Open++ }
        $Svc = ''; if ($Known.ContainsKey($J.Port)) { $Svc = $Known[$J.Port] }
        $L.Add(('{0,-7} {1,-18} {2}' -f $J.Port, $Svc, $State))
        try { $J.Client.Close() } catch { }
    }

    New-OpResult $true ('Port check on {0}: {1} open of {2}' -f $HostName, $Open, $Jobs.Count) ($L -join "`r`n")
}

function Invoke-WorkerSpeedTest {
    param($A, $Sink)

    try { [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12 } catch { }

    $L = New-Object System.Collections.Generic.List[string]

    Write-Sink $Sink '  > Measuring latency...'
    try {
        $Times = @()
        foreach ($N in 1..4) {
            $R = (New-Object System.Net.NetworkInformation.Ping).Send('1.1.1.1', 1500)
            if ($R.Status -eq 'Success') { $Times += [int]$R.RoundtripTime }
        }
        if ($Times.Count -gt 0) { $L.Add(('Latency to 1.1.1.1: {0} ms (best of {1})' -f ($Times | Measure-Object -Minimum).Minimum, $Times.Count)) }
        else { $L.Add('Latency to 1.1.1.1: no answer') }
    } catch { $L.Add('Latency test failed.') }

    Write-Sink $Sink '  > Downloading a 25 MB test file...'
    $Mbps = 0
    try {
        $Bytes = 25000000
        $Watch = [System.Diagnostics.Stopwatch]::StartNew()
        $Client = New-Object System.Net.WebClient
        $Data = $Client.DownloadData('https://speed.cloudflare.com/__down?bytes=' + $Bytes)
        $Watch.Stop()
        $Mbps = [math]::Round((($Data.Length * 8) / 1MB) / $Watch.Elapsed.TotalSeconds, 1)
        $L.Add(('Download speed: {0} Mbps ({1} MB in {2} s)' -f $Mbps, [math]::Round($Data.Length / 1MB, 1), [math]::Round($Watch.Elapsed.TotalSeconds, 1)))
    }
    catch { $L.Add('Download test failed: ' + $_.Exception.Message); return New-OpResult $false 'Speed test failed (check the internet connection).' ($L -join "`r`n") }

    New-OpResult $true ('Speed test: about {0} Mbps download' -f $Mbps) ($L -join "`r`n")
}

# ---- 5.13 Hardware and drivers ----

function Invoke-WorkerHardware {
    param($A, $Sink)

    $Task = [string]$A.Task
    $L = New-Object System.Collections.Generic.List[string]

    switch ($Task) {

        'problems' {
            $Codes = @{ 1 = 'not configured correctly'; 10 = 'cannot start'; 12 = 'resource conflict'; 14 = 'needs a restart'; 18 = 'reinstall the drivers'; 22 = 'disabled'; 24 = 'not present / not working'; 28 = 'drivers not installed'; 31 = 'not working properly'; 37 = 'driver returned an error'; 39 = 'driver corrupted or missing'; 43 = 'stopped by Windows (reported a problem)'; 45 = 'not connected' }
            $Bad = @(Get-CimInstance Win32_PnPEntity -Filter 'ConfigManagerErrorCode <> 0' -ErrorAction Stop)
            if ($Bad.Count -eq 0) { return New-OpResult $true 'No device problems were found.' 'Device Manager shows no devices with errors.' }
            foreach ($D in $Bad) {
                $Why = 'error'; if ($Codes.ContainsKey([int]$D.ConfigManagerErrorCode)) { $Why = $Codes[[int]$D.ConfigManagerErrorCode] }
                $L.Add(('{0}  [code {1}: {2}]' -f $D.Name, $D.ConfigManagerErrorCode, $Why))
            }
            return New-OpResult $true ('{0} device(s) have problems.' -f $Bad.Count) ($L -join "`r`n")
        }

        'driverbackup' {
            $Path = [string]$A.Path
            Write-Sink $Sink '  > Exporting all third-party drivers (this can take several minutes)...'
            [void](New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop)
            [void](Export-WindowsDriver -Online -Destination $Path -ErrorAction Stop)
            $Count = @(Get-ChildItem -LiteralPath $Path -Directory -ErrorAction SilentlyContinue).Count
            return New-OpResult $true ('Drivers backed up: {0} driver package(s)' -f $Count) ('Saved to: ' + $Path) $Path
        }

        'battery' {
            $Path = [string]$A.Path
            $R = Invoke-ExternalTool -FilePath (Join-Path $env:SystemRoot 'System32\powercfg.exe') -Arguments ('/batteryreport /duration 14 /output "{0}"' -f $Path) -Sink $Sink
            if ($R.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $Path)) { return New-OpResult $false 'No battery report (this PC may have no battery).' ([string]$R.Output) }
            return New-OpResult $true 'Battery report created.' $Path $Path
        }

        'software' {
            $Keys = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*')
            $Apps = foreach ($K in $Keys) {
                foreach ($I in @(Get-ItemProperty -Path $K -ErrorAction SilentlyContinue)) {
                    if ($I.DisplayName -and -not $I.SystemComponent) {
                        [pscustomobject]@{ Name = [string]$I.DisplayName; Version = [string]$I.DisplayVersion; Publisher = [string]$I.Publisher; InstallDate = [string]$I.InstallDate }
                    }
                }
            }
            $Apps = @($Apps | Sort-Object Name, Version -Unique)
            $Apps | Export-Csv -LiteralPath ([string]$A.Path) -NoTypeInformation -Encoding UTF8
            foreach ($P in $Apps) { $L.Add(('{0}  |  {1}  |  {2}' -f $P.Name, $P.Version, $P.Publisher)) }
            return New-OpResult $true ('{0} installed program(s). CSV: {1}' -f $Apps.Count, [string]$A.Path) ($L -join "`r`n") ([string]$A.Path)
        }

        'errors' {
            $Since = (Get-Date).AddDays(-2)
            $Events = @()
            try { $Events = @(Get-WinEvent -FilterHashtable @{ LogName = @('System', 'Application'); Level = @(1, 2); StartTime = $Since } -MaxEvents 40 -ErrorAction Stop) } catch { }
            $L.Add(('Critical / error events in the last 2 days: {0}{1}' -f $Events.Count, $(if ($Events.Count -ge 40) { ' (showing the latest 40)' } else { '' })))
            foreach ($E in $Events) {
                $Msg = ([string]$E.Message -replace '\s+', ' ')
                if ($Msg.Length -gt 110) { $Msg = $Msg.Substring(0, 107) + '...' }
                $L.Add(('{0}  {1,-6} {2}: {3}' -f $E.TimeCreated.ToString('MM-dd HH:mm'), $E.Id, $E.ProviderName, $Msg))
            }

            $L.Add('')
            $Crash = @()
            try { $Crash = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 41, 1001, 6008 } -MaxEvents 8 -ErrorAction Stop) } catch { }
            $L.Add('Crashes / unexpected shutdowns (latest 8):')
            if ($Crash.Count -eq 0) { $L.Add('  none found') }
            foreach ($C in $Crash) { $L.Add(('  {0}  event {1} ({2})' -f $C.TimeCreated.ToString('yyyy-MM-dd HH:mm'), $C.Id, $C.ProviderName)) }

            return New-OpResult $true 'Recent system errors.' ($L -join "`r`n")
        }

        default { return New-OpResult $false ('Unknown task: ' + $Task) }
    }
}


# ---- 5.14 Program updates (from a shared folder) ----

function Invoke-WorkerUpdate {
    param($A, $Sink)

    $Folder = [string]$A.Folder
    if ([string]::IsNullOrWhiteSpace($Folder)) { return New-OpResult $false 'No update folder is set.' }

    switch ([string]$A.Task) {

        'check' {
            $VerFile = Join-Path $Folder 'version.txt'
            if (-not (Test-Path -LiteralPath $VerFile)) { return New-OpResult $false ('version.txt was not found in: ' + $Folder) }

            $Remote = ([System.IO.File]::ReadAllText($VerFile)).Trim()
            if ($Remote -notmatch '^\d+(\.\d+){1,3}$') { return New-OpResult $false ('version.txt does not contain a version number: ' + $Remote) }

            $Notes = ''
            $NotesFile = Join-Path $Folder 'notes.txt'
            if (Test-Path -LiteralPath $NotesFile) { try { $Notes = ([System.IO.File]::ReadAllText($NotesFile)).Trim() } catch { } }

            return New-OpResult $true ('Version on the update folder: ' + $Remote) $Notes $Remote
        }

        'download' {
            $Source = Join-Path $Folder ([string]$A.File)
            if (-not (Test-Path -LiteralPath $Source)) { return New-OpResult $false ('Update file not found: ' + $Source) }

            $Size = (Get-Item -LiteralPath $Source).Length
            if ($Size -lt 100KB) { return New-OpResult $false 'The update file looks too small to be valid.' }

            Write-Sink $Sink ('  > Copying the update ({0} MB)...' -f [math]::Round($Size / 1MB, 1))
            Copy-Item -LiteralPath $Source -Destination ([string]$A.Dest) -Force -ErrorAction Stop

            if ((Get-Item -LiteralPath ([string]$A.Dest)).Length -ne $Size) { return New-OpResult $false 'The copied file is not complete. Try again.' }

            return New-OpResult $true 'Update downloaded.' '' ([string]$A.Dest)
        }

        default { return New-OpResult $false 'Unknown update task.' }
    }
}

# ---- 5.15 Remote computers ----

function Invoke-WorkerRemote {
    param($A, $Sink)

    $Computer = ([string]$A.Computer).Trim()
    if ($Computer -notmatch '^[A-Za-z0-9\.\-]{1,253}$') { return New-OpResult $false 'Enter a valid computer name or IP address.' }

    $Task = [string]$A.Task
    $L = New-Object System.Collections.Generic.List[string]

    switch ($Task) {

        'test' {
            $Up = $false
            try { $Up = [bool](Test-Connection -ComputerName $Computer -Count 2 -Quiet -ErrorAction Stop) } catch { }
            $L.Add('Ping: ' + $(if ($Up) { 'answers' } else { 'no answer (the PC may be off or blocks ping)' }))

            foreach ($Item in @(@(5985, 'WinRM (remote PowerShell)'), @(445, 'File sharing (C$)'), @(3389, 'Remote Desktop'))) {
                $Client = New-Object System.Net.Sockets.TcpClient
                $State = 'closed / blocked'
                try {
                    $T = $Client.ConnectAsync($Computer, [int]$Item[0])
                    if ($T.Wait(2000) -and $Client.Connected) { $State = 'OPEN' }
                } catch { }
                try { $Client.Close() } catch { }
                $L.Add(('Port {0,-5} {1,-28} {2}' -f $Item[0], $Item[1], $State))
            }
            return New-OpResult $true ('Connection test for ' + $Computer) ($L -join "`r`n")
        }

        'info' {
            $Data = Invoke-Command -ComputerName $Computer -ErrorAction Stop -ScriptBlock {
                $OS = Get-CimInstance Win32_OperatingSystem
                $CS = Get-CimInstance Win32_ComputerSystem
                $Disk = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'"
                $Ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notmatch '^(127|169\.254)\.' } | ForEach-Object { $_.IPAddress })
                [pscustomobject]@{
                    Name = $env:COMPUTERNAME; Windows = $OS.Caption; Build = $OS.BuildNumber
                    Model = ('{0} {1}' -f $CS.Manufacturer, $CS.Model); User = $CS.UserName
                    UptimeDays = [math]::Round(((Get-Date) - $OS.LastBootUpTime).TotalDays, 1)
                    RamGB = [math]::Round($CS.TotalPhysicalMemory / 1GB, 1)
                    RamFreeGB = [math]::Round($OS.FreePhysicalMemory / 1MB, 1)
                    DiskFreeGB = [math]::Round($Disk.FreeSpace / 1GB, 1); DiskGB = [math]::Round($Disk.Size / 1GB, 1)
                    IP = ($Ips -join ', ')
                }
            }
            $L.Add('Computer   : ' + $Data.Name)
            $L.Add('Windows    : ' + $Data.Windows + ' (build ' + $Data.Build + ')')
            $L.Add('Model      : ' + $Data.Model)
            $L.Add('Signed in  : ' + $Data.User)
            $L.Add('Uptime     : ' + $Data.UptimeDays + ' day(s)')
            $L.Add('Memory     : ' + $Data.RamFreeGB + ' GB free of ' + $Data.RamGB + ' GB')
            $L.Add('Disk C:    : ' + $Data.DiskFreeGB + ' GB free of ' + $Data.DiskGB + ' GB')
            $L.Add('IP address : ' + $Data.IP)
            return New-OpResult $true ('System information from ' + $Computer) ($L -join "`r`n")
        }

        'users' {
            $Text = Invoke-Command -ComputerName $Computer -ErrorAction Stop -ScriptBlock { (& quser.exe 2>&1 | Out-String) }
            if ([string]::IsNullOrWhiteSpace($Text)) { $Text = 'No signed-in users.' }
            return New-OpResult $true ('Signed-in users on ' + $Computer) ([string]$Text).Trim()
        }

        'gpupdate' {
            $Text = Invoke-Command -ComputerName $Computer -ErrorAction Stop -ScriptBlock { (& gpupdate.exe /force 2>&1 | Out-String) }
            return New-OpResult $true ('Group policy update on ' + $Computer) ([string]$Text).Trim()
        }

        'command' {
            $Code = [string]$A.Code
            if ([string]::IsNullOrWhiteSpace($Code)) { return New-OpResult $false 'Write the PowerShell command first.' }
            $Block = [scriptblock]::Create($Code)
            $Text = Invoke-Command -ComputerName $Computer -ScriptBlock $Block -ErrorAction Stop | Out-String
            if ([string]::IsNullOrWhiteSpace($Text)) { $Text = '(the command produced no output)' }
            return New-OpResult $true ('Command finished on ' + $Computer) ([string]$Text).Trim()
        }

        'restart' {
            $R = Invoke-ExternalTool -FilePath (Join-Path $env:SystemRoot 'System32\shutdown.exe') -Arguments ('/m \\{0} /r /t 30 /c "Restart requested by IT support"' -f $Computer) -Sink $Sink
            return New-OpResult ($R.ExitCode -eq 0) ('Restart of {0} in 30 seconds (exit code {1}). Use Cancel Shutdown to stop it.' -f $Computer, $R.ExitCode) ([string]$R.Output)
        }

        'shutdown' {
            $R = Invoke-ExternalTool -FilePath (Join-Path $env:SystemRoot 'System32\shutdown.exe') -Arguments ('/m \\{0} /s /t 30 /c "Shutdown requested by IT support"' -f $Computer) -Sink $Sink
            return New-OpResult ($R.ExitCode -eq 0) ('Shutdown of {0} in 30 seconds (exit code {1}). Use Cancel Shutdown to stop it.' -f $Computer, $R.ExitCode) ([string]$R.Output)
        }

        'abort' {
            $R = Invoke-ExternalTool -FilePath (Join-Path $env:SystemRoot 'System32\shutdown.exe') -Arguments ('/a /m \\{0}' -f $Computer) -Sink $Sink
            return New-OpResult ($R.ExitCode -eq 0) ('Cancel shutdown on {0} (exit code {1}).' -f $Computer, $R.ExitCode) ([string]$R.Output)
        }

        'trust' {
            $Current = [string](Get-Item -Path WSMan:\localhost\Client\TrustedHosts -ErrorAction Stop).Value
            if (($Current -split ',') -contains $Computer -or $Current -eq '*') { return New-OpResult $true ($Computer + ' is already trusted.') }
            Set-Item -Path WSMan:\localhost\Client\TrustedHosts -Value $Computer -Concatenate -Force -ErrorAction Stop
            return New-OpResult $true ($Computer + ' was added to TrustedHosts (needed for PCs that are not in the same domain).')
        }

        default { return New-OpResult $false ('Unknown task: ' + $Task) }
    }
}

function Invoke-WorkerEnableRemoting {
    param($A, $Sink)

    Write-Sink $Sink '  > Enabling PowerShell remoting on this PC...'
    Enable-PSRemoting -Force -SkipNetworkProfileCheck -ErrorAction Stop | Out-Null
    New-OpResult $true 'PowerShell remoting is enabled on this PC.' 'This PC can now be managed remotely by an administrator account.'
}

# ==========================================================
# 6. UI STATE AND MESSAGE HELPERS
# ==========================================================

$script:Window     = $null
$script:UI         = @{}
$script:Pages      = @{}
$script:NavButtons = @{}
$script:PageLoaded = @{}
$script:ForceExit  = $false

$script:OutputBoxes = @('txtNetworkOutput', 'txtMaintOutput', 'txtSecurityOutput', 'txtPrinterOutput', 'txtAdOutput', 'txtTweaksOutput', 'txtCmdOutput', 'txtOptOutput', 'txtAppOutput', 'txtFixOutput', 'txtLogOutput', 'txtScanOutput', 'txtHwOutput', 'txtRemoteOutput', 'txtUpdateOutput')

function Set-Status {
    param(
        [string]$Text,
        [switch]$Busy
    )

    if ($null -ne $script:UI.txtStatus) { $script:UI.txtStatus.Text = $Text }

    if ($null -ne $script:UI.progressMain) {
        if ($Busy) { $script:UI.progressMain.Visibility = [System.Windows.Visibility]::Visible }
        else       { $script:UI.progressMain.Visibility = [System.Windows.Visibility]::Collapsed }
    }
}

function Add-Output {
    param(
        [string]$Box,
        [string]$Text,
        [switch]$Plain
    )

    $Control = $script:UI[$Box]
    if ($null -eq $Control) { return }

    # The first message replaces the "results will appear here" placeholder.
    if ($Control.Tag -eq 'placeholder') {
        $Control.Clear()
        $Control.Tag = $null
    }

    if ($Plain) { $Control.AppendText($Text + "`r`n") }
    else        { $Control.AppendText(('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Text) + "`r`n") }

    $Control.ScrollToEnd()
}

function Clear-Output {
    param([string]$Box)

    $Control = $script:UI[$Box]
    if ($null -eq $Control) { return }

    $Control.Clear()
    $Control.Tag = $null
}

function Show-AppMessage {
    param(
        [string]$Text,
        [string]$Title = 'IT Help Desk Pro',
        [string]$Icon = 'Information'
    )

    $Image = [System.Windows.MessageBoxImage]$Icon

    if ($null -ne $script:Window) {
        [void][System.Windows.MessageBox]::Show($script:Window, $Text, $Title, [System.Windows.MessageBoxButton]::OK, $Image)
    }
    else {
        [void][System.Windows.MessageBox]::Show($Text, $Title, [System.Windows.MessageBoxButton]::OK, $Image)
    }
}

function Confirm-AppAction {
    param(
        [string]$Message,
        [string]$Title = 'Confirm',
        [switch]$Force
    )

    if (-not $Force -and -not [bool]$script:Settings.ConfirmActions) { return $true }

    $Answer = [System.Windows.MessageBox]::Show(
        $script:Window, $Message, $Title,
        [System.Windows.MessageBoxButton]::YesNo,
        [System.Windows.MessageBoxImage]::Question
    )

    return ($Answer -eq [System.Windows.MessageBoxResult]::Yes)
}

function Test-AdminOrWarn {
    param([string]$Action)

    if ($script:IsAdmin) { return $true }

    Show-AppMessage ("'{0}' needs Administrator rights.`n`nUse 'Restart as Administrator' at the top of the window." -f $Action) 'Administrator required' 'Warning'
    return $false
}

function Test-HostName {
    param([string]$Name)

    return ($Name -match '^[A-Za-z0-9][A-Za-z0-9\.\-:_]{0,252}$')
}

function Open-PathExternal {
    param([string]$Path)

    try   { Start-Process -FilePath $Path -ErrorAction Stop }
    catch { Show-AppMessage ('Could not open: ' + $Path + "`n" + $_.Exception.Message) 'Open' 'Warning' }
}

function ConvertTo-DataView {
    # DataView binds reliably to WPF DataGrid columns; all values are stored as text.
    param(
        $Rows,
        [string[]]$Columns
    )

    $Table = New-Object System.Data.DataTable

    foreach ($Column in $Columns) { [void]$Table.Columns.Add($Column, [string]) }

    foreach ($Item in @($Rows)) {
        if ($null -eq $Item) { continue }

        $Row = $Table.NewRow()

        foreach ($Column in $Columns) {
            $Value = $null
            if ($Item.PSObject.Properties[$Column]) { $Value = $Item.$Column }
            $Row[$Column] = [string]$Value
        }

        $Table.Rows.Add($Row)
    }

    return , $Table.DefaultView
}

function Get-SelectedRow {
    param([string]$Grid)

    $Selected = $script:UI[$Grid].SelectedItem

    if ($Selected -is [System.Data.DataRowView]) { return $Selected }

    return $null
}

function Select-FolderDialog {
    param([string]$InitialPath)

    $Dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $Dialog.Description = 'Select the application folder'
    $Dialog.ShowNewFolderButton = $false

    if ($InitialPath -and (Test-Path -LiteralPath $InitialPath)) { $Dialog.SelectedPath = $InitialPath }

    try {
        if ($Dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $Dialog.SelectedPath }
        return $null
    }
    finally { $Dialog.Dispose() }
}

function Show-PasswordDialog {
    param(
        [string]$Title,
        [string]$Prompt
    )

    [xml]$DialogXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="420" SizeToContent="Height" ResizeMode="NoResize" ShowInTaskbar="False"
        WindowStartupLocation="CenterOwner">
    <StackPanel Margin="20">
        <TextBlock x:Name="lblPrompt" TextWrapping="Wrap" Margin="0,0,0,12"/>
        <TextBlock Text="New password" Margin="0,0,0,3"/>
        <PasswordBox x:Name="pw1" Height="28" Margin="0,0,0,10"/>
        <TextBlock Text="Confirm password" Margin="0,0,0,3"/>
        <PasswordBox x:Name="pw2" Height="28"/>
        <TextBlock x:Name="lblError" Foreground="#B00020" Margin="0,8,0,0" TextWrapping="Wrap"/>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
            <Button x:Name="btnOk" Content="OK" Width="90" Height="30" Margin="0,0,8,0" IsDefault="True"/>
            <Button x:Name="btnCancel" Content="Cancel" Width="90" Height="30" IsCancel="True"/>
        </StackPanel>
    </StackPanel>
</Window>
'@

    $Dialog = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $DialogXaml))
    $Dialog.Title = $Title
    $Dialog.Owner = $script:Window

    $Label  = $Dialog.FindName('lblPrompt'); $Label.Text = $Prompt
    $Pw1    = $Dialog.FindName('pw1')
    $Pw2    = $Dialog.FindName('pw2')
    $ErrorL = $Dialog.FindName('lblError')
    $Ok     = $Dialog.FindName('btnOk')

    $Ok.Add_Click({
        if ($Pw1.Password.Length -lt 1) { $ErrorL.Text = 'Enter a password.'; return }
        if ($Pw1.Password -ne $Pw2.Password) { $ErrorL.Text = 'The passwords do not match.'; return }
        $Dialog.DialogResult = $true
    }.GetNewClosure())

    $Result = $Dialog.ShowDialog()

    if ($Result -eq $true) { return $Pw1.SecurePassword.Copy() }

    return $null
}

# ==========================================================
# 7. ASYNC OPERATION ENGINE
#     Each operation runs in its own runspace; the UI thread only polls.
# ==========================================================

$script:ActiveOps     = @{}
$script:WorkerPrelude = $null
$script:OpTimer       = $null

function Get-WorkerPrelude {
    if ($null -ne $script:WorkerPrelude) { return $script:WorkerPrelude }

    $Names = New-Object System.Collections.Generic.List[string]

    foreach ($Name in $script:SharedHelperNames) { $Names.Add($Name) }

    foreach ($Command in @(Get-Command -CommandType Function -Name 'Invoke-Worker*' -ErrorAction SilentlyContinue)) {
        $Names.Add($Command.Name)
    }

    $Builder = New-Object System.Text.StringBuilder

    foreach ($Name in $Names) {
        $Command = Get-Command -Name $Name -CommandType Function -ErrorAction Stop
        [void]$Builder.AppendLine("function $Name {")
        [void]$Builder.AppendLine($Command.Definition)
        [void]$Builder.AppendLine('}')
    }

    $script:WorkerPrelude = $Builder.ToString()
    return $script:WorkerPrelude
}

function Start-AppOperation {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Worker,
        [hashtable]$Arguments = @{},
        [scriptblock]$OnOutput = $null,
        [scriptblock]$OnComplete = $null,
        $Context = $null,
        [string[]]$Buttons = @(),
        [string]$Group = '',
        [string]$StatusText = ''
    )

    if ([string]::IsNullOrEmpty($Group)) { $Group = $Name }

    foreach ($Existing in @($script:ActiveOps.Values)) {
        if ($Existing.Group -eq $Group) {
            Set-Status ("'{0}' is still running. Please wait for it to finish." -f $Existing.Name) -Busy
            return $false
        }
    }

    $Runspace = $null
    $Pipeline = $null

    try {
        $Sink = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'

        $Runspace = [runspacefactory]::CreateRunspace()
        $Runspace.ApartmentState = [System.Threading.ApartmentState]::MTA
        $Runspace.ThreadOptions  = [System.Management.Automation.Runspaces.PSThreadOptions]::ReuseThread
        $Runspace.Open()

        $Pipeline = [powershell]::Create()
        $Pipeline.Runspace = $Runspace

        $Code = (Get-WorkerPrelude) + "`r`n" +
            '$ProgressPreference = ''SilentlyContinue''' + "`r`n" +
            ('{0} -A $args[0] -Sink $args[1]' -f $Worker)

        [void]$Pipeline.AddScript($Code)
        [void]$Pipeline.AddArgument($Arguments)
        [void]$Pipeline.AddArgument($Sink)

        $Handle = $Pipeline.BeginInvoke()
    }
    catch {
        if ($null -ne $Pipeline) { $Pipeline.Dispose() }
        if ($null -ne $Runspace) { $Runspace.Dispose() }

        Write-AppLog -Level ERROR -Source 'Engine' -Message ("Could not start '{0}': {1}" -f $Name, $_.Exception.Message)
        Show-AppMessage ("Could not start the task '{0}':`n{1}" -f $Name, $_.Exception.Message) 'IT Help Desk Pro' 'Error'
        return $false
    }

    $script:ActiveOps[$Name] = [pscustomobject]@{
        Name       = $Name
        Group      = $Group
        PS         = $Pipeline
        Runspace   = $Runspace
        Handle     = $Handle
        Sink       = $Sink
        OnOutput   = $OnOutput
        OnComplete = $OnComplete
        Context    = $Context
        Buttons    = $Buttons
        Started    = Get-Date
    }

    foreach ($ButtonName in $Buttons) {
        $Button = $script:UI[$ButtonName]
        if ($null -ne $Button) { $Button.IsEnabled = $false }
    }

    if ([string]::IsNullOrWhiteSpace($StatusText)) { $StatusText = 'Working: ' + $Name }
    Set-Status $StatusText -Busy

    if ($null -ne $script:OpTimer -and -not $script:OpTimer.IsEnabled) { $script:OpTimer.Start() }

    return $true
}

function Receive-OperationOutput {
    param($Operation)

    $Line = $null

    while ($Operation.Sink.TryDequeue([ref]$Line)) {
        if ($null -ne $Operation.OnOutput) {
            try { & $Operation.OnOutput $Line $Operation.Context } catch { }
        }
    }
}

function Update-AppOperations {
    foreach ($Key in @($script:ActiveOps.Keys)) {

        $Operation = $script:ActiveOps[$Key]
        if ($null -eq $Operation) { continue }

        Receive-OperationOutput $Operation

        if ($Operation.Handle.IsCompleted) { Complete-AppOperation $Key }
    }
}

function Complete-AppOperation {
    param([string]$Key)

    $Operation = $script:ActiveOps[$Key]
    if ($null -eq $Operation) { return }

    Receive-OperationOutput $Operation

    $Result = $null

    try {
        $Output = @($Operation.PS.EndInvoke($Operation.Handle))

        if ($Output.Count -gt 0) { $Result = $Output[$Output.Count - 1] }

        if ($null -eq $Result -or -not $Result.PSObject.Properties['Ok']) {
            $Text = ''
            if ($Operation.PS.Streams.Error.Count -gt 0) {
                $Text = (@($Operation.PS.Streams.Error | ForEach-Object { $_.ToString() })) -join ' | '
            }
            if ([string]::IsNullOrWhiteSpace($Text)) { $Text = 'The operation returned no result.' }

            $Result = New-OpResult $false $Text
        }
    }
    catch {
        $Inner = $_.Exception
        while ($Inner.InnerException) { $Inner = $Inner.InnerException }

        $Result = New-OpResult $false $Inner.Message
    }

    try { $Operation.PS.Dispose() } catch { }
    try { $Operation.Runspace.Close(); $Operation.Runspace.Dispose() } catch { }

    [void]$script:ActiveOps.Remove($Key)

    foreach ($ButtonName in $Operation.Buttons) {
        $Button = $script:UI[$ButtonName]
        if ($null -ne $Button) { $Button.IsEnabled = $true }
    }

    if ($script:ActiveOps.Count -eq 0) {
        Set-Status 'Ready'
        if ($null -ne $script:OpTimer) { $script:OpTimer.Stop() }
    }
    else {
        $Names = (@($script:ActiveOps.Keys) | Sort-Object) -join ', '
        Set-Status ('Working: ' + $Names) -Busy
    }

    if ($null -ne $Operation.OnComplete) {
        try { & $Operation.OnComplete $Result $Operation.Context }
        catch {
            Write-AppLog -Level ERROR -Source 'Engine' -Message ("Completion handler of '{0}' failed: {1}" -f $Key, $_.Exception.Message)
        }
    }
}

function Stop-AllOperations {
    foreach ($Key in @($script:ActiveOps.Keys)) {
        $Operation = $script:ActiveOps[$Key]
        try { [void]$Operation.PS.BeginStop($null, $null) } catch { }
    }
}

# ----------------------------------------------------------
# Generic "button -> worker -> text output" task
# ----------------------------------------------------------

$script:TaskOnOutput = {
    param($Line, $Context)

    Add-Output $Context.Box $Line -Plain
}

$script:TaskOnComplete = {
    param($Result, $Context)

    $Tag   = 'FAILED'
    $Level = 'ERROR'
    if ($Result.Ok) { $Tag = 'OK'; $Level = 'INFO' }

    $Message = [string]$Result.Message
    if ([string]::IsNullOrWhiteSpace($Message)) { $Message = '(no message)' }

    Add-Output $Context.Box ('[{0}] {1}: {2}' -f $Tag, $Context.Title, $Message)

    if (-not [string]::IsNullOrWhiteSpace([string]$Result.Text)) {
        Add-Output $Context.Box ([string]$Result.Text) -Plain
    }

    Write-AppLog -Level $Level -Source $Context.Title -Message $Message

    if ($null -ne $Context.After) { & $Context.After $Result $Context.Extra }
}

function Invoke-AppTask {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Worker,
        [Parameter(Mandatory = $true)][string]$Box,
        [Parameter(Mandatory = $true)][string]$Title,
        [hashtable]$Arguments = @{},
        [string[]]$Buttons = @(),
        [string]$Group = '',
        [scriptblock]$After = $null,
        $Extra = $null
    )

    $Context = @{ Box = $Box; Title = $Title; After = $After; Extra = $Extra }

    $Started = Start-AppOperation -Name $Name -Worker $Worker -Arguments $Arguments `
        -OnOutput $script:TaskOnOutput -OnComplete $script:TaskOnComplete -Context $Context `
        -Buttons $Buttons -Group $Group -StatusText ($Title + '...')

    if ($Started) { Add-Output $Box ('{0} started...' -f $Title) }
    else          { Add-Output $Box ('{0} was not started because another task in this area is still running.' -f $Title) }

    return $Started
}

function Request-Restart {
    if (Confirm-AppAction 'A restart is required to finish. Restart the PC now (60 second countdown)?' 'Restart required' -Force) {
        Start-Process -FilePath 'shutdown.exe' -ArgumentList '/r', '/t', '60', '/c', '"IT Help Desk Pro: restart required"' | Out-Null
        Set-Status 'Restarting in 60 seconds. Cancel with:  shutdown /a'
    }
}

$script:AfterRestartPrompt = {
    param($Result, $Extra)

    if ($Result.Ok -and $null -ne $Result.Data -and $Result.Data.RestartNeeded) { Request-Restart }
}

function Restart-AsAdministrator {
    if ($script:ExePath) {
        try {
            Start-Process -FilePath $script:ExePath -Verb RunAs -ErrorAction Stop
            $script:Window.Close()
        }
        catch { Show-AppMessage ('Elevation was cancelled or failed.' + "`
" + $_.Exception.Message) 'Administrator' 'Warning' }
        return
    }

    if ([string]::IsNullOrWhiteSpace($script:SelfPath)) {
        Show-AppMessage 'The script path is unknown. Start PowerShell as Administrator manually and run the script again.' 'Administrator' 'Warning'
        return
    }

    try {
        $HostExe = (Get-Process -Id $PID).Path

        Start-Process -FilePath $HostExe -Verb RunAs -ErrorAction Stop -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden',
            '-File', ('"{0}"' -f $script:SelfPath)
        )

        $script:Window.Close()
    }
    catch {
        Show-AppMessage ('Elevation was cancelled or failed.' + "`n" + $_.Exception.Message) 'Administrator' 'Warning'
    }
}

# ==========================================================
# 8. PAGES (one section per page, in sidebar order)
# ==========================================================

# ---- 8.1 Dashboard and diagnostics ----

$script:DashboardComplete = {
    param($Result, $Context)

    if (-not $Result.Ok -or $null -eq $Result.Data) {
        Set-Status ('Summary scan failed: ' + $Result.Message)
        return
    }

    $Data = $Result.Data

    $script:UI.txtComputer.Text = [string]$Data.Computer
    $script:UI.txtWindows.Text  = [string]$Data.Windows
    $script:UI.txtRAM.Text      = [string]$Data.RAM
    $script:UI.txtSerial.Text   = [string]$Data.Serial
    $script:UI.txtCPU.Text      = [string]$Data.CPU
    $script:UI.txtUptime.Text   = [string]$Data.Uptime
    $script:UI.txtDiskC.Text    = [string]$Data.DiskC
    $script:UI.txtIP.Text       = [string]$Data.IP
}

$script:DiagOnOutput = {
    param($Line, $Context)

    $script:UI.txtDiagnostics.AppendText($Line + "`r`n")
}

$script:DiagComplete = {
    param($Result, $Context)

    if (-not $Result.Ok) {
        $script:UI.txtDiagnostics.Text = "Diagnostics failed:`r`n" + $Result.Message
        Write-AppLog -Level ERROR -Source 'Diagnostics' -Message ([string]$Result.Message)
        return
    }

    $Saved = ''

    try {
        $Paths = Get-AppStoragePaths
        $File  = Join-Path $Paths.Reports ('Diagnostics_{0}.txt' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))

        [string]$Result.Text | Out-File -LiteralPath $File -Encoding UTF8 -ErrorAction Stop
        $Saved = "`r`n`r`nReport saved to: " + $File
    }
    catch {
        $Saved = "`r`n`r`nThe report could not be saved: " + $_.Exception.Message
    }

    $script:UI.txtDiagnostics.Text = [string]$Result.Text + $Saved
    $script:UI.txtDiagnostics.ScrollToHome()

    if ($null -ne $Result.Data) {
        $script:UI.txtComputer.Text = [string]$Result.Data.Computer
        $script:UI.txtWindows.Text  = [string]$Result.Data.Windows
        $script:UI.txtRAM.Text      = [string]$Result.Data.RAM
        $script:UI.txtSerial.Text   = [string]$Result.Data.Serial
    }

    Write-AppLog -Source 'Diagnostics' -Message ([string]$Result.Message)
}

function Start-DashboardScan {
    [void](Start-AppOperation -Name 'Dashboard' -Worker 'Invoke-WorkerQuickScan' `
        -OnComplete $script:DashboardComplete -Buttons @('btnRefreshDashboard') `
        -StatusText 'Scanning system summary...')
}

function Start-Diagnostics {
    Show-AppPage 'Diagnostics'

    $script:UI.txtDiagnostics.Text = "Running system diagnostics... Please wait.`r`n"

    $Started = Start-AppOperation -Name 'Diagnostics' -Worker 'Invoke-WorkerDiagnostics' `
        -OnOutput $script:DiagOnOutput -OnComplete $script:DiagComplete `
        -Buttons @('btnDiagnostics', 'btnRunDashboardDiagnostics') -StatusText 'Running system diagnostics...'

    if (-not $Started) { $script:UI.txtDiagnostics.AppendText("Diagnostics are already running.`r`n") }
}

function Copy-DiagnosticsText {
    try {
        [System.Windows.Clipboard]::SetText([string]$script:UI.txtDiagnostics.Text)
        Set-Status 'Diagnostics copied to the clipboard.'
    }
    catch { Set-Status ('Could not copy: ' + $_.Exception.Message) }
}

$script:LogView = $null

# ---- 8.1a Quick fixes ----

$script:Playbooks = @(
    [pscustomobject]@{ Id = 'printer';   Name = 'Printer is not printing';        Desc = 'Restarts the spooler, clears stuck jobs, lists printers and the default one.';          Admin = $true  },
    [pscustomobject]@{ Id = 'internet';  Name = 'No or slow internet';            Desc = 'Checks the adapter, router, internet and DNS, flushes the DNS cache and gives a diagnosis.'; Admin = $false },
    [pscustomobject]@{ Id = 'dns';       Name = 'Websites do not open (DNS)';     Desc = 'Tests every DNS server and flushes the cache.';                                         Admin = $false },
    [pscustomobject]@{ Id = 'wifi';      Name = 'Wi-Fi will not connect';         Desc = 'Reads the Wi-Fi state, restarts the WLAN service and checks the adapter.';              Admin = $true  },
    [pscustomobject]@{ Id = 'slowpc';    Name = 'PC is slow';                     Desc = 'Reports uptime, memory, heaviest programs, disk space and startup programs (read only).'; Admin = $false },
    [pscustomobject]@{ Id = 'diskfull';  Name = 'Disk almost full';               Desc = 'Cleans temporary files older than 2 days and shows the big folders.';                  Admin = $true  },
    [pscustomobject]@{ Id = 'winupdate'; Name = 'Windows Update is stuck';        Desc = 'Stops the update services, clears the download cache and starts them again.';          Admin = $true  },
    [pscustomobject]@{ Id = 'audio';     Name = 'No sound';                       Desc = 'Restarts the Windows Audio services and lists the sound devices.';                     Admin = $true  }
)

$script:FixButtons = @('btnFixRun')
$script:LastFix = $null

function Update-FixList {
    $script:UI.dgFixes.ItemsSource = ConvertTo-DataView $script:Playbooks @('Id', 'Name', 'Desc')
}

function Start-QuickFix {
    $Row = Get-SelectedRow 'dgFixes'
    if ($null -eq $Row) { Show-AppMessage 'Select a problem from the list first.' 'Quick fixes' 'Information'; return }

    $Fix = $script:Playbooks | Where-Object { $_.Id -eq [string]$Row['Id'] } | Select-Object -First 1
    if ($null -eq $Fix) { return }

    if ($Fix.Admin -and -not (Test-AdminOrWarn $Fix.Name)) { return }
    if (-not (Confirm-AppAction ("Run this fix?`n`n{0}`n{1}" -f $Fix.Name, $Fix.Desc) 'Quick fix')) { return }

    $script:LastFix = $Fix

    [void](Invoke-AppTask -Name 'QuickFix' -Worker 'Invoke-WorkerPlaybook' -Box 'txtFixOutput' -Title $Fix.Name `
        -Arguments @{ Id = $Fix.Id; Name = $Fix.Name } -Buttons $script:FixButtons -Group 'Fix')
}

function Add-FixToLog {
    if ($null -eq $script:LastFix) { Show-AppMessage 'Run a quick fix first.' 'Quick fixes' 'Information'; return }

    $script:UI.txtLogIssue.Text  = [string]$script:LastFix.Name
    $script:UI.txtLogAction.Text = 'Ran the quick fix "{0}" (see the result in IT Help Desk Pro).' -f $script:LastFix.Name
    $script:UI.rbLogDone.IsChecked = $true
    Show-AppPage 'Log'
    Set-Status 'The fix was copied to the Service Log form. Press Add Entry to save it.'
}

# ---- 8.1b Service log and device report ----

$script:LogButtons = @('btnLogReport')

function Get-ServiceLogFile {
    return (Join-Path (Get-AppStoragePaths).Config 'ServiceLog.json')
}

function Read-ServiceLog {
    $File = Get-ServiceLogFile
    if (-not (Test-Path -LiteralPath $File)) { return @() }

    try {
        $Raw = Get-Content -LiteralPath $File -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($Raw)) { return @() }
        $List = New-Object System.Collections.Generic.List[object]
        foreach ($Entry in (ConvertFrom-Json -InputObject $Raw)) { if ($null -ne $Entry -and $Entry.Id) { $List.Add($Entry) } }
        return $List.ToArray()
    }
    catch {
        Write-AppLog -Level ERROR -Source 'ServiceLog' -Message ('Could not read ServiceLog.json: ' + $_.Exception.Message)
        throw 'ServiceLog.json could not be read, so nothing was changed. A copy of the last good file is ServiceLog.json.bak in the Config folder.'
    }
}

function Write-ServiceLog {
    param($Items)

    $File = Get-ServiceLogFile
    $Json = ConvertTo-Json -InputObject @($Items) -Depth 4

    if (Test-Path -LiteralPath $File) { Copy-Item -LiteralPath $File -Destination ($File + '.bak') -Force -ErrorAction SilentlyContinue }

    [System.IO.File]::WriteAllText($File, $Json, (New-Object System.Text.UTF8Encoding($true)))
}

function Get-LogStatusFromForm {
    if ($script:UI.rbLogPending.IsChecked -eq $true)   { return 'Pending' }
    if ($script:UI.rbLogEscalated.IsChecked -eq $true) { return 'Escalated' }
    return 'Done'
}

function Update-LogList {
    try { $Saved = @(Read-ServiceLog) }
    catch { Set-Status $_.Exception.Message; return }

    $Rows = foreach ($E in @($Saved | Sort-Object Date -Descending)) {
        [pscustomobject]@{
            Id = [string]$E.Id; Date = [string]$E.Date; Client = [string]$E.Client; Device = [string]$E.Device
            Issue = [string]$E.Issue; Action = [string]$E.Action; Status = [string]$E.Status; Tech = [string]$E.Tech
        }
    }

    $script:LogView = ConvertTo-DataView $Rows @('Id', 'Date', 'Client', 'Device', 'Issue', 'Action', 'Status', 'Tech')
    $script:UI.dgLog.ItemsSource = $script:LogView
    Update-LogFilter
}

function Update-LogFilter {
    if ($null -eq $script:LogView) { return }

    $Text = ([string]$script:UI.txtLogSearch.Text) -replace "[\[\]\*%']", ''
    $Text = $Text.Trim()

    if ($Text.Length -eq 0) { $script:LogView.RowFilter = ''; return }

    $script:LogView.RowFilter = "Client LIKE '%$Text%' OR Device LIKE '%$Text%' OR Issue LIKE '%$Text%' OR Action LIKE '%$Text%' OR Status LIKE '%$Text%'"
}

function Clear-LogForm {
    $script:UI.txtLogClient.Text = ''
    $script:UI.txtLogIssue.Text  = ''
    $script:UI.txtLogAction.Text = ''
    $script:UI.rbLogDone.IsChecked = $true
}

function Get-LogFormEntry {
    $Issue = ([string]$script:UI.txtLogIssue.Text).Trim()
    if ($Issue.Length -eq 0) { Show-AppMessage 'Write the problem (Issue) first.' 'Service log' 'Information'; return $null }

    [pscustomobject]@{
        Client = ([string]$script:UI.txtLogClient.Text).Trim()
        Device = ([string]$script:UI.txtLogDevice.Text).Trim()
        Tech   = ([string]$script:UI.txtLogTech.Text).Trim()
        Issue  = $Issue
        Action = ([string]$script:UI.txtLogAction.Text).Trim()
        Status = Get-LogStatusFromForm
    }
}

function Add-LogEntry {
    $Form = Get-LogFormEntry
    if ($null -eq $Form) { return }

    try { $Saved = @(Read-ServiceLog) } catch { Show-AppMessage $_.Exception.Message 'Service log' 'Error'; return }

    $Entry = [pscustomobject]@{
        Id = [guid]::NewGuid().ToString(); Date = (Get-Date).ToString('yyyy-MM-dd HH:mm')
        Client = $Form.Client; Device = $Form.Device; Issue = $Form.Issue; Action = $Form.Action; Status = $Form.Status; Tech = $Form.Tech
    }

    try { Write-ServiceLog (@($Saved) + @($Entry)) } catch { Show-AppMessage ('Could not save: ' + $_.Exception.Message) 'Service log' 'Error'; return }

    Write-AppLog -Source 'ServiceLog' -Message ('Entry added: ' + $Form.Issue)
    Clear-LogForm
    Update-LogList
    Set-Status 'Entry added to the Service Log.'
}

function Edit-LogEntry {
    $Row = Get-SelectedRow 'dgLog'
    if ($null -eq $Row) { Show-AppMessage 'Select an entry from the list first.' 'Service log' 'Information'; return }

    $Form = Get-LogFormEntry
    if ($null -eq $Form) { return }

    if (-not (Confirm-AppAction 'Replace the selected entry with the form values?' 'Service log')) { return }

    try { $Saved = @(Read-ServiceLog) } catch { Show-AppMessage $_.Exception.Message 'Service log' 'Error'; return }

    $Id = [string]$Row['Id']
    foreach ($E in $Saved) {
        if ([string]$E.Id -eq $Id) {
            $E.Client = $Form.Client; $E.Device = $Form.Device; $E.Tech = $Form.Tech
            $E.Issue  = $Form.Issue;  $E.Action = $Form.Action; $E.Status = $Form.Status
        }
    }

    try { Write-ServiceLog $Saved } catch { Show-AppMessage ('Could not save: ' + $_.Exception.Message) 'Service log' 'Error'; return }

    Update-LogList
    Set-Status 'Entry updated.'
}

function Copy-LogEntryToForm {
    $Row = Get-SelectedRow 'dgLog'
    if ($null -eq $Row) { return }

    $script:UI.txtLogClient.Text = [string]$Row['Client']
    $script:UI.txtLogDevice.Text = [string]$Row['Device']
    $script:UI.txtLogTech.Text   = [string]$Row['Tech']
    $script:UI.txtLogIssue.Text  = [string]$Row['Issue']
    $script:UI.txtLogAction.Text = [string]$Row['Action']

    switch ([string]$Row['Status']) {
        'Pending'   { $script:UI.rbLogPending.IsChecked = $true }
        'Escalated' { $script:UI.rbLogEscalated.IsChecked = $true }
        default     { $script:UI.rbLogDone.IsChecked = $true }
    }
}

function Remove-LogEntry {
    $Row = Get-SelectedRow 'dgLog'
    if ($null -eq $Row) { Show-AppMessage 'Select an entry from the list first.' 'Service log' 'Information'; return }

    if (-not (Confirm-AppAction ("Delete this entry?`n`n{0}" -f [string]$Row['Issue']) 'Service log' -Force)) { return }

    try { $Saved = @(Read-ServiceLog) } catch { Show-AppMessage $_.Exception.Message 'Service log' 'Error'; return }

    $Id = [string]$Row['Id']
    try { Write-ServiceLog @($Saved | Where-Object { [string]$_.Id -ne $Id }) } catch { Show-AppMessage ('Could not save: ' + $_.Exception.Message) 'Service log' 'Error'; return }

    Update-LogList
    Set-Status 'Entry deleted.'
}

function Export-ServiceLog {
    try { $Saved = @(Read-ServiceLog) } catch { Show-AppMessage $_.Exception.Message 'Service log' 'Error'; return }
    if ($Saved.Count -eq 0) { Show-AppMessage 'The Service Log is empty.' 'Service log' 'Information'; return }

    $Path = Join-Path (Get-AppStoragePaths).Reports ('ServiceLog_{0}.csv' -f (Get-Date -Format 'yyyyMMdd_HHmm'))

    try {
        $Saved | Sort-Object Date | Select-Object Date, Client, Device, Issue, Action, Status, Tech |
            Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8
        Add-Output 'txtLogOutput' ('Service log exported: ' + $Path)
        Open-PathExternal $Path
    }
    catch { Show-AppMessage ('Could not export: ' + $_.Exception.Message) 'Service log' 'Error' }
}

function Get-LogoBase64 {
    if ($script:LogoBase64) { return [string]$script:LogoBase64 }

    foreach ($File in @('Assets\Logo.png', 'Assets\logo.png')) {
        $P = Join-Path $script:AppRoot $File
        if (Test-Path -LiteralPath $P) { try { return [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($P)) } catch { } }
    }

    return ''
}

function Start-DeviceReport {
    $Path = Join-Path (Get-AppStoragePaths).Reports ('DeviceReport_{0}_{1}.html' -f $env:COMPUTERNAME, (Get-Date -Format 'yyyyMMdd_HHmm'))

    $ReportArgs = @{
        Path    = $Path
        Client  = ([string]$script:UI.txtLogClient.Text).Trim()
        Tech    = ([string]$script:UI.txtLogTech.Text).Trim()
        LogoB64 = (Get-LogoBase64)
    }

    $Started = Invoke-AppTask -Name 'DeviceReport' -Worker 'Invoke-WorkerDeviceReport' -Box 'txtLogOutput' -Title 'Device health report' `
        -Arguments $ReportArgs -Buttons $script:LogButtons -Group 'Log' `
        -After { param($Result, $Extra) if ($Result.Ok -and $Result.Data) { Open-PathExternal ([string]$Result.Data); Update-ReportList } }

    if ($Started) { Show-AppPage 'Log' }
}

# ---- 8.2 Network tools ----

$script:AdaptersComplete = {
    param($Result, $Context)

    if ($Result.Ok) {
        $script:UI.txtNetworkAdapters.Text = [string]$Result.Text
        Add-Output 'txtNetworkOutput' ([string]$Result.Message)
    }
    else {
        $script:UI.txtNetworkAdapters.Text = "Unable to read network adapters:`r`n" + $Result.Message
        Add-Output 'txtNetworkOutput' ('Adapter scan failed: ' + $Result.Message)
    }
}

$script:NetCmdButtons = @('btnNetTracert', 'btnNetPing4', 'btnNetPing6', 'btnNetTracert4', 'btnNetTracert6', 'btnNetTracert6Dns')

function Start-AdapterScan {
    $script:UI.txtNetworkAdapters.Text = 'Loading network adapters...'
    Add-Output 'txtNetworkOutput' 'Adapter scan started. You can keep using the application.'

    [void](Start-AppOperation -Name 'Adapters' -Worker 'Invoke-WorkerAdapters' `
        -OnComplete $script:AdaptersComplete -Buttons @('btnRefreshAdapters') -StatusText 'Scanning network adapters...')
}

function Start-Ping {
    $Target = ([string]$script:UI.txtPingHost.Text).Trim()

    if (-not (Test-HostName $Target)) {
        Add-Output 'txtNetworkOutput' 'Enter a valid hostname or IP address before running Ping.'
        return
    }

    [void](Invoke-AppTask -Name 'Ping' -Worker 'Invoke-WorkerPing' -Box 'txtNetworkOutput' `
        -Title ('Ping ' + $Target) -Arguments @{ Target = $Target } -Buttons @('btnPing'))
}

function Start-DnsLookup {
    $Target = ([string]$script:UI.txtDnsHost.Text).Trim()

    if (-not (Test-HostName $Target)) {
        Add-Output 'txtNetworkOutput' 'Enter a valid hostname before running DNS Lookup.'
        return
    }

    [void](Invoke-AppTask -Name 'DnsLookup' -Worker 'Invoke-WorkerDnsLookup' -Box 'txtNetworkOutput' `
        -Title ('DNS lookup ' + $Target) -Arguments @{ Target = $Target } -Buttons @('btnDnsLookup'))
}

function Start-FlushDns {
    if (-not (Test-AdminOrWarn 'Flush DNS cache')) { return }
    if (-not (Confirm-AppAction 'This clears the local Windows DNS resolver cache. Continue?' 'Confirm Flush DNS')) { return }

    [void](Invoke-AppTask -Name 'FlushDns' -Worker 'Invoke-WorkerFlushDns' -Box 'txtNetworkOutput' `
        -Title 'Flush DNS' -Buttons @('btnFlushDns'))
}

function Start-SetDns {
    param([string]$Mode)

    if (-not (Test-AdminOrWarn 'Change DNS servers')) { return }

    $Label = $Mode
    if ($Mode -eq 'Auto') { $Label = 'automatic (DHCP)' }

    if (-not (Confirm-AppAction ("Change the DNS servers of all connected physical adapters to {0}?" -f $Label) 'Confirm DNS change')) { return }

    [void](Invoke-AppTask -Name 'SetDns' -Worker 'Invoke-WorkerSetDns' -Box 'txtNetworkOutput' `
        -Title ('Set DNS: ' + $Label) -Arguments @{ Mode = $Mode } `
        -Buttons @('btnDnsCloudflare', 'btnDnsGoogle', 'btnDnsAuto', 'btnFlushDns'))
}

function Start-Connectivity {
    [void](Invoke-AppTask -Name 'Connectivity' -Worker 'Invoke-WorkerConnectivity' -Box 'txtNetworkOutput' `
        -Title 'Connectivity test' -Buttons @('btnConnectivity'))
}

function Start-NetCommand {
    param(
        [string]$Exe,
        [string]$Arguments
    )

    $Title = ('{0} {1}' -f ($Exe -replace '\.exe$', ''), $Arguments)

    [void](Invoke-AppTask -Name 'NetCommand' -Worker 'Invoke-WorkerNetCommand' -Box 'txtNetworkOutput' -Title $Title `
        -Arguments @{ Exe = $Exe; Arguments = $Arguments } -Buttons $script:NetCmdButtons -Group 'NetCommand')
}

function Update-DnsProviderGrid {
    $Rows = foreach ($D in @((Get-Catalog).dns)) { [pscustomobject]@{ Name = [string]$D.name; Primary = [string]$D.p; Secondary = [string]$D.s } }
    $script:UI.dgDnsProviders.ItemsSource = ConvertTo-DataView $Rows @('Name', 'Primary', 'Secondary')
}

function Start-DnsProvider {
    if (-not (Test-AdminOrWarn 'Change DNS servers')) { return }

    $Row = Get-SelectedRow 'dgDnsProviders'
    if ($null -eq $Row) { Show-AppMessage 'Select a DNS provider first.' 'DNS' 'Information'; return }

    $Servers = @([string]$Row['Primary'], [string]$Row['Secondary'])

    if (-not (Confirm-AppAction ("Set the DNS servers of all connected physical adapters to {0} ({1}, {2})?" -f $Row['Name'], $Servers[0], $Servers[1]) 'Confirm DNS change')) { return }

    [void](Invoke-AppTask -Name 'SetDns' -Worker 'Invoke-WorkerSetDns' -Box 'txtNetworkOutput' -Title ('Set DNS: ' + $Row['Name']) `
        -Arguments @{ Mode = 'Custom'; Servers = $Servers } `
        -Buttons @('btnDnsCloudflare', 'btnDnsGoogle', 'btnDnsAuto', 'btnFlushDns', 'btnDnsApplyProvider'))
}

# ---- 8.2a Network scanner ----

$script:ScanButtons = @('btnScanRun', 'btnPortCheck', 'btnSpeedTest')

function Get-DefaultScanBase {
    try {
        foreach ($Nic in @([System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces())) {
            if ($Nic.OperationalStatus -ne 'Up') { continue }
            $Props = $Nic.GetIPProperties()
            if (@($Props.GatewayAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' }).Count -eq 0) { continue }
            foreach ($U in @($Props.UnicastAddresses)) {
                if ($U.Address.AddressFamily -eq 'InterNetwork') {
                    $Parts = $U.Address.ToString().Split('.')
                    return ($Parts[0] + '.' + $Parts[1] + '.' + $Parts[2])
                }
            }
        }
    } catch { }
    return '192.168.1'
}

function Get-ScanBaseFromBox {
    $Text = ([string]$script:UI.txtScanRange.Text).Trim()
    $M = [regex]::Match($Text, '^(\d{1,3}\.\d{1,3}\.\d{1,3})(\.\d{1,3})?(/24)?$')
    if (-not $M.Success) { return $null }

    foreach ($Part in $M.Groups[1].Value.Split('.')) { if ([int]$Part -gt 255) { return $null } }
    return $M.Groups[1].Value
}

function Start-NetScan {
    $Base = Get-ScanBaseFromBox
    if ($null -eq $Base) { Show-AppMessage 'Enter the network like 192.168.1.0/24 (only /24 networks are scanned).' 'Network scanner' 'Information'; return }

    [void](Invoke-AppTask -Name 'NetScan' -Worker 'Invoke-WorkerNetScan' -Box 'txtScanOutput' -Title ('Network scan ' + $Base + '.0/24') `
        -Arguments @{ Base = $Base } -Buttons $script:ScanButtons -Group 'Scan')
}

function Start-PortCheck {
    $HostName = ([string]$script:UI.txtPortHost.Text).Trim()
    if ($HostName.Length -eq 0) { Show-AppMessage 'Enter a host name or IP address.' 'Port check' 'Information'; return }

    [void](Invoke-AppTask -Name 'PortCheck' -Worker 'Invoke-WorkerPortCheck' -Box 'txtScanOutput' -Title ('Port check ' + $HostName) `
        -Arguments @{ Host = $HostName; Ports = [string]$script:UI.txtPortList.Text } -Buttons $script:ScanButtons -Group 'Scan')
}

function Start-SpeedTest {
    if (-not (Confirm-AppAction 'Download a 25 MB test file to measure the internet speed?' 'Speed test')) { return }

    [void](Invoke-AppTask -Name 'SpeedTest' -Worker 'Invoke-WorkerSpeedTest' -Box 'txtScanOutput' -Title 'Internet speed test' `
        -Buttons $script:ScanButtons -Group 'Scan')
}

# ---- 8.3 Windows maintenance ----

$script:MaintButtons = @(
    'btnCleanTemp', 'btnEmptyRecycle', 'btnCleanBrowser', 'btnCleanWU', 'btnFullRepair', 'btnDISM', 'btnSFC',
    'btnResetWinsock', 'btnResetTcp', 'btnResetWU', 'btnDiskReport', 'btnStartupApps', 'btnRestorePoint'
)

function Get-DryRunFlag {
    return ($script:UI.chkDryRun.IsChecked -eq $true)
}

function Start-CleanTemp {
    $Dry = Get-DryRunFlag

    if (-not $Dry) {
        if (-not (Test-AdminOrWarn 'Clean temp files')) { return }
        if (-not (Confirm-AppAction 'Delete temporary files from Windows and from every user profile?' 'Confirm cleanup')) { return }
    }

    $Title = 'Clean temp files'
    if ($Dry) { $Title = 'Clean temp files (preview)' }

    [void](Invoke-AppTask -Name 'CleanTemp' -Worker 'Invoke-WorkerCleanTemp' -Box 'txtMaintOutput' -Title $Title `
        -Arguments @{ DryRun = $Dry } -Buttons $script:MaintButtons -Group 'Maintenance')
}

function Start-EmptyRecycle {
    $Dry = Get-DryRunFlag

    if (-not $Dry) {
        if (-not (Confirm-AppAction 'Permanently empty the Recycle Bin?' 'Confirm cleanup')) { return }
    }

    [void](Invoke-AppTask -Name 'Recycle' -Worker 'Invoke-WorkerRecycleBin' -Box 'txtMaintOutput' -Title 'Empty Recycle Bin' `
        -Arguments @{ DryRun = $Dry } -Buttons $script:MaintButtons -Group 'Maintenance')
}

function Start-CleanBrowser {
    $Dry   = Get-DryRunFlag
    $Close = $false

    if (-not $Dry) {
        if (-not (Test-AdminOrWarn 'Clear browser cache')) { return }

        $Running = @(Get-Process -Name chrome, msedge, firefox -ErrorAction SilentlyContinue)

        if ($Running.Count -gt 0) {
            $Answer = [System.Windows.MessageBox]::Show(
                $script:Window,
                "Chrome / Edge / Firefox is running.`n`nYes = close the browsers and clear their cache`nNo = skip the running browsers",
                'Browsers are open',
                [System.Windows.MessageBoxButton]::YesNoCancel,
                [System.Windows.MessageBoxImage]::Question)

            if ($Answer -eq [System.Windows.MessageBoxResult]::Cancel) { return }
            $Close = ($Answer -eq [System.Windows.MessageBoxResult]::Yes)
        }
        elseif (-not (Confirm-AppAction 'Clear the browser cache of every user profile?' 'Confirm cleanup')) { return }
    }

    [void](Invoke-AppTask -Name 'Browser' -Worker 'Invoke-WorkerBrowserCache' -Box 'txtMaintOutput' -Title 'Clear browser cache' `
        -Arguments @{ DryRun = $Dry; CloseBrowsers = $Close } -Buttons $script:MaintButtons -Group 'Maintenance')
}

function Start-CleanWU {
    $Dry = Get-DryRunFlag

    if (-not $Dry) {
        if (-not (Test-AdminOrWarn 'Clear Windows Update cache')) { return }
        if (-not (Confirm-AppAction 'Clear the Windows Update download cache? (Windows Update services are stopped briefly.)' 'Confirm cleanup')) { return }
    }

    [void](Invoke-AppTask -Name 'WUCache' -Worker 'Invoke-WorkerWUCache' -Box 'txtMaintOutput' -Title 'Clear Windows Update cache' `
        -Arguments @{ DryRun = $Dry } -Buttons $script:MaintButtons -Group 'Maintenance')
}

function Start-SfcTask {
    [void](Invoke-AppTask -Name 'SFC' -Worker 'Invoke-WorkerSfc' -Box 'txtMaintOutput' -Title 'SFC scan' `
        -Buttons $script:MaintButtons -Group 'Maintenance')
}

function Start-DismTask {
    param([scriptblock]$After = $null)

    [void](Invoke-AppTask -Name 'DISM' -Worker 'Invoke-WorkerDism' -Box 'txtMaintOutput' -Title 'DISM RestoreHealth' `
        -Buttons $script:MaintButtons -Group 'Maintenance' -After $After)
}

function Start-Sfc {
    if (-not (Test-AdminOrWarn 'SFC scan')) { return }
    if (-not (Confirm-AppAction 'Run System File Checker? It can take 10-20 minutes.' 'Confirm SFC')) { return }

    Start-SfcTask
}

function Start-Dism {
    if (-not (Test-AdminOrWarn 'DISM RestoreHealth')) { return }
    if (-not (Confirm-AppAction 'Run DISM RestoreHealth? It needs internet access and can take a long time.' 'Confirm DISM')) { return }

    Start-DismTask
}

function Start-FullRepair {
    if (-not (Test-AdminOrWarn 'Full repair')) { return }
    if (-not (Confirm-AppAction 'Run DISM RestoreHealth and then SFC? This can take 30 minutes or more.' 'Confirm full repair')) { return }

    # SFC runs after DISM even if DISM reports a problem, because SFC may still repair files.
    Start-DismTask -After { param($Result, $Extra) Start-SfcTask }
}

function Start-NetReset {
    param([string]$Kind)

    if (-not (Test-AdminOrWarn 'Network reset')) { return }

    $Label = 'Winsock'
    if ($Kind -eq 'tcp') { $Label = 'TCP/IP' }

    if (-not (Confirm-AppAction ("Reset {0}? Network settings are restored to defaults and a restart is required." -f $Label) 'Confirm network reset')) { return }

    [void](Invoke-AppTask -Name 'NetReset' -Worker 'Invoke-WorkerNetReset' -Box 'txtMaintOutput' -Title ('Reset ' + $Label) `
        -Arguments @{ Kind = $Kind; RestorePoint = [bool]$script:Settings.CreateRestorePoint } `
        -Buttons $script:MaintButtons -Group 'Maintenance' -After $script:AfterRestartPrompt)
}

function Start-ResetWU {
    if (-not (Test-AdminOrWarn 'Reset Windows Update')) { return }
    if (-not (Confirm-AppAction 'Reset the Windows Update components? The old folders are kept with a .bak suffix.' 'Confirm Windows Update reset')) { return }

    [void](Invoke-AppTask -Name 'ResetWU' -Worker 'Invoke-WorkerResetWU' -Box 'txtMaintOutput' -Title 'Reset Windows Update' `
        -Arguments @{ RestorePoint = [bool]$script:Settings.CreateRestorePoint } -Buttons $script:MaintButtons -Group 'Maintenance')
}

function Start-RestorePoint {
    if (-not (Test-AdminOrWarn 'Create restore point')) { return }

    [void](Invoke-AppTask -Name 'RestorePoint' -Worker 'Invoke-WorkerRestorePoint' -Box 'txtMaintOutput' -Title 'Create restore point' `
        -Buttons $script:MaintButtons -Group 'Maintenance')
}

function Start-DiskReport {
    [void](Invoke-AppTask -Name 'DiskReport' -Worker 'Invoke-WorkerDiskReport' -Box 'txtMaintOutput' -Title 'Disk space report' `
        -Buttons $script:MaintButtons -Group 'Maintenance')
}

function Start-StartupApps {
    [void](Invoke-AppTask -Name 'Startup' -Worker 'Invoke-WorkerStartupApps' -Box 'txtMaintOutput' -Title 'Startup programs' `
        -Buttons $script:MaintButtons -Group 'Maintenance')
}

# ---- 8.4 Printer management (list, backup / restore, add) ----

$script:PrintersComplete = {
    param($Result, $Context)

    if ($Result.Ok) {
        $script:UI.dgPrinters.ItemsSource = ConvertTo-DataView $Result.Data @('Name', 'Driver', 'Port', 'IsDefault', 'Status', 'Jobs')
        Add-Output 'txtPrinterOutput' ([string]$Result.Message)
    }
    else {
        Add-Output 'txtPrinterOutput' ('Unable to read printers: ' + $Result.Message)
    }
}

$script:PrinterButtons = @('btnSetDefault', 'btnTestPage', 'btnSpoolerRestart', 'btnClearQueue', 'btnFix11b')

$script:PrinterBackupButtons = @('btnPrnBackup', 'btnPrnFullBackup', 'btnPrnRestore', 'btnPrnRestoreBrowse')

$script:InstalledDrivers = @()

$script:InfModels = @()

$script:InfFile   = ''

$script:DriversComplete = {
    param($Result, $Context)

    if ($Result.Ok) {
        $script:InstalledDrivers = @($Result.Data)
        Update-DriverGrid
    }
    else { Add-Output 'txtPrinterOutput' ('Unable to read printer drivers: ' + $Result.Message) }
}

function Start-PrinterRefresh {
    [void](Start-AppOperation -Name 'Printers' -Worker 'Invoke-WorkerPrinters' -OnComplete $script:PrintersComplete `
        -Buttons @('btnPrinterRefresh') -Group 'PrinterList' -StatusText 'Reading printers...')
}

function Get-SelectedPrinterName {
    $Row = Get-SelectedRow 'dgPrinters'

    if ($null -eq $Row) {
        Show-AppMessage 'Select a printer in the list first.' 'Printer' 'Information'
        return $null
    }

    return [string]$Row['Name']
}

function Start-SetDefaultPrinter {
    $Name = Get-SelectedPrinterName
    if ($null -eq $Name) { return }

    [void](Invoke-AppTask -Name 'PrinterDefault' -Worker 'Invoke-WorkerSetDefaultPrinter' -Box 'txtPrinterOutput' `
        -Title ('Set default printer: ' + $Name) -Arguments @{ Name = $Name } -Buttons $script:PrinterButtons -Group 'Printer' `
        -After { param($Result, $Extra) Start-PrinterRefresh })
}

function Start-TestPage {
    $Name = Get-SelectedPrinterName
    if ($null -eq $Name) { return }

    if (-not (Confirm-AppAction ("Print a Windows test page on '{0}'?" -f $Name) 'Print test page')) { return }

    [void](Invoke-AppTask -Name 'PrinterTest' -Worker 'Invoke-WorkerTestPage' -Box 'txtPrinterOutput' `
        -Title ('Test page: ' + $Name) -Arguments @{ Name = $Name } -Buttons $script:PrinterButtons -Group 'Printer')
}

function Start-SpoolerRestart {
    if (-not (Test-AdminOrWarn 'Restart spooler')) { return }
    if (-not (Confirm-AppAction 'Restart the Print Spooler service? Active print jobs may be interrupted.' 'Confirm spooler restart')) { return }

    [void](Invoke-AppTask -Name 'Spooler' -Worker 'Invoke-WorkerSpooler' -Box 'txtPrinterOutput' -Title 'Restart spooler' `
        -Buttons $script:PrinterButtons -Group 'Printer' -After { param($Result, $Extra) Start-PrinterRefresh })
}

function Start-ClearQueue {
    if (-not (Test-AdminOrWarn 'Clear print queue')) { return }
    if (-not (Confirm-AppAction 'Delete ALL pending print jobs of ALL printers? This cannot be undone.' 'Clear print queue' -Force)) { return }

    [void](Invoke-AppTask -Name 'ClearQueue' -Worker 'Invoke-WorkerClearQueue' -Box 'txtPrinterOutput' -Title 'Clear print queue' `
        -Buttons $script:PrinterButtons -Group 'Printer' -After { param($Result, $Extra) Start-PrinterRefresh })
}

function Start-Fix11b {
    if (-not (Test-AdminOrWarn 'Fix error 0x0000011b')) { return }

    $Message = "This sets RpcAuthnLevelPrivacyEnabled = 0 so shared printers work again after the 2021 print-security updates (error 0x0000011b / 0x00000709).`n`n" +
               "Security note: it lowers the RPC privacy hardening of the Print Spooler on THIS computer. Use it only on trusted networks.`n`nContinue?"

    if (-not (Confirm-AppAction $Message 'Fix error 0x0000011b' -Force)) { return }

    [void](Invoke-AppTask -Name 'Fix11b' -Worker 'Invoke-WorkerFix11b' -Box 'txtPrinterOutput' -Title 'Fix error 0x0000011b' `
        -Arguments @{ RestorePoint = [bool]$script:Settings.CreateRestorePoint } -Buttons $script:PrinterButtons -Group 'Printer')
}

function Get-PrinterBackupRoot {
    $Root = Join-Path (Get-AppStoragePaths).Base 'PrinterBackups'

    if (-not (Test-Path -LiteralPath $Root)) { New-Item -ItemType Directory -Path $Root -Force | Out-Null }

    return $Root
}

function Update-PrinterBackupList {
    $Root = Get-PrinterBackupRoot
    $Rows = New-Object System.Collections.Generic.List[object]

    foreach ($Dir in @(Get-ChildItem -LiteralPath $Root -Directory -ErrorAction SilentlyContinue)) {
        $Manifest = Join-Path $Dir.FullName 'manifest.json'
        if (-not (Test-Path -LiteralPath $Manifest)) { continue }

        $Info = ''
        try {
            $M     = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $Manifest -Raw -Encoding UTF8)
            $Names = @($M.Printers | ForEach-Object { [string]$_.Name })
            $Info  = ('{0} printer(s) from {1}: {2}' -f $Names.Count, $M.Computer, ($Names -join ', '))
        }
        catch { $Info = 'Unreadable manifest' }

        $Rows.Add([pscustomobject]@{ Name = $Dir.Name; Type = 'Selected printers'; Date = $Dir.LastWriteTime.ToString('yyyy-MM-dd HH:mm'); Info = $Info; Path = $Dir.FullName })
    }

    foreach ($File in @(Get-ChildItem -LiteralPath $Root -Filter '*.printerExport' -File -ErrorAction SilentlyContinue)) {
        $Rows.Add([pscustomobject]@{ Name = $File.Name; Type = 'Full (PrintBrm)'; Date = $File.LastWriteTime.ToString('yyyy-MM-dd HH:mm'); Info = (ConvertTo-SizeText $File.Length); Path = $File.FullName })
    }

    $Sorted = @($Rows | Sort-Object Date -Descending)
    $script:UI.dgPrinterBackups.ItemsSource = ConvertTo-DataView $Sorted @('Name', 'Type', 'Date', 'Info', 'Path')
}

function Start-PrinterBackup {
    $Names = @()

    foreach ($Item in @($script:UI.dgPrinters.SelectedItems)) {
        if ($Item -is [System.Data.DataRowView]) { $Names += [string]$Item['Name'] }
    }

    if ($Names.Count -eq 0) {
        Show-AppMessage 'Select one or more printers in the list first (Ctrl or Shift to select several).' 'Printer backup' 'Information'
        return
    }

    $Dest = Join-Path (Get-PrinterBackupRoot) ('Printers_{0}_{1}' -f $env:COMPUTERNAME, (Get-Date -Format 'yyyyMMdd_HHmmss'))

    if (-not (Confirm-AppAction ("Back up {0} printer(s) including their driver files?`n`n{1}`n`nSaved to:`n{2}" -f $Names.Count, ($Names -join "`n"), $Dest) 'Backup printers')) { return }

    [void](Invoke-AppTask -Name 'PrinterBackup' -Worker 'Invoke-WorkerPrinterBackup' -Box 'txtPrinterOutput' -Title 'Backup printers' `
        -Arguments @{ Names = $Names; Dest = $Dest } -Buttons $script:PrinterBackupButtons -Group 'PrinterBackup' `
        -After { param($Result, $Extra) Update-PrinterBackupList })
}

function Start-PrinterFullBackup {
    if (-not (Test-AdminOrWarn 'Full printer backup')) { return }

    $File = Join-Path (Get-PrinterBackupRoot) ('Full_{0}_{1}.printerExport' -f $env:COMPUTERNAME, (Get-Date -Format 'yyyyMMdd_HHmmss'))

    if (-not (Confirm-AppAction "Create a FULL backup of all printers, drivers and ports with Windows PrintBrm?`n`n$File" 'Full backup')) { return }

    [void](Invoke-AppTask -Name 'PrinterFullBackup' -Worker 'Invoke-WorkerPrintBrm' -Box 'txtPrinterOutput' -Title 'Full printer backup' `
        -Arguments @{ Mode = 'backup'; File = $File } -Buttons $script:PrinterBackupButtons -Group 'PrinterBackup' `
        -After { param($Result, $Extra) Update-PrinterBackupList })
}

function Start-PrinterRestoreFrom {
    param(
        [string]$Path,
        [string]$Type
    )

    if (-not (Test-AdminOrWarn 'Restore printers')) { return }

    if (-not (Confirm-AppAction ("Restore printers from this backup?`n`n{0}`n`nExisting printers with the same name are skipped (a full PrintBrm restore overwrites them)." -f $Path) 'Restore printers' -Force)) { return }

    if ($Type -eq 'Full (PrintBrm)') {
        [void](Invoke-AppTask -Name 'PrinterRestore' -Worker 'Invoke-WorkerPrintBrm' -Box 'txtPrinterOutput' -Title 'Full printer restore' `
            -Arguments @{ Mode = 'restore'; File = $Path } -Buttons $script:PrinterBackupButtons -Group 'PrinterBackup' `
            -After { param($Result, $Extra) Start-PrinterRefresh })
    }
    else {
        [void](Invoke-AppTask -Name 'PrinterRestore' -Worker 'Invoke-WorkerPrinterRestore' -Box 'txtPrinterOutput' -Title 'Restore printers' `
            -Arguments @{ Folder = $Path } -Buttons $script:PrinterBackupButtons -Group 'PrinterBackup' `
            -After { param($Result, $Extra) Start-PrinterRefresh })
    }
}

function Start-PrinterRestoreSelected {
    $Row = Get-SelectedRow 'dgPrinterBackups'

    if ($null -eq $Row) { Show-AppMessage 'Select a backup in the list first.' 'Printer restore' 'Information'; return }

    Start-PrinterRestoreFrom -Path ([string]$Row['Path']) -Type ([string]$Row['Type'])
}

function Start-PrinterRestoreBrowse {
    $Dialog = New-Object Microsoft.Win32.OpenFileDialog
    $Dialog.Title  = 'Choose manifest.json (selected-printers backup) or a .printerExport file'
    $Dialog.Filter = 'Printer backup|manifest.json;*.printerExport'

    if ($Dialog.ShowDialog() -ne $true) { return }

    if ([IO.Path]::GetExtension($Dialog.FileName) -eq '.printerExport') {
        Start-PrinterRestoreFrom -Path $Dialog.FileName -Type 'Full (PrintBrm)'
    }
    else {
        Start-PrinterRestoreFrom -Path (Split-Path -Parent $Dialog.FileName) -Type 'Selected printers'
    }
}

function Remove-PrinterBackup {
    $Row = Get-SelectedRow 'dgPrinterBackups'

    if ($null -eq $Row) { Show-AppMessage 'Select a backup in the list first.' 'Printer backup' 'Information'; return }

    $Path = [string]$Row['Path']
    $Root = (Get-PrinterBackupRoot).TrimEnd('\') + '\'

    if (-not $Path.StartsWith($Root, [System.StringComparison]::OrdinalIgnoreCase)) {
        Show-AppMessage 'That backup is outside the backups folder and will not be deleted.' 'Printer backup' 'Warning'
        return
    }

    if (-not (Confirm-AppAction ("Delete this backup permanently?`n`n{0}" -f $Row['Name']) 'Delete backup' -Force)) { return }

    try {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
        Write-AppLog -Source 'Printers' -Message ('Deleted printer backup: ' + $Path)
        Update-PrinterBackupList
    }
    catch { Show-AppMessage ('Could not delete the backup:' + "`n" + $_.Exception.Message) 'Printer backup' 'Warning' }
}

function Update-DriverGrid {
    $Rows = New-Object System.Collections.Generic.List[object]

    foreach ($Name in @($script:InfModels)) {
        $Rows.Add([pscustomobject]@{ Name = [string]$Name; Source = 'From INF' })
    }

    foreach ($Name in @($script:InstalledDrivers)) {
        $Rows.Add([pscustomobject]@{ Name = [string]$Name; Source = 'Installed' })
    }

    $script:UI.dgDrivers.ItemsSource = ConvertTo-DataView $Rows @('Name', 'Source')
}

function Start-PrinterDrivers {
    [void](Start-AppOperation -Name 'PrinterDrivers' -Worker 'Invoke-WorkerPrinterDrivers' -OnComplete $script:DriversComplete `
        -Buttons @('btnPrnDrivers') -Group 'PrinterDrivers' -StatusText 'Reading printer drivers...')
}

function Start-InstallDriverInf {
    if (-not (Test-AdminOrWarn 'Install printer driver')) { return }

    $Dialog = New-Object Microsoft.Win32.OpenFileDialog
    $Dialog.Title  = 'Choose the printer driver .inf file'
    $Dialog.Filter = 'Driver information file (*.inf)|*.inf'

    if ($Dialog.ShowDialog() -ne $true) { return }

    [void](Invoke-AppTask -Name 'InstallInf' -Worker 'Invoke-WorkerInstallDriverInf' -Box 'txtPrinterOutput' -Title 'Install driver package' `
        -Arguments @{ Inf = $Dialog.FileName } -Buttons @('btnPrnInstallInf', 'btnPrnAdd') -Group 'PrinterDrivers' `
        -After {
            param($Result, $Extra)

            if ($Result.Ok -and $null -ne $Result.Data) {
                $script:InfModels = @($Result.Data.Models)
                $script:InfFile   = [string]$Result.Data.Inf
                Update-DriverGrid
                Add-Output 'txtPrinterOutput' 'Select the printer model in the Drivers list, then press Add Printer.'
            }
        })
}

function Start-AddPrinter {
    if (-not (Test-AdminOrWarn 'Add printer')) { return }

    $Address = ([string]$script:UI.txtNewPrnIp.Text).Trim()

    if (-not (Test-HostName $Address)) { Show-AppMessage 'Enter the printer IP address or host name.' 'Add printer' 'Information'; return }

    $Row = Get-SelectedRow 'dgDrivers'
    if ($null -eq $Row) { Show-AppMessage 'Select a driver from the list first (or install one from a .inf file).' 'Add printer' 'Information'; return }

    $Driver = [string]$Row['Name']
    $Inf    = ''
    if ([string]$Row['Source'] -eq 'From INF') { $Inf = $script:InfFile }

    $Name = ([string]$script:UI.txtNewPrnName.Text).Trim()
    if ($Name -eq '') { $Name = 'Printer ' + $Address }

    if (-not (Confirm-AppAction ("Add this printer?`n`nName: {0}`nAddress: {1}`nDriver: {2}" -f $Name, $Address, $Driver) 'Add printer')) { return }

    [void](Invoke-AppTask -Name 'AddPrinter' -Worker 'Invoke-WorkerAddPrinter' -Box 'txtPrinterOutput' -Title ('Add printer ' + $Name) `
        -Arguments @{ Name = $Name; Address = $Address; Driver = $Driver; Inf = $Inf } -Buttons @('btnPrnAdd', 'btnPrnInstallInf') -Group 'PrinterDrivers' `
        -After { param($Result, $Extra) Start-PrinterRefresh; Start-PrinterDrivers })
}

function Start-PrinterWizard {
    try { Start-Process -FilePath 'rundll32.exe' -ArgumentList 'printui.dll,PrintUIEntry /il' -ErrorAction Stop }
    catch { Show-AppMessage ('Could not open the wizard:' + "`n" + $_.Exception.Message) 'Add printer' 'Warning' }
}

# ---- 8.4a Hardware and drivers ----

$script:HwButtons = @('btnHwProblems', 'btnHwDriverBackup', 'btnHwBattery', 'btnHwSoftware', 'btnHwErrors')

function Start-HardwareTask {
    param(
        [string]$Task,
        [string]$Title,
        [string]$Path = '',
        [scriptblock]$After = $null
    )

    [void](Invoke-AppTask -Name ('Hw' + $Task) -Worker 'Invoke-WorkerHardware' -Box 'txtHwOutput' -Title $Title `
        -Arguments @{ Task = $Task; Path = $Path } -Buttons $script:HwButtons -Group 'Hardware' -After $After)
}

function Start-HardwareDriverBackup {
    if (-not (Test-AdminOrWarn 'Back up drivers')) { return }
    if (-not (Confirm-AppAction 'Export all drivers installed on this PC to the Backups folder? It can take several minutes.' 'Driver backup')) { return }

    $Path = Join-Path (Get-AppStoragePaths).Backups ('Drivers_{0}_{1}' -f $env:COMPUTERNAME, (Get-Date -Format 'yyyyMMdd_HHmm'))
    Start-HardwareTask -Task 'driverbackup' -Title 'Driver backup' -Path $Path
}

function Start-HardwareBattery {
    $Path = Join-Path (Get-AppStoragePaths).Reports ('BatteryReport_{0}.html' -f (Get-Date -Format 'yyyyMMdd_HHmm'))
    Start-HardwareTask -Task 'battery' -Title 'Battery report' -Path $Path `
        -After { param($Result, $Extra) if ($Result.Ok -and $Result.Data) { Open-PathExternal ([string]$Result.Data) } }
}

function Start-HardwareSoftware {
    $Path = Join-Path (Get-AppStoragePaths).Reports ('InstalledSoftware_{0}_{1}.csv' -f $env:COMPUTERNAME, (Get-Date -Format 'yyyyMMdd_HHmm'))
    Start-HardwareTask -Task 'software' -Title 'Installed software' -Path $Path -After { param($Result, $Extra) Update-ReportList }
}

function Open-DriverBackupFolder {
    $Dir = (Get-AppStoragePaths).Backups
    if (Test-Path -LiteralPath $Dir) { Open-PathExternal $Dir }
}

# ---- 8.5 Security and firewall ----

$script:SecurityButtons = @(
    'btnSecurityCheck', 'btnFwEnableAll', 'btnDefenderUpdate', 'btnDefenderScan', 'btnCheckHosts',
    'btnFwStatus', 'btnFwBlock', 'btnFwUnblock', 'btnFwRules'
)

$script:FwState = @{ ExeCount = 0; Blocked = 0 }

$script:FwStatusAfter = {
    param($Result, $Extra)

    if ($Result.Ok -and $null -ne $Result.Data) {
        $script:FwState.ExeCount = [int]$Result.Data.ExeCount
        $script:FwState.Blocked  = [int]$Result.Data.Blocked
    }
}

function Get-FwFolder {
    $Folder = ([string]$script:UI.txtFwFolder.Text).Trim()

    if ([string]::IsNullOrWhiteSpace($Folder)) {
        Show-AppMessage 'Choose an application folder first (Browse...).' 'Folder required' 'Information'
        return $null
    }

    if (-not (Test-Path -LiteralPath $Folder -PathType Container)) {
        Show-AppMessage 'The selected folder no longer exists.' 'Folder not found' 'Warning'
        return $null
    }

    return $Folder
}

function Start-FwStatus {
    $Folder = Get-FwFolder
    if ($null -eq $Folder) { return }

    [void](Invoke-AppTask -Name 'FwStatus' -Worker 'Invoke-WorkerFwStatus' -Box 'txtSecurityOutput' -Title 'Scan folder' `
        -Arguments @{ Path = $Folder } -Buttons $script:SecurityButtons -Group 'Security' -After $script:FwStatusAfter)
}

function Select-FwFolder {
    $Picked = Select-FolderDialog -InitialPath ([string]$script:UI.txtFwFolder.Text)

    if ([string]::IsNullOrWhiteSpace($Picked)) { return }

    $script:UI.txtFwFolder.Text = $Picked
    $script:FwState.ExeCount = 0
    $script:FwState.Blocked  = 0

    $script:Settings.LastFirewallFolder = $Picked
    try { [void](Set-AppConfig -Name 'LastFirewallFolder' -Value $Picked) } catch { }

    if (Test-ProtectedPath $Picked) {
        Add-Output 'txtSecurityOutput' ('[!] {0} is a protected system folder. Choose a specific application folder.' -f $Picked)
        return
    }

    Start-FwStatus
}

function Start-FwBlock {
    if (-not (Test-AdminOrWarn 'Block applications')) { return }

    $Folder = Get-FwFolder
    if ($null -eq $Folder) { return }

    if (Test-ProtectedPath $Folder) {
        Show-AppMessage 'This is a protected system folder and cannot be blocked.' 'Protected folder' 'Warning'
        return
    }

    $Count = ''
    if ($script:FwState.ExeCount -gt 0) { $Count = ('{0} program(s) ' -f $script:FwState.ExeCount) }

    if (-not (Confirm-AppAction ("Block inbound and outbound internet access for {0}found under:`n`n{1}" -f $Count, $Folder) 'Confirm block' -Force)) { return }

    [void](Invoke-AppTask -Name 'FwBlock' -Worker 'Invoke-WorkerFwBlock' -Box 'txtSecurityOutput' -Title 'Block applications' `
        -Arguments @{ Path = $Folder } -Buttons $script:SecurityButtons -Group 'Security' -After { param($Result, $Extra) Start-FwStatus })
}

function Start-FwUnblock {
    if (-not (Test-AdminOrWarn 'Unblock applications')) { return }

    $Folder = Get-FwFolder
    if ($null -eq $Folder) { return }

    if (-not (Confirm-AppAction ("Remove every IT Help Desk block rule for programs under:`n`n{0}" -f $Folder) 'Confirm unblock' -Force)) { return }

    [void](Invoke-AppTask -Name 'FwUnblock' -Worker 'Invoke-WorkerFwUnblock' -Box 'txtSecurityOutput' -Title 'Unblock applications' `
        -Arguments @{ Path = $Folder } -Buttons $script:SecurityButtons -Group 'Security' -After { param($Result, $Extra) Start-FwStatus })
}

function Start-SecurityTask {
    param(
        [string]$Name,
        [string]$Worker,
        [string]$Title,
        [bool]$NeedAdmin = $false
    )

    if ($NeedAdmin -and -not (Test-AdminOrWarn $Title)) { return }

    [void](Invoke-AppTask -Name $Name -Worker $Worker -Box 'txtSecurityOutput' -Title $Title `
        -Buttons $script:SecurityButtons -Group 'Security')
}

function Start-FwEnableAll {
    if (-not (Test-AdminOrWarn 'Enable firewall')) { return }
    if (-not (Confirm-AppAction 'Turn Windows Firewall on for the Domain, Private and Public profiles?' 'Confirm firewall')) { return }

    Start-SecurityTask -Name 'FwEnable' -Worker 'Invoke-WorkerFwEnableAll' -Title 'Enable firewall' -NeedAdmin $true
}

# ---- 8.6 Accounts and Active Directory ----

$script:DomainComplete = {
    param($Result, $Context)

    if ($Result.Ok) { $script:UI.txtDomainInfo.Text = [string]$Result.Text }
    else            { $script:UI.txtDomainInfo.Text = 'Unable to read domain information:' + "`r`n" + $Result.Message }
}

$script:DomainButtons = @('btnWhoami', 'btnGpUpdate', 'btnGpResult', 'btnSecureChannel', 'btnAdLookup')

$script:UsersComplete = {
    param($Result, $Context)

    if ($Result.Ok) {
        $script:UI.dgUsers.ItemsSource = ConvertTo-DataView $Result.Data @('Name', 'Enabled', 'LastLogon', 'PasswordSet', 'Description')
        Add-Output 'txtAdOutput' ([string]$Result.Message)
    }
    else {
        Add-Output 'txtAdOutput' ('Unable to read local accounts: ' + $Result.Message)
    }
}

$script:UserButtons = @('btnToggleUser', 'btnResetPassword')

function Start-DomainInfo {
    $script:UI.txtDomainInfo.Text = 'Loading domain information...'

    [void](Start-AppOperation -Name 'DomainInfo' -Worker 'Invoke-WorkerDomainInfo' -OnComplete $script:DomainComplete `
        -Buttons @('btnDomainRefresh') -StatusText 'Reading domain information...')
}

function Start-DomainTool {
    param(
        [string]$Kind,
        [string]$Title
    )

    [void](Invoke-AppTask -Name ('Domain' + $Kind) -Worker 'Invoke-WorkerDomainTool' -Box 'txtAdOutput' -Title $Title `
        -Arguments @{ Kind = $Kind; IsAdmin = [bool]$script:IsAdmin } -Buttons $script:DomainButtons -Group 'DomainTool')
}

function Start-AdLookup {
    $User = ([string]$script:UI.txtAdUser.Text).Trim()

    if ($User -notmatch '^[A-Za-z0-9\.\-_\$@]{1,64}$') {
        Add-Output 'txtAdOutput' 'Enter a valid account name (sAMAccountName), for example: jsmith'
        return
    }

    [void](Invoke-AppTask -Name 'AdLookup' -Worker 'Invoke-WorkerAdLookup' -Box 'txtAdOutput' -Title ('Directory lookup ' + $User) `
        -Arguments @{ User = $User } -Buttons $script:DomainButtons -Group 'DomainTool')
}

function Start-UsersRefresh {
    [void](Start-AppOperation -Name 'Users' -Worker 'Invoke-WorkerLocalUsers' -OnComplete $script:UsersComplete `
        -Buttons @('btnUsersRefresh') -Group 'UserList' -StatusText 'Reading local accounts...')
}

function Start-ToggleUser {
    if (-not (Test-AdminOrWarn 'Enable / disable account')) { return }

    $Row = Get-SelectedRow 'dgUsers'
    if ($null -eq $Row) { Show-AppMessage 'Select a local account first.' 'Accounts' 'Information'; return }

    $Name    = [string]$Row['Name']
    $Enabled = ([string]$Row['Enabled'] -eq 'Yes')

    if ($Enabled -and $Name -ieq $env:USERNAME) {
        Show-AppMessage 'You cannot disable the account you are currently signed in with.' 'Accounts' 'Warning'
        return
    }

    $Verb = 'Enable'
    if ($Enabled) { $Verb = 'Disable' }

    if (-not (Confirm-AppAction ("{0} the local account '{1}'?" -f $Verb, $Name) 'Confirm account change' -Force)) { return }

    [void](Invoke-AppTask -Name 'UserToggle' -Worker 'Invoke-WorkerUserToggle' -Box 'txtAdOutput' -Title ('{0} account {1}' -f $Verb, $Name) `
        -Arguments @{ Name = $Name; Enable = (-not $Enabled) } -Buttons $script:UserButtons -Group 'UserAction' `
        -After { param($Result, $Extra) Start-UsersRefresh })
}

function Start-ResetPassword {
    if (-not (Test-AdminOrWarn 'Reset password')) { return }

    $Row = Get-SelectedRow 'dgUsers'
    if ($null -eq $Row) { Show-AppMessage 'Select a local account first.' 'Accounts' 'Information'; return }

    $Name   = [string]$Row['Name']
    $Secure = Show-PasswordDialog -Title 'Reset password' -Prompt ("Enter the new password for the local account '{0}':" -f $Name)

    if ($null -eq $Secure) { return }

    [void](Invoke-AppTask -Name 'UserPassword' -Worker 'Invoke-WorkerUserPassword' -Box 'txtAdOutput' -Title ('Reset password for ' + $Name) `
        -Arguments @{ Name = $Name; Password = $Secure } -Buttons $script:UserButtons -Group 'UserAction')
}

# ---- 8.6a Remote computers ----

$script:RemoteButtons = @('btnRemoteTest', 'btnRemoteInfo', 'btnRemoteUsers', 'btnRemoteCommand', 'btnRemoteGpupdate', 'btnRemoteRestart', 'btnRemoteShutdown', 'btnRemoteAbort', 'btnRemoteTrust', 'btnRemoteEnable')

function Get-RemoteHost {
    $HostName = ([string]$script:UI.txtRemoteHost.Text).Trim()

    if ($HostName -notmatch '^[A-Za-z0-9\.\-]{1,253}$') {
        Show-AppMessage 'Enter a valid computer name or IP address first.' 'Remote computers' 'Information'
        return $null
    }

    return $HostName
}

function Start-RemoteTask {
    param(
        [string]$Task,
        [string]$Title,
        [string]$Confirm = '',
        [string]$Code = ''
    )

    $HostName = Get-RemoteHost
    if ($null -eq $HostName) { return }

    if ($Confirm) {
        if (-not (Confirm-AppAction ($Confirm -f $HostName) 'Remote computers' -Force)) { return }
    }

    [void](Invoke-AppTask -Name ('Remote' + $Task) -Worker 'Invoke-WorkerRemote' -Box 'txtRemoteOutput' -Title ('{0}: {1}' -f $Title, $HostName) `
        -Arguments @{ Computer = $HostName; Task = $Task; Code = $Code } -Buttons $script:RemoteButtons -Group 'Remote')
}

function Start-RemoteCommand {
    $Code = [string]$script:UI.txtRemoteCode.Text
    if ([string]::IsNullOrWhiteSpace($Code)) { Show-AppMessage 'Write the PowerShell command first.' 'Remote computers' 'Information'; return }

    Start-RemoteTask -Task 'command' -Title 'Remote command' -Code $Code `
        -Confirm "Run this command on {0}?`n`nIt runs with your Windows account and can change the remote PC."
}

function Start-RemoteTrust {
    if (-not (Test-AdminOrWarn 'Change TrustedHosts')) { return }
    Start-RemoteTask -Task 'trust' -Title 'Add to TrustedHosts' -Confirm 'Add {0} to the TrustedHosts list of this PC? Only do this for PCs you trust.'
}

function Start-RemoteEnable {
    if (-not (Test-AdminOrWarn 'Enable PowerShell remoting')) { return }
    if (-not (Confirm-AppAction 'Enable PowerShell remoting on THIS PC? It opens the WinRM service for administrator accounts.' 'Remote computers' -Force)) { return }

    [void](Invoke-AppTask -Name 'RemoteEnable' -Worker 'Invoke-WorkerEnableRemoting' -Box 'txtRemoteOutput' -Title 'Enable remoting on this PC' `
        -Buttons $script:RemoteButtons -Group 'Remote')
}

function Open-RemoteShare {
    $HostName = Get-RemoteHost
    if ($null -eq $HostName) { return }
    try { Start-Process -FilePath 'explorer.exe' -ArgumentList ('\\' + $HostName + '\c$') } catch { Show-AppMessage $_.Exception.Message 'Remote computers' 'Warning' }
}

function Start-RemoteDesktop {
    $HostName = Get-RemoteHost
    if ($null -eq $HostName) { return }
    try { Start-Process -FilePath 'mstsc.exe' -ArgumentList ('/v:' + $HostName) } catch { Show-AppMessage $_.Exception.Message 'Remote computers' 'Warning' }
}

function Start-RemoteAssistance {
    $HostName = Get-RemoteHost
    if ($null -eq $HostName) { return }
    try { Start-Process -FilePath 'msra.exe' -ArgumentList ('/offerra ' + $HostName) } catch { Show-AppMessage $_.Exception.Message 'Remote computers' 'Warning' }
}

# ---- 8.7 Windows Optimizer ----

$script:CatalogJson = $null

$script:CatalogData = $null

$script:OptSelected = @{}

$script:OptStatus   = @{}

$script:OptButtons  = @('btnOptApply', 'btnOptUndo', 'btnOptStatus')

$script:OptStatusComplete = {
    param($Result, $Context)

    if ($Result.Ok -and $null -ne $Result.Data) {
        foreach ($Key in @($Result.Data.Keys)) { $script:OptStatus[[string]$Key] = [string]$Result.Data[$Key] }
        Update-OptGrid
        Set-Status 'Status refreshed.'
    }
    else { Add-Output 'txtOptOutput' ('Status check failed: ' + $Result.Message) }
}

function Get-Catalog {
    if ($null -ne $script:CatalogData) { return $script:CatalogData }

    $Json = $script:CatalogJson

    if ([string]::IsNullOrWhiteSpace($Json)) {
        $File = Join-Path $script:AppRoot 'Core\Catalog.json'
        if (-not (Test-Path -LiteralPath $File)) { throw "Catalog file not found: $File" }
        $Json = Get-Content -LiteralPath $File -Raw -Encoding UTF8
    }

    $script:CatalogData = ConvertFrom-Json -InputObject $Json
    return $script:CatalogData
}

function New-SelectableView {
    # Builds a DataView with a real boolean "Selected" column (for the check boxes) plus text columns.
    param(
        $Rows,
        [string[]]$Columns,
        [switch]$WithIcon     # adds an "Icon" image column from each row's base64 PNG "IconData"
    )

    $Table = New-Object System.Data.DataTable
    [void]$Table.Columns.Add('Selected', [bool])
    if ($WithIcon) { [void]$Table.Columns.Add('Icon', [string]) }
    foreach ($Column in $Columns) { [void]$Table.Columns.Add($Column, [string]) }

    foreach ($Item in @($Rows)) {
        if ($null -eq $Item) { continue }

        $Row = $Table.NewRow()
        $Row['Selected'] = [bool]$Item.Selected

        if ($WithIcon) {
            # WPF converts a file path string to an image by itself, so the icon is written once to a cache folder
            $IconPath = ''
            try {
                $B64 = [string]$Item.IconData
                if ($B64) {
                    $Dir = Join-Path ([System.IO.Path]::GetTempPath()) 'ITHelpDeskPro-icons'
                    if (-not (Test-Path -LiteralPath $Dir)) { [void](New-Item -ItemType Directory -Path $Dir -Force) }
                    $Safe = ([string]$Item.Id) -replace '[^A-Za-z0-9._-]', '_'
                    $IconPath = Join-Path $Dir ($Safe + '.png')
                    if (-not (Test-Path -LiteralPath $IconPath)) { [System.IO.File]::WriteAllBytes($IconPath, [Convert]::FromBase64String($B64)) }
                }
            } catch { $IconPath = '' }
            $Row['Icon'] = $IconPath
        }

        foreach ($Column in $Columns) {
            $Value = $null
            if ($Item.PSObject.Properties[$Column]) { $Value = $Item.$Column }
            $Row[$Column] = [string]$Value
        }

        $Table.Rows.Add($Row)
    }

    return , $Table.DefaultView
}

function Get-OptGroup {
    if ($script:UI.rbOptPrefs.IsChecked -eq $true)    { return 'Preferences' }
    if ($script:UI.rbOptAdvanced.IsChecked -eq $true) { return 'Advanced' }
    if ($script:UI.rbOptFeatures.IsChecked -eq $true) { return 'Features' }
    if ($script:UI.rbOptDebloat.IsChecked -eq $true)  { return 'Debloat' }
    return 'Essential'
}

function Get-OptItems {
    param([string]$Group)

    $Catalog = Get-Catalog

    if ($Group -eq 'Debloat') { return @($Catalog.debloat) }

    return @($Catalog.tweaks | Where-Object { $_.group -eq $Group })
}

function Save-OptSelection {
    $View = $script:OptView
    if ($null -eq $View) { return }

    foreach ($Row in @($View.Table.Rows)) {
        $Id = [string]$Row['Id']
        if ([bool]$Row['Selected']) { $script:OptSelected[$Id] = $true }
        elseif ($script:OptSelected.ContainsKey($Id)) { $script:OptSelected.Remove($Id) }
    }
}

function Update-OptGrid {
    Save-OptSelection

    $Rows = foreach ($Item in (Get-OptItems (Get-OptGroup))) {
        $Status = '-'
        if ($script:OptStatus.ContainsKey([string]$Item.id)) { $Status = [string]$script:OptStatus[[string]$Item.id] }

        [pscustomobject]@{
            Selected    = $script:OptSelected.ContainsKey([string]$Item.id)
            Id          = [string]$Item.id
            Name        = [string]$Item.name
            Status      = $Status
            Description = [string]$Item.desc
        }
    }

    $script:OptView = New-SelectableView $Rows @('Id', 'Name', 'Status', 'Description')
    $script:UI.dgOptimizer.ItemsSource = $script:OptView
}

function Get-SelectedOptItems {
    Save-OptSelection

    $Catalog = Get-Catalog
    $Found = New-Object System.Collections.Generic.List[object]

    foreach ($Item in @($Catalog.tweaks)) { if ($script:OptSelected.ContainsKey([string]$Item.id)) { $Found.Add($Item) } }
    foreach ($Item in @($Catalog.debloat)) { if ($script:OptSelected.ContainsKey([string]$Item.id)) { $Found.Add($Item) } }

    return $Found.ToArray()
}

function Start-OptStatus {
    $Items = @(Get-OptItems (Get-OptGroup))

    [void](Start-AppOperation -Name 'OptStatus' -Worker 'Invoke-WorkerCatalogStatus' -Arguments @{ Items = $Items } `
        -OnComplete $script:OptStatusComplete -Buttons $script:OptButtons -Group 'Optimizer' -StatusText 'Checking current state...')
}

function Start-OptRun {
    param([string]$Mode)

    if (-not (Test-AdminOrWarn 'Windows Optimizer')) { return }

    $Items = @(Get-SelectedOptItems)

    if ($Items.Count -eq 0) { Show-AppMessage 'Tick at least one item first.' 'Windows Optimizer' 'Information'; return }

    $Names = @($Items | Select-Object -First 15 | ForEach-Object { '- ' + [string]$_.name })
    if ($Items.Count -gt 15) { $Names += ('... and {0} more' -f ($Items.Count - 15)) }

    $Caution = @($Items | Where-Object { $_.group -eq 'Advanced' -or $_.group -eq 'Debloat' }).Count

    $Verb = 'Apply'
    if ($Mode -eq 'undo') { $Verb = 'Undo' }

    $Text = "{0} {1} item(s)?`n`n{2}" -f $Verb, $Items.Count, ($Names -join "`n")
    if ($Caution -gt 0 -and $Mode -ne 'undo') { $Text += "`n`n$Caution item(s) are in the Advanced / Remove Apps groups and change deeper parts of Windows. A restart may be needed." }

    if (-not (Confirm-AppAction $Text ($Verb + ' changes') -Force)) { return }

    [void](Invoke-AppTask -Name 'OptRun' -Worker 'Invoke-WorkerCatalogApply' -Box 'txtOptOutput' -Title ($Verb + ' Windows Optimizer items') `
        -Arguments @{ Items = $Items; Mode = $Mode; RestorePoint = [bool]$script:Settings.CreateRestorePoint } `
        -Buttons $script:OptButtons -Group 'Optimizer' `
        -After { param($Result, $Extra) Start-OptStatus; & $script:AfterRestartPrompt $Result $Extra })
}

function Set-OptPreset {
    param([string]$Preset)

    $Ids = @((Get-Catalog).presets.$Preset)

    Save-OptSelection
    foreach ($Id in $Ids) { $script:OptSelected[[string]$Id] = $true }

    $script:OptView = $null   # the grid is rebuilt from the selection, not saved back over it
    Update-OptGrid
    Set-Status ("Preset '{0}' selected ({1} items). Check the Essential / Preferences / Advanced tabs, then press Apply." -f $Preset, $Ids.Count)
}

function Clear-OptSelection {
    $script:OptSelected = @{}
    $script:OptView = $null
    Update-OptGrid
}

# ---- 8.8 Install programs (winget) ----

$script:AppSelected = @{}

$script:AppView = $null

$script:AppButtons = @('btnAppInstall', 'btnAppUninstall', 'btnAppUpgrade', 'btnAppAddLocal', 'btnAppRemoveLocal')

# ---- local programs (installers the user already owns: Office, AutoCAD, ...) ----

function Get-LocalAppsFile {
    return (Join-Path (Get-AppStoragePaths).Config 'LocalApps.json')
}

function Read-LocalApps {
    $File = Get-LocalAppsFile
    if (-not (Test-Path -LiteralPath $File)) { return @() }

    try {
        $Raw = Get-Content -LiteralPath $File -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($Raw)) { return @() }
        $Out = @()
        foreach ($Item in @(ConvertFrom-Json -InputObject $Raw)) {
            if ($null -ne $Item -and $Item.id -and $Item.path) { $Out += $Item }
        }
        return $Out
    }
    catch {
        Write-AppLog -Level ERROR -Source 'Programs' -Message ('Could not read LocalApps.json: ' + $_.Exception.Message)
        throw 'LocalApps.json could not be read, so nothing was changed. Fix or delete it in the Config folder.'
    }
}

function Write-LocalApps {
    param($Items)

    $File = Get-LocalAppsFile
    $Dir = Split-Path -Parent $File
    if (-not (Test-Path -LiteralPath $Dir)) { [void](New-Item -ItemType Directory -Path $Dir -Force) }
    if (Test-Path -LiteralPath $File) { Copy-Item -LiteralPath $File -Destination ($File + '.bak') -Force }

    $Json = '[]'
    if (@($Items).Count -gt 0) { $Json = ConvertTo-Json -InputObject @($Items) -Depth 4 }
    [System.IO.File]::WriteAllText($File, $Json, (New-Object System.Text.UTF8Encoding($true)))
}

function Get-AllApps {
    # the built-in catalog plus the user's own local programs
    $All = @()
    foreach ($App in @((Get-Catalog).apps)) { $All += $App }

    try {
        foreach ($L in @(Read-LocalApps)) {
            $All += [pscustomobject]@{ id = [string]$L.id; name = [string]$L.name; cat = 'My Programs'; desc = [string]$L.desc; icon = '' }
        }
    }
    catch { Write-AppLog -Level WARN -Source 'Programs' -Message $_.Exception.Message }

    return $All
}

function Show-LocalAppDialog {
    $Xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Add Local Program" Width="620" SizeToContent="Height" WindowStartupLocation="CenterOwner"
        ResizeMode="NoResize" Background="#1E2430" Foreground="#E6EAF2">
  <StackPanel Margin="18">
    <TextBlock Text="Program name" Margin="0,0,0,4"/>
    <TextBox x:Name="dName" Height="30" Margin="0,0,0,10"/>
    <TextBlock Text="Installer file (.exe / .msi / .bat / .cmd)" Margin="0,0,0,4"/>
    <DockPanel Margin="0,0,0,10">
      <Button x:Name="dBrowse" Content="Browse..." Width="90" Height="30" DockPanel.Dock="Right" Margin="8,0,0,0"/>
      <TextBox x:Name="dPath" Height="30"/>
    </DockPanel>
    <TextBlock Text="Silent arguments (leave empty for .msi to use /qn /norestart)" Margin="0,0,0,4"/>
    <TextBox x:Name="dArgs" Height="30" Margin="0,0,0,10"/>
    <TextBlock Text="Description (optional)" Margin="0,0,0,4"/>
    <TextBox x:Name="dDesc" Height="30" Margin="0,0,0,14"/>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
      <Button x:Name="dOk" Content="Save" Width="100" Height="32" Margin="0,0,8,0" IsDefault="True"/>
      <Button x:Name="dCancel" Content="Cancel" Width="100" Height="32" IsCancel="True"/>
    </StackPanel>
  </StackPanel>
</Window>
'@
    $Win = [System.Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader ([xml]$Xaml)))
    if ($null -ne $script:Window) { $Win.Owner = $script:Window }

    $Name = $Win.FindName('dName'); $PathBox = $Win.FindName('dPath'); $ArgBox = $Win.FindName('dArgs'); $DescBox = $Win.FindName('dDesc')
    $Holder = @{ Value = $null }

    $Win.FindName('dBrowse').Add_Click({
        $D = New-Object Microsoft.Win32.OpenFileDialog
        $D.Title = 'Choose the installer'
        $D.Filter = 'Installers|*.exe;*.msi;*.bat;*.cmd|All files|*.*'
        if ($D.ShowDialog() -eq $true) {
            $PathBox.Text = $D.FileName
            if ($Name.Text.Trim() -eq '') { $Name.Text = [IO.Path]::GetFileNameWithoutExtension($D.FileName) }
        }
    }.GetNewClosure())

    $Win.FindName('dOk').Add_Click({
        if ($Name.Text.Trim() -eq '' -or $PathBox.Text.Trim() -eq '') {
            [void][System.Windows.MessageBox]::Show($Win, 'Enter the name and choose the installer file.', 'Add Local Program')
            return
        }
        $Holder.Value = @{ Name = $Name.Text.Trim(); Path = $PathBox.Text.Trim().Trim('"'); Args = $ArgBox.Text.Trim(); Desc = $DescBox.Text.Trim() }
        $Win.DialogResult = $true
    }.GetNewClosure())

    [void]$Win.ShowDialog()
    return $Holder.Value
}

function Add-LocalApp {
    $R = Show-LocalAppDialog
    if ($null -eq $R) { return }

    try { $Items = @(Read-LocalApps) } catch { Show-AppMessage $_.Exception.Message 'Add Local Program' 'Warning'; return }

    $Slug = ($R.Name.ToLowerInvariant() -replace '[^a-z0-9]+', '-').Trim('-')
    if ($Slug -eq '') { $Slug = 'app' }
    $Id = 'local.' + $Slug
    $N = 2
    while (@($Items | Where-Object { [string]$_.id -eq $Id }).Count -gt 0) { $Id = 'local.{0}-{1}' -f $Slug, $N; $N++ }

    $Desc = $R.Desc
    if ($Desc -eq '') { $Desc = 'Local installer: ' + $R.Path }

    $Items += [pscustomobject]@{ id = $Id; name = $R.Name; path = $R.Path; args = $R.Args; desc = $Desc }
    Write-LocalApps $Items
    Update-AppGrid
    Show-AppMessage ("'{0}' was added under the category 'My Programs'. Tick it and press Install Selected." -f $R.Name) 'Add Local Program' 'Information'
}

function Remove-LocalApp {
    Save-AppSelection
    $Ids = @($script:AppSelected.Keys | Where-Object { ([string]$_).StartsWith('local.') })

    if ($Ids.Count -eq 0) { Show-AppMessage "Tick one or more programs from the 'My Programs' category first." 'Remove Local Program' 'Information'; return }
    if (-not (Confirm-AppAction ("Remove {0} local program(s) from the list? (the installer files are not deleted)" -f $Ids.Count) 'Remove Local Program')) { return }

    try { $Items = @(Read-LocalApps) } catch { Show-AppMessage $_.Exception.Message 'Remove Local Program' 'Warning'; return }

    $Keep = @($Items | Where-Object { $Ids -notcontains [string]$_.id })
    Write-LocalApps $Keep
    foreach ($Id in $Ids) { $script:AppSelected.Remove($Id) }
    Update-AppGrid
}

function Update-AppGrid {
    if ($null -ne $script:AppView) { Save-AppSelection }

    $Rows = foreach ($App in @(Get-AllApps)) {
        [pscustomobject]@{
            Selected    = $script:AppSelected.ContainsKey([string]$App.id)
            Id          = [string]$App.id
            Name        = [string]$App.name
            Category    = [string]$App.cat
            Description = [string]$App.desc
            IconData    = [string]$App.icon
        }
    }

    try {
        $script:AppView = New-SelectableView $Rows @('Id', 'Name', 'Category', 'Description') -WithIcon
    } catch {
        # icons are cosmetic: never let them hide the program list
        $script:AppView = New-SelectableView $Rows @('Id', 'Name', 'Category', 'Description')
    }
    $script:UI.dgApps.ItemsSource = $script:AppView
    Update-AppFilter
}

function Save-AppSelection {
    foreach ($Row in @($script:AppView.Table.Rows)) {
        $Id = [string]$Row['Id']
        if ([bool]$Row['Selected']) { $script:AppSelected[$Id] = $true }
        elseif ($script:AppSelected.ContainsKey($Id)) { $script:AppSelected.Remove($Id) }
    }
}

function Update-AppFilter {
    if ($null -eq $script:AppView) { return }

    $Text = ([string]$script:UI.txtAppSearch.Text).Trim() -replace "[\[\]\*%']", ''

    if ($Text -eq '') { $script:AppView.RowFilter = '' }
    else { $script:AppView.RowFilter = "Name LIKE '%$Text%' OR Category LIKE '%$Text%' OR Description LIKE '%$Text%'" }
}

function Start-AppRun {
    param([string]$Mode)

    if (-not (Test-AdminOrWarn 'Install programs')) { return }

    $Ids = @()
    $Names = @()

    if ($Mode -ne 'upgrade') {
        Save-AppSelection

        foreach ($App in @(Get-AllApps)) {
            if ($script:AppSelected.ContainsKey([string]$App.id)) { $Ids += [string]$App.id; $Names += ('- ' + [string]$App.name) }
        }

        if ($Ids.Count -eq 0) { Show-AppMessage 'Tick at least one program first.' 'Install programs' 'Information'; return }
    }

    switch ($Mode) {
        'install'   { $Question = "Install {0} program(s)?`n`n{1}" -f $Ids.Count, (($Names | Select-Object -First 20) -join "`n") }
        'uninstall' { $Question = "UNINSTALL {0} program(s)?`n`n{1}" -f $Ids.Count, (($Names | Select-Object -First 20) -join "`n") }
        default     { $Question = 'Update all installed programs that have a newer version? This can take a long time.' }
    }

    if (-not (Confirm-AppAction $Question 'Confirm programs' -Force)) { return }

    $LocalTable = @{}
    try { foreach ($L in @(Read-LocalApps)) { $LocalTable[[string]$L.id] = @{ Name = [string]$L.name; Path = [string]$L.path; Args = [string]$L.args } } } catch { }

    [void](Invoke-AppTask -Name 'AppRun' -Worker 'Invoke-WorkerWingetRun' -Box 'txtAppOutput' -Title ('Programs: ' + $Mode) `
        -Arguments @{ Mode = $Mode; Ids = $Ids; Local = $LocalTable; AppRoot = [string]$script:AppRoot } -Buttons $script:AppButtons -Group 'Programs')
}

function Clear-AppSelection {
    $script:AppSelected = @{}
    $script:AppView = $null
    Update-AppGrid
}

# ---- 8.9 Windows Tweaks ----

function Start-KeyboardFix {
    param([string]$Mode)

    if (-not (Test-AdminOrWarn 'Keyboard layout fix')) { return }

    $Label = 'apply the Alt + Shift keyboard fix'
    if ($Mode -eq 'revert') { $Label = 'revert the keyboard fix to the Windows default' }

    if (-not (Confirm-AppAction ("Do you want to {0}? This edits a keyboard-layout registry value and needs a sign-out or restart." -f $Label) 'Confirm keyboard change')) { return }

    [void](Invoke-AppTask -Name 'Keyboard' -Worker 'Invoke-WorkerKeyboardFix' -Box 'txtTweaksOutput' -Title 'Keyboard fix' `
        -Arguments @{ Mode = $Mode; RestorePoint = [bool]$script:Settings.CreateRestorePoint } `
        -Buttons @('btnKbApply', 'btnKbRevert') -Group 'Tweaks' -After $script:AfterRestartPrompt)
}

function Start-EditionInfo {
    [void](Invoke-AppTask -Name 'EditionInfo' -Worker 'Invoke-WorkerEditionInfo' -Box 'txtTweaksOutput' -Title 'Windows edition' `
        -Buttons @('btnEditionInfo', 'btnEditionPro') -Group 'Tweaks')
}

function Start-EditionPro {
    if (-not (Test-AdminOrWarn 'Switch to Windows Pro')) { return }

    $Message = "Switch this Windows Home edition to Pro?`
`
This uses Microsoft's generic Pro key. It changes the edition only and does NOT activate Windows. The PC restarts during the upgrade, so save your work first."

    if (-not (Confirm-AppAction $Message 'Switch to Windows Pro' -Force)) { return }

    [void](Invoke-AppTask -Name 'EditionPro' -Worker 'Invoke-WorkerEditionPro' -Box 'txtTweaksOutput' -Title 'Switch to Pro' `
        -Arguments @{ RestorePoint = [bool]$script:Settings.CreateRestorePoint } -Buttons @('btnEditionInfo', 'btnEditionPro') -Group 'Tweaks')
}

function Start-OfficeChannel {
    if (-not (Test-AdminOrWarn 'Fix Office update channel')) { return }

    if (-not (Confirm-AppAction "Remove the Office update-channel policy keys?`
`
Close Office apps first. Restart Windows afterwards, then run Office setup again." 'Confirm Office fix')) { return }

    [void](Invoke-AppTask -Name 'OfficeChannel' -Worker 'Invoke-WorkerOfficeChannel' -Box 'txtTweaksOutput' -Title 'Office update channel fix' `
        -Arguments @{ RestorePoint = [bool]$script:Settings.CreateRestorePoint } -Buttons @('btnOfficeChannel') -Group 'Tweaks' -After $script:AfterRestartPrompt)
}

function Start-OutlookOst {
    param([string]$Mode)

    if (@(Get-Process -Name OUTLOOK -ErrorAction SilentlyContinue).Count -gt 0) {
        Show-AppMessage 'Outlook is running. Close Outlook first, then try again.' 'Outlook is open' 'Warning'
        return
    }

    $Gb = 0

    if ($Mode -ne 'revert') {
        if (-not [int]::TryParse(([string]$script:UI.txtOstGb.Text).Trim(), [ref]$Gb) -or $Gb -lt 5 -or $Gb -gt 1000) {
            Show-AppMessage 'Enter the size in GB as a whole number between 5 and 1000.' 'Outlook size' 'Warning'
            return
        }
    }

    $Label = ('Set the Outlook OST/PST size limit to {0} GB?' -f $Gb)
    if ($Mode -eq 'revert') { $Label = 'Restore the default Outlook OST/PST size limit?' }

    if (-not (Confirm-AppAction $Label 'Confirm Outlook change')) { return }

    [void](Invoke-AppTask -Name 'OutlookOst' -Worker 'Invoke-WorkerOutlookOst' -Box 'txtTweaksOutput' -Title 'Outlook OST limit' `
        -Arguments @{ Mode = $Mode; MaxGb = $Gb } -Buttons @('btnOstApply', 'btnOstRevert') -Group 'Tweaks')
}

function Start-ActivationStatus {
    [void](Invoke-AppTask -Name 'ActStatus' -Worker 'Invoke-WorkerActivationStatus' -Box 'txtTweaksOutput' -Title 'Activation status' `
        -Buttons @('btnActStatus') -Group 'Tweaks')
}

function Start-WmiRepair {
    if (-not (Test-AdminOrWarn 'Check / repair WMI')) { return }
    if (-not (Confirm-AppAction 'Check the WMI repository and try a safe repair if it is damaged? The WMI service is stopped briefly.' 'WMI repair')) { return }

    [void](Invoke-AppTask -Name 'WmiRepair' -Worker 'Invoke-WorkerWmiCheck' -Box 'txtTweaksOutput' -Title 'WMI check / repair' `
        -Buttons @('btnWmiRepair') -Group 'Tweaks')
}

function Start-NtpFix {
    if (-not (Test-AdminOrWarn 'Time server')) { return }
    if (-not (Confirm-AppAction 'Replace the Windows time server with pool.ntp.org and resync the clock?' 'Time server')) { return }

    [void](Invoke-AppTask -Name 'NtpFix' -Worker 'Invoke-WorkerNtpFix' -Box 'txtTweaksOutput' -Title 'Time server' `
        -Buttons @('btnNtpFix') -Group 'Tweaks')
}

function Start-PowerPlan {
    param([string]$Mode)

    if (-not (Test-AdminOrWarn 'Power plan')) { return }

    $Question = 'Add and activate the Ultimate Performance power plan? (Not recommended for laptops on battery.)'
    if ($Mode -eq 'off') { $Question = 'Reset all power plans to the Windows defaults? Custom plans are removed.' }

    if (-not (Confirm-AppAction $Question 'Power plan')) { return }

    [void](Invoke-AppTask -Name 'PowerPlan' -Worker 'Invoke-WorkerPowerPlan' -Box 'txtTweaksOutput' -Title 'Power plan' `
        -Arguments @{ Mode = $Mode } -Buttons @('btnUltPerfOn', 'btnUltPerfOff') -Group 'Tweaks')
}

function Update-PanelButtons {
    $Panel = $script:UI['wpPanels']

    if ($null -eq $Panel -or $Panel.Children.Count -gt 0) { return }

    foreach ($Item in @((Get-Catalog).panels)) {
        $Button = New-Object System.Windows.Controls.Button
        $Button.Content = [string]$Item.name
        $Button.Tag     = [string]$Item.cmd
        $Button.Height  = 32
        $Button.Margin  = New-Object System.Windows.Thickness(0, 0, 8, 8)
        $Button.Padding = New-Object System.Windows.Thickness(14, 0, 14, 0)
        $Button.Background = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString('#414957'))

        $Button.Add_Click({
            param($Sender, $E)

            try {
                $Command = [string]$Sender.Tag

                if ($Command -match "^Start-Process\s+'([^']+)'$") { Start-Process -FilePath 'explorer.exe' -ArgumentList $Matches[1] }
                else { Start-Process -FilePath $Command }
            }
            catch { Set-Status ('Could not open the panel: ' + $_.Exception.Message) }
        })

        [void]$Panel.Children.Add($Button)
    }
}

function Update-TweakCommandButtons {
    $Panel = $script:UI['wpTweakCommands']
    if ($null -eq $Panel) { return }

    $Panel.Children.Clear()

    try { $Saved = @(Read-CustomCommands | Sort-Object Name) }
    catch { return }

    if ($Saved.Count -eq 0) {
        $Hint = New-Object System.Windows.Controls.TextBlock
        $Hint.Text = 'No saved commands yet. Add one from the Custom Commands page and it will appear here.'
        $Hint.Foreground = [System.Windows.Media.Brushes]::Gray
        [void]$Panel.Children.Add($Hint)
        return
    }

    foreach ($Item in $Saved) {
        $Button = New-Object System.Windows.Controls.Button
        $Button.Content = [string]$Item.Name
        $Button.Tag     = [string]$Item.Code
        $Button.Height  = 32
        $Button.Margin  = New-Object System.Windows.Thickness(0, 0, 8, 8)
        $Button.Padding = New-Object System.Windows.Thickness(14, 0, 14, 0)
        $Button.ToolTip = (([string]$Item.Code) -replace '\s+', ' ').Trim()

        $Button.Add_Click({
            param($Sender, $E)
            try { Start-CustomCommandCode -Title ([string]$Sender.Content) -Code ([string]$Sender.Tag) -Box 'txtTweaksOutput' -Group 'Tweaks' -NoButtons }
            catch { Set-Status ('Error: ' + $_.Exception.Message) }
        })

        [void]$Panel.Children.Add($Button)
    }
}

# ---- 8.10 Custom commands ----

$script:EditingCommand = ''

function Get-CustomCommandFile {
    return (Join-Path (Get-AppStoragePaths).Config 'CustomCommands.json')
}

function Read-CustomCommands {
    $File = Get-CustomCommandFile

    if (-not (Test-Path -LiteralPath $File)) { return @() }

    try {
        $Raw = Get-Content -LiteralPath $File -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($Raw)) { return @() }
        # Windows PowerShell 5.1 returns a JSON array as ONE object when piped, so unroll it explicitly
        # (otherwise several saved commands collapse into a single entry and get lost on the next save).
        $Parsed = ConvertFrom-Json -InputObject $Raw
        $List   = New-Object System.Collections.Generic.List[object]
        foreach ($Entry in $Parsed) { if ($null -ne $Entry -and $Entry.Name) { $List.Add($Entry) } }
        return $List.ToArray()
    }
    catch {
        Write-AppLog -Level ERROR -Source 'Commands' -Message ('Could not read CustomCommands.json: ' + $_.Exception.Message)
        throw 'CustomCommands.json could not be read, so nothing was changed. A copy of the last good file is CustomCommands.json.bak in the Config folder.'
    }
}

function Write-CustomCommands {
    param($Items)

    $File = Get-CustomCommandFile
    $Json = ConvertTo-Json -InputObject @($Items) -Depth 4

    # Safety copy of the previous file, so a saved command can never be lost by a failed write.
    if (Test-Path -LiteralPath $File) { Copy-Item -LiteralPath $File -Destination ($File + '.bak') -Force -ErrorAction SilentlyContinue }

    [System.IO.File]::WriteAllText($File, $Json, (New-Object System.Text.UTF8Encoding($true)))
}

function Update-CommandList {
    try { $Saved = @(Read-CustomCommands) }
    catch { Set-Status $_.Exception.Message; return }

    $Rows = foreach ($Item in @($Saved | Sort-Object Name)) {
        $Line = (([string]$Item.Code) -replace '\s+', ' ').Trim()
        if ($Line.Length -gt 120) { $Line = $Line.Substring(0, 117) + '...' }

        [pscustomobject]@{ Name = [string]$Item.Name; Preview = $Line; Saved = [string]$Item.Saved }
    }

    $script:UI.dgCommands.ItemsSource = ConvertTo-DataView $Rows @('Name', 'Preview', 'Saved')
    Update-TweakCommandButtons
}

function Get-SelectedCommand {
    $Row = Get-SelectedRow 'dgCommands'

    if ($null -eq $Row) {
        Show-AppMessage 'Select a saved command first.' 'Custom commands' 'Information'
        return $null
    }

    $Found = @(Read-CustomCommands | Where-Object { [string]$_.Name -eq [string]$Row['Name'] })

    if ($Found.Count -eq 0) { return $null }

    return $Found[0]
}

function Save-CustomCommand {
    $Name = ([string]$script:UI.txtCmdName.Text).Trim()
    $Code = [string]$script:UI.txtCmdCode.Text

    if ([string]::IsNullOrWhiteSpace($Name)) { Show-AppMessage 'Enter a name for the command.' 'Custom commands' 'Information'; return }
    if ($Name.Length -gt 80)                 { Show-AppMessage 'The name is too long (80 characters maximum).' 'Custom commands' 'Information'; return }
    if ([string]::IsNullOrWhiteSpace($Code)) { Show-AppMessage 'Enter the PowerShell code to save.' 'Custom commands' 'Information'; return }

    try { $All = @(Read-CustomCommands) }
    catch { Show-AppMessage $_.Exception.Message 'Custom commands' 'Error'; return }

    # Keep every other command; when editing, the original entry is replaced (this also allows renaming).
    $Items = @($All | Where-Object { [string]$_.Name -ne $Name -and [string]$_.Name -ne $script:EditingCommand })
    $Overwrites = (@($All | Where-Object { [string]$_.Name -eq $Name }).Count -gt 0) -and ($Name -ne $script:EditingCommand)

    if ($Overwrites -and -not (Confirm-AppAction ("A command named '{0}' already exists. Replace it?" -f $Name) 'Replace command' -Force)) { return }

    $Items += [pscustomobject]@{ Name = $Name; Code = $Code; Saved = (Get-Date -Format 'yyyy-MM-dd HH:mm') }

    try {
        Write-CustomCommands $Items
        $script:EditingCommand = ''
        Write-AppLog -Source 'Commands' -Message ('Saved custom command: ' + $Name)
        Update-CommandList
        Set-Status ("Command '{0}' saved." -f $Name)
    }
    catch { Show-AppMessage ('Could not save the command:' + "`n" + $_.Exception.Message) 'Custom commands' 'Error' }
}

function Start-CustomCommandCode {
    param(
        [string]$Title,
        [string]$Code,
        [string]$Box = 'txtCmdOutput',
        [string]$Group = 'Commands',
        [switch]$NoButtons
    )

    if ([string]::IsNullOrWhiteSpace($Code)) { Show-AppMessage 'There is no code to run.' 'Custom commands' 'Information'; return }

    $Shown = $Code.Trim()
    if ($Shown.Length -gt 600) { $Shown = $Shown.Substring(0, 600) + "`n..." }

    $Admin = 'standard user rights'
    if ($script:IsAdmin) { $Admin = 'ADMINISTRATOR rights' }

    $Hint = ''
    if (-not $script:IsAdmin) { $Hint = "`n`nThis session is NOT running as Administrator. Use 'Restart as Administrator' (top of the window) to run it with full rights." }

    if (-not (Confirm-AppAction ("Run '{0}' with {1}?`n`n{2}{3}" -f $Title, $Admin, $Shown, $Hint) 'Run custom command')) { return }

    Write-AppLog -Source 'Commands' -Message ('Run: ' + $Title)

    $Lock = @('btnCmdRun', 'btnCmdRunNow')
    if ($NoButtons) { $Lock = @() }

    [void](Invoke-AppTask -Name 'CustomCommand' -Worker 'Invoke-WorkerCustomCommand' -Box $Box -Title $Title `
        -Arguments @{ Code = $Code } -Buttons $Lock -Group $Group)
}

function Start-SavedCommand {
    $Item = Get-SelectedCommand
    if ($null -eq $Item) { return }

    Start-CustomCommandCode -Title ([string]$Item.Name) -Code ([string]$Item.Code)
}

function Edit-SavedCommand {
    $Item = Get-SelectedCommand
    if ($null -eq $Item) { return }

    $script:UI.txtCmdName.Text = [string]$Item.Name
    $script:UI.txtCmdCode.Text = [string]$Item.Code
    $script:EditingCommand = [string]$Item.Name
    Set-Status ("Editing '{0}'. Change it and press Save Command." -f $Item.Name)
}

function Export-CustomCommands {
    $Items = @(Read-CustomCommands)

    if ($Items.Count -eq 0) { Show-AppMessage 'There are no saved commands to export.' 'Custom commands' 'Information'; return }

    $Dialog = New-Object Microsoft.Win32.SaveFileDialog
    $Dialog.Filter   = 'JSON file (*.json)|*.json'
    $Dialog.FileName = 'CustomCommands-{0}.json' -f (Get-Date -Format 'yyyyMMdd')

    if ($Dialog.ShowDialog() -ne $true) { return }

    try {
        Copy-Item -LiteralPath (Get-CustomCommandFile) -Destination $Dialog.FileName -Force -ErrorAction Stop
        Set-Status ('{0} command(s) exported.' -f $Items.Count)
    }
    catch { Show-AppMessage ('Export failed:' + "`n" + $_.Exception.Message) 'Custom commands' 'Error' }
}

function Import-CustomCommands {
    $Dialog = New-Object Microsoft.Win32.OpenFileDialog
    $Dialog.Filter = 'JSON file (*.json)|*.json'

    if ($Dialog.ShowDialog() -ne $true) { return }

    try {
        $Raw      = Get-Content -LiteralPath $Dialog.FileName -Raw -Encoding UTF8 -ErrorAction Stop
        $Incoming = New-Object System.Collections.Generic.List[object]
        foreach ($Entry in (ConvertFrom-Json -InputObject $Raw)) { if ($Entry.Name -and $Entry.Code) { $Incoming.Add($Entry) } }
        $Incoming = $Incoming.ToArray()

        if ($Incoming.Count -eq 0) { Show-AppMessage 'No valid commands were found in that file.' 'Custom commands' 'Warning'; return }

        # Merge: imported commands replace saved ones with the same name; everything else is kept.
        $Names  = @($Incoming | ForEach-Object { [string]$_.Name })
        $Merged = @(Read-CustomCommands | Where-Object { $Names -notcontains [string]$_.Name }) + $Incoming

        Write-CustomCommands $Merged
        Update-CommandList
        Set-Status ('{0} command(s) imported.' -f $Incoming.Count)
    }
    catch { Show-AppMessage ('Import failed:' + "`n" + $_.Exception.Message) 'Custom commands' 'Error' }
}

function Remove-SavedCommand {
    $Item = Get-SelectedCommand
    if ($null -eq $Item) { return }

    if (-not (Confirm-AppAction ("Delete the saved command '{0}'?" -f $Item.Name) 'Delete command' -Force)) { return }

    try {
        Write-CustomCommands @(Read-CustomCommands | Where-Object { [string]$_.Name -ne [string]$Item.Name })
        Write-AppLog -Source 'Commands' -Message ('Deleted custom command: ' + $Item.Name)
        Update-CommandList
    }
    catch { Show-AppMessage ('Could not delete the command:' + "`n" + $_.Exception.Message) 'Custom commands' 'Error' }
}

# ---- 8.11 Reports and logs ----

function Get-ReportFolder {
    $Paths = Get-AppStoragePaths

    if ($script:UI.rbLogs.IsChecked -eq $true) { return $Paths.Logs }

    return $Paths.Reports
}

function Read-FilePreview {
    param(
        [string]$Path,
        [int]$MaxBytes = 300000,
        [switch]$FromEnd
    )

    $Stream = $null

    try {
        $Stream = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)

        $Length    = [int][math]::Min($Stream.Length, $MaxBytes)
        $Truncated = ($Stream.Length -gt $MaxBytes)

        if ($FromEnd -and $Truncated) { [void]$Stream.Seek(-$Length, [System.IO.SeekOrigin]::End) }

        $Buffer = New-Object byte[] $Length
        $Read   = $Stream.Read($Buffer, 0, $Length)
        $Text   = [System.Text.Encoding]::UTF8.GetString($Buffer, 0, $Read)

        if ($Truncated -and $FromEnd)  { $Text = "... (showing the end of the file)`r`n`r`n" + $Text }
        elseif ($Truncated)            { $Text = $Text + "`r`n`r`n... (preview truncated)" }

        return $Text
    }
    catch { return 'Cannot read the file: ' + $_.Exception.Message }
    finally { if ($null -ne $Stream) { $Stream.Dispose() } }
}

function Update-ReportList {
    $Folder = Get-ReportFolder

    $Rows = @(Get-ChildItem -LiteralPath $Folder -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending |
        ForEach-Object {
            [pscustomobject]@{
                Name     = $_.Name
                Modified = $_.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
                Size     = (ConvertTo-SizeText $_.Length)
                Path     = $_.FullName
            }
        })

    $script:UI.dgReports.ItemsSource = ConvertTo-DataView $Rows @('Name', 'Modified', 'Size', 'Path')

    if ($Rows.Count -eq 0) { $script:UI.txtReportPreview.Text = 'No files in: ' + $Folder }
    else                   { $script:UI.txtReportPreview.Text = ('{0} file(s) in {1}. Select one to preview it.' -f $Rows.Count, $Folder) }
}

function Show-ReportPreview {
    $Row = Get-SelectedRow 'dgReports'
    if ($null -eq $Row) { return }

    $FromEnd = ($script:UI.rbLogs.IsChecked -eq $true)
    $script:UI.txtReportPreview.Text = Read-FilePreview -Path ([string]$Row['Path']) -FromEnd:$FromEnd

    if ($FromEnd) { $script:UI.txtReportPreview.ScrollToEnd() }
}

function Open-SelectedReport {
    $Row = Get-SelectedRow 'dgReports'

    if ($null -eq $Row) { Show-AppMessage 'Select a file first.' 'Reports' 'Information'; return }

    Open-PathExternal ([string]$Row['Path'])
}

function Remove-SelectedReport {
    $Row = Get-SelectedRow 'dgReports'

    if ($null -eq $Row) { Show-AppMessage 'Select a file first.' 'Reports' 'Information'; return }

    $Path   = [string]$Row['Path']
    $Folder = (Get-ReportFolder).TrimEnd('\') + '\'

    # Safety: only files inside the app's own reports / logs folder may be deleted here.
    if (-not $Path.StartsWith($Folder, [System.StringComparison]::OrdinalIgnoreCase)) {
        Show-AppMessage 'That file is outside the reports folder and will not be deleted.' 'Reports' 'Warning'
        return
    }

    if (-not (Confirm-AppAction ("Delete '{0}' permanently?" -f $Row['Name']) 'Delete file' -Force)) { return }

    try {
        Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
        Write-AppLog -Source 'Reports' -Message ('Deleted file: ' + $Path)
        Update-ReportList
    }
    catch { Show-AppMessage ('Could not delete the file:' + "`n" + $_.Exception.Message) 'Reports' 'Warning' }
}

function Remove-OldReports {
    $Folder = Get-ReportFolder
    $Days   = [int]$script:Settings.ReportRetentionDays
    $Label  = 'reports'

    if ($script:UI.rbLogs.IsChecked -eq $true) { $Days = [int]$script:Settings.LogRetentionDays; $Label = 'logs' }

    if (-not (Confirm-AppAction ("Delete {0} older than {1} days (change this in Settings)?" -f $Label, $Days) 'Delete old files' -Force)) { return }

    $Removed = Remove-AppOldFiles -Folder $Folder -OlderThanDays $Days
    Write-AppLog -Source 'Reports' -Message ("Deleted {0} old {1} file(s) from {2}" -f $Removed, $Label, $Folder)
    Update-ReportList
    Set-Status ('{0} old file(s) deleted.' -f $Removed)
}

# ---- 8.12b Interface language (English / Arabic) ----

$script:LangJson  = $null
$script:LangJsonB64 = $null
$script:LangTable = $null
$script:LangOrig  = @{}
$script:LangCode  = 'en'

function Get-LangTable {
    if ($null -ne $script:LangTable) { return $script:LangTable }

    $Json = $script:LangJson
    if (-not [string]::IsNullOrWhiteSpace($script:LangJsonB64)) { $Json = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($script:LangJsonB64)) }
    if ([string]::IsNullOrWhiteSpace($Json)) {
        $File = Join-Path $script:AppRoot 'Core\Lang.ar.json'
        if (-not (Test-Path -LiteralPath $File)) { return @{} }
        $Json = Get-Content -LiteralPath $File -Raw -Encoding UTF8
    }

    $Table = @{}
    foreach ($Pair in (ConvertFrom-Json -InputObject $Json)) {
        if ($null -ne $Pair -and $Pair.e) { $Table[[string]$Pair.e] = [string]$Pair.a }
    }

    $script:LangTable = $Table
    return $Table
}

function Set-LangText {
    # Swaps one text value between English and Arabic. The English original is remembered per control, and a value
    # that the program changed on its own since then (for example a scan result) is never overwritten.
    param($Owner, [string]$Prop, [string]$Current, [hashtable]$Table, [bool]$ToArabic)

    if (-not $script:LangOrig.ContainsKey($Owner)) { $script:LangOrig[$Owner] = @{} }
    $Map = $script:LangOrig[$Owner]

    if ($Map.ContainsKey($Prop)) {
        $Known = [string]$Map[$Prop]
        $Translated = ''
        if ($Table.ContainsKey($Known)) { $Translated = [string]$Table[$Known] }
        if ($Current -ne $Known -and $Current -ne $Translated) { $Map.Remove($Prop) }
    }

    if (-not $Map.ContainsKey($Prop)) {
        if (-not $Table.ContainsKey($Current)) { return }
        $Map[$Prop] = $Current
    }

    $English = [string]$Map[$Prop]
    $New = $English
    if ($ToArabic -and $Table.ContainsKey($English)) { $New = [string]$Table[$English] }

    if ($New -ne $Current) {
        if ($Prop -eq 'Header') { $Owner.Header = $New } elseif ($Prop -eq 'Text') { $Owner.Text = $New } else { $Owner.Content = $New }
    }
}

function Set-LangOnElement {
    param($El, [hashtable]$Table, [bool]$ToArabic)

    if ($null -eq $El -or $El -is [string]) { return }
    if ($El -isnot [System.Windows.DependencyObject]) { return }

    if ($El -is [System.Windows.Controls.TextBox]) { return }

    if ($El -is [System.Windows.Controls.TextBlock]) {
        if (-not [string]::IsNullOrEmpty($El.Text)) { Set-LangText $El 'Text' $El.Text $Table $ToArabic }
    }
    elseif ($El -is [System.Windows.Controls.ContentControl] -and $El.Content -is [string]) {
        Set-LangText $El 'Content' ([string]$El.Content) $Table $ToArabic
    }

    if ($El -is [System.Windows.Controls.DataGrid]) {
        foreach ($Col in @($El.Columns)) {
            if ($Col.Header -is [string]) { Set-LangText $Col 'Header' ([string]$Col.Header) $Table $ToArabic }
        }
    }

    foreach ($Child in @([System.Windows.LogicalTreeHelper]::GetChildren($El))) { Set-LangOnElement $Child $Table $ToArabic }
}

function Set-UiLanguage {
    param([string]$Code)

    if ($Code -ne 'ar') { $Code = 'en' }
    if ($Code -eq $script:LangCode -and $script:LangOrig.Count -eq 0) { return }

    $Table = Get-LangTable
    if ($Code -eq 'ar' -and $Table.Count -eq 0) { return }

    Set-LangOnElement $script:Window $Table ($Code -eq 'ar')
    $script:LangCode = $Code
}

# ---- 8.12 Settings ----

# (program updates are part of Settings)
# ---- 8.12a Program updates ----

$script:UpdateButtons = @('btnUpdateCheck')
$script:UpdateInfo = $null

function ConvertTo-NormalVersion {
    param([string]$Text)

    $Parts = @(([string]$Text).Trim().Split('.') | Where-Object { $_ -match '^\d+$' })
    while ($Parts.Count -lt 3) { $Parts += '0' }
    return [version]($Parts[0..2] -join '.')
}

function Start-UpdateCheck {
    param([switch]$Quiet)

    $Folder = ([string]$script:UI.txtSetUpdate.Text).Trim()
    if ($Quiet) { $Folder = ([string]$script:Settings.UpdateFolder).Trim() }

    if ($Folder.Length -eq 0) {
        if (-not $Quiet) { Show-AppMessage 'Enter the update folder first (a shared folder that contains version.txt and the new exe).' 'Updates' 'Information' }
        return
    }

    if ($Quiet) {
        [void](Start-AppOperation -Name 'UpdateQuiet' -Worker 'Invoke-WorkerUpdate' -Arguments @{ Task = 'check'; Folder = $Folder } `
            -OnOutput { param($Line, $Context) } `
            -OnComplete {
                param($Result, $Context)
                if ($Result.Ok -and (ConvertTo-NormalVersion $Result.Data) -gt (ConvertTo-NormalVersion $script:AppVersion)) {
                    Set-Status ('A new version ({0}) is available. Open Settings > Check for Updates.' -f $Result.Data)
                }
            } -Group 'Update' -StatusText 'Checking for updates...')
        return
    }

    [void](Invoke-AppTask -Name 'UpdateCheck' -Worker 'Invoke-WorkerUpdate' -Box 'txtUpdateOutput' -Title 'Update check' `
        -Arguments @{ Task = 'check'; Folder = $Folder } -Buttons $script:UpdateButtons -Group 'Update' `
        -Extra $Folder -After {
            param($Result, $Folder)

            if (-not $Result.Ok) { return }

            $Remote  = ConvertTo-NormalVersion $Result.Data
            $Current = ConvertTo-NormalVersion $script:AppVersion

            if ($Remote -le $Current) {
                Add-Output 'txtUpdateOutput' ('You already have the latest version ({0}).' -f $script:AppVersion) -Plain
                return
            }

            $script:UpdateInfo = @{ Folder = $Folder; Version = [string]$Result.Data }
            $Msg = "Version {0} is available (you have {1}).`n`n{2}`n`nInstall it now? The program will restart." -f $Result.Data, $script:AppVersion, [string]$Result.Text
            if (Confirm-AppAction $Msg 'Update available' -Force) { Start-UpdateDownload }
        })
}

function Start-UpdateDownload {
    if ($null -eq $script:UpdateInfo) { return }

    if (-not $script:ExePath) {
        Show-AppMessage ("Automatic installation works for the compiled program (.exe) only.`n`nThe new version is in:`n{0}" -f $script:UpdateInfo.Folder) 'Updates' 'Information'
        return
    }

    $Dest = $script:ExePath + '.new'
    $File = [System.IO.Path]::GetFileName($script:ExePath)

    [void](Invoke-AppTask -Name 'UpdateDownload' -Worker 'Invoke-WorkerUpdate' -Box 'txtUpdateOutput' -Title 'Update download' `
        -Arguments @{ Task = 'download'; Folder = $script:UpdateInfo.Folder; File = $File; Dest = $Dest } -Buttons $script:UpdateButtons -Group 'Update' `
        -After { param($Result, $Extra) if ($Result.Ok) { Install-DownloadedUpdate } })
}

function Install-DownloadedUpdate {
    $New = $script:ExePath + '.new'
    if (-not (Test-Path -LiteralPath $New)) { return }

    $Cmd = Join-Path ([System.IO.Path]::GetTempPath()) ('ITHelpDeskPro-update-{0}.cmd' -f [guid]::NewGuid().ToString('N'))

    $Lines = @(
        '@echo off',
        'set /a tries=0',
        ':retry',
        'ping -n 3 127.0.0.1 >nul',
        ('move /y "{0}" "{1}" >nul 2>&1' -f $New, $script:ExePath),
        'if errorlevel 1 (',
        '  set /a tries+=1',
        '  if %tries% LSS 30 goto retry',
        '  exit /b 1',
        ')',
        ('start "" "{0}"' -f $script:ExePath),
        '(goto) 2>nul & del "%~f0"'
    )

    try {
        [System.IO.File]::WriteAllText($Cmd, ($Lines -join "`r`n"), [System.Text.Encoding]::ASCII)
        Write-AppLog -Source 'Update' -Message ('Installing version ' + [string]$script:UpdateInfo.Version)
        Start-Process -FilePath 'cmd.exe' -ArgumentList ('/c "{0}"' -f $Cmd) -WindowStyle Hidden
        $script:ForceExit = $true
        $script:Window.Close()
    }
    catch { Show-AppMessage ('Could not start the update: ' + $_.Exception.Message) 'Updates' 'Error' }
}


function Show-SettingsPage {
    $S = $script:Settings

    $script:UI.chkConfirm.IsChecked      = [bool]$S.ConfirmActions
    $script:UI.chkRestorePoint.IsChecked = [bool]$S.CreateRestorePoint
    $script:UI.chkAutoScan.IsChecked     = [bool]$S.AutoScanOnStart
    $script:UI.txtSetPing.Text           = [string]$S.DefaultPingHost
    $script:UI.txtSetDns.Text            = [string]$S.DefaultDnsHost
    $script:UI.txtSetLogDays.Text        = [string]$S.LogRetentionDays
    $script:UI.txtSetReportDays.Text     = [string]$S.ReportRetentionDays
    $script:UI.txtSetUpdate.Text         = [string]$S.UpdateFolder
    $script:UI.chkAutoUpdate.IsChecked   = [bool]$S.AutoCheckUpdates
    $script:UI.rbLangAr.IsChecked        = ([string]$S.Language -eq 'ar')
    $script:UI.rbLangEn.IsChecked        = ([string]$S.Language -ne 'ar')

    $Paths = Get-AppStoragePaths
    $Mode  = 'User profile (%LOCALAPPDATA%)'
    if ($Paths.Portable) { $Mode = 'Portable (next to the application)' }

    $script:UI.txtStorageInfo.Text =
        ("Mode: {0}`nData folder: {1}`nSettings: {2}`n`nTo keep all data next to the application, create an empty file named portable.flag in the application folder and restart." -f
            $Mode, $Paths.Base, (Join-Path $Paths.Config 'Settings.json'))

    $script:UI.txtAbout.Text =
        ("IT Help Desk Pro v{0}`nPowerShell {1} | {2}`nAdministrator: {3}`n(c) Eng.Yousef Ahmed" -f
            $script:AppVersion, $PSVersionTable.PSVersion, [System.Environment]::OSVersion.VersionString, $script:IsAdmin)
}

function Save-SettingsFromUI {
    $Errors = New-Object System.Collections.Generic.List[string]

    $PingHost = ([string]$script:UI.txtSetPing.Text).Trim()
    $DnsHost  = ([string]$script:UI.txtSetDns.Text).Trim()

    if (-not (Test-HostName $PingHost)) { $Errors.Add('Default ping host is not a valid hostname / IP.') }
    if (-not (Test-HostName $DnsHost))  { $Errors.Add('Default DNS host is not a valid hostname.') }

    $LogDays = 0; $ReportDays = 0

    if (-not [int]::TryParse(([string]$script:UI.txtSetLogDays.Text).Trim(), [ref]$LogDays) -or $LogDays -lt 1 -or $LogDays -gt 3650) {
        $Errors.Add('Log retention must be a number between 1 and 3650.')
    }

    if (-not [int]::TryParse(([string]$script:UI.txtSetReportDays.Text).Trim(), [ref]$ReportDays) -or $ReportDays -lt 1 -or $ReportDays -gt 3650) {
        $Errors.Add('Report retention must be a number between 1 and 3650.')
    }

    if ($Errors.Count -gt 0) {
        Show-AppMessage ($Errors -join "`n") 'Settings not saved' 'Warning'
        return
    }

    $script:Settings.ConfirmActions      = ($script:UI.chkConfirm.IsChecked -eq $true)
    $script:Settings.CreateRestorePoint  = ($script:UI.chkRestorePoint.IsChecked -eq $true)
    $script:Settings.AutoScanOnStart     = ($script:UI.chkAutoScan.IsChecked -eq $true)
    $script:Settings.DefaultPingHost     = $PingHost
    $script:Settings.DefaultDnsHost      = $DnsHost
    $script:Settings.LogRetentionDays    = $LogDays
    $script:Settings.ReportRetentionDays = $ReportDays
    $script:Settings.UpdateFolder        = ([string]$script:UI.txtSetUpdate.Text).Trim()
    $script:Settings.AutoCheckUpdates    = ($script:UI.chkAutoUpdate.IsChecked -eq $true)
    $script:Settings.Language            = $(if ($script:UI.rbLangAr.IsChecked -eq $true) { 'ar' } else { 'en' })

    try {
        Save-AppSettings -Settings $script:Settings
        Write-AppLog -Source 'Settings' -Message 'Settings saved.'
        Set-UiLanguage ([string]$script:Settings.Language)
        Set-Status 'Settings saved.'
    }
    catch { Show-AppMessage ('Could not save settings:' + "`n" + $_.Exception.Message) 'Settings' 'Error' }
}

function Reset-SettingsToDefault {
    if (-not (Confirm-AppAction 'Restore all settings to their defaults?' 'Restore defaults' -Force)) { return }

    $script:Settings = Get-AppDefaultSettings

    try { Save-AppSettings -Settings $script:Settings } catch { }

    Show-SettingsPage
    Set-UiLanguage 'en'
    Set-Status 'Default settings restored.'
}

# ==========================================================
# 9. NAVIGATION
# ==========================================================

function Invoke-PageEnter {
    param([string]$PageName)

    switch ($PageName) {

        'Network' {
            if (-not $script:PageLoaded.ContainsKey('Network')) {
                $script:PageLoaded['Network'] = $true
                Update-DnsProviderGrid
                Start-AdapterScan
            }
        }

        'Printers' {
            if (-not $script:PageLoaded.ContainsKey('Printers')) {
                $script:PageLoaded['Printers'] = $true
                Start-PrinterRefresh
                Start-PrinterDrivers
            }
            Update-PrinterBackupList
        }

        'Scanner' {
            if ([string]::IsNullOrWhiteSpace([string]$script:UI.txtScanRange.Text)) { $script:UI.txtScanRange.Text = (Get-DefaultScanBase) + '.0/24' }
        }

        'Fixes' {
            if (-not $script:PageLoaded.ContainsKey('Fixes')) { $script:PageLoaded['Fixes'] = $true; Update-FixList }
        }

        'Log' {
            if ([string]::IsNullOrWhiteSpace([string]$script:UI.txtLogDevice.Text)) { $script:UI.txtLogDevice.Text = $env:COMPUTERNAME }
            if ([string]::IsNullOrWhiteSpace([string]$script:UI.txtLogTech.Text))   { $script:UI.txtLogTech.Text = $env:USERNAME }
            Update-LogList
        }

        'Tweaks' { Update-TweakCommandButtons; Update-PanelButtons }

        'Optimizer' {
            if (-not $script:PageLoaded.ContainsKey('Optimizer')) { $script:PageLoaded['Optimizer'] = $true; Update-OptGrid }
        }

        'Programs' {
            if (-not $script:PageLoaded.ContainsKey('Programs')) { $script:PageLoaded['Programs'] = $true; Update-AppGrid }
        }

        'AD' {
            if (-not $script:PageLoaded.ContainsKey('AD')) {
                $script:PageLoaded['AD'] = $true
                Start-DomainInfo
                Start-UsersRefresh
            }
        }

        'Commands' { Update-CommandList }
        'Reports'  { Update-ReportList }
        'Settings' { Show-SettingsPage }
    }
}

function Show-AppPage {
    param([string]$PageName)

    if (-not $script:Pages.ContainsKey($PageName)) { return }

    foreach ($Page in $script:Pages.Values) {
        $Page.Visibility = [System.Windows.Visibility]::Collapsed
    }

    foreach ($Button in $script:NavButtons.Values) {
        $Button.Background = [System.Windows.Media.Brushes]::Transparent
        $Button.Foreground = $script:NavTextBrush
        $Button.FontWeight = [System.Windows.FontWeights]::Normal
    }

    $script:Pages[$PageName].Visibility = [System.Windows.Visibility]::Visible

    $Selected = $script:NavButtons[$PageName]
    $Selected.Background = $script:AccentBrush
    $Selected.Foreground = [System.Windows.Media.Brushes]::White
    $Selected.FontWeight = [System.Windows.FontWeights]::Bold

    $script:UI.txtPageTitle.Text = [string]$Selected.Content

    Invoke-PageEnter $PageName
}

# ==========================================================
# 10. CLICK ACTIONS (one shared handler, dispatch by control name)
# ==========================================================

$script:NavTextBrush = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString('#C9D1DC'))
$script:AccentBrush  = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString('#1877C9'))

$script:ClickActions = @{
    # Dashboard
    btnRunDashboardDiagnostics = { Start-Diagnostics }
    btnRefreshDashboard        = { Start-DashboardScan }

    # System diagnostics
    btnDiagnostics             = { Start-Diagnostics }
    btnCopyDiagnostics         = { Copy-DiagnosticsText }
    btnDiagFolder              = { Open-PathExternal ((Get-AppStoragePaths).Reports) }

    # Remote computers
    btnRemoteTest              = { Start-RemoteTask -Task 'test' -Title 'Connection test' }
    btnRemoteInfo              = { Start-RemoteTask -Task 'info' -Title 'System info' }
    btnRemoteUsers             = { Start-RemoteTask -Task 'users' -Title 'Signed-in users' }
    btnRemoteGpupdate          = { Start-RemoteTask -Task 'gpupdate' -Title 'Group policy update' }
    btnRemoteRestart           = { Start-RemoteTask -Task 'restart' -Title 'Restart' -Confirm 'Restart {0} in 30 seconds? Unsaved work on that PC can be lost.' }
    btnRemoteShutdown          = { Start-RemoteTask -Task 'shutdown' -Title 'Shut down' -Confirm 'Shut down {0} in 30 seconds? You will not be able to turn it on remotely.' }
    btnRemoteAbort             = { Start-RemoteTask -Task 'abort' -Title 'Cancel shutdown' }
    btnRemoteCommand           = { Start-RemoteCommand }
    btnRemoteTrust             = { Start-RemoteTrust }
    btnRemoteEnable            = { Start-RemoteEnable }
    btnRemoteRdp               = { Start-RemoteDesktop }
    btnRemoteAssist            = { Start-RemoteAssistance }
    btnRemoteShare             = { Open-RemoteShare }
    btnRemoteClear             = { Clear-Output 'txtRemoteOutput' }

    # Quick fixes
    btnFixRun                  = { Start-QuickFix }
    btnFixLog                  = { Add-FixToLog }
    btnFixClear                = { Clear-Output 'txtFixOutput' }

    # Service log and device report
    btnLogAdd                  = { Add-LogEntry }
    btnLogUpdate               = { Edit-LogEntry }
    btnLogClearForm            = { Clear-LogForm }
    btnLogReport               = { Start-DeviceReport }
    btnLogLoad                 = { Copy-LogEntryToForm }
    btnLogDelete               = { Remove-LogEntry }
    btnLogExport               = { Export-ServiceLog }
    btnReportGenerate          = { Start-DeviceReport }

    # Network tools
    btnScanRun                 = { Start-NetScan }
    btnPortCheck               = { Start-PortCheck }
    btnSpeedTest               = { Start-SpeedTest }
    btnScanClear               = { Clear-Output 'txtScanOutput' }

    # Hardware and drivers
    btnHwProblems              = { Start-HardwareTask -Task 'problems' -Title 'Problem devices' }
    btnHwDriverBackup          = { Start-HardwareDriverBackup }
    btnHwBackupFolder          = { Open-DriverBackupFolder }
    btnHwBattery               = { Start-HardwareBattery }
    btnHwSoftware              = { Start-HardwareSoftware }
    btnHwErrors                = { Start-HardwareTask -Task 'errors' -Title 'Recent system errors' }
    btnHwClear                 = { Clear-Output 'txtHwOutput' }
    btnRefreshAdapters         = { Start-AdapterScan }
    btnConnectivity            = { Start-Connectivity }
    btnPing                    = { Start-Ping }
    btnDnsLookup               = { Start-DnsLookup }
    btnDnsCloudflare           = { Start-SetDns 'Cloudflare' }
    btnDnsGoogle               = { Start-SetDns 'Google' }
    btnDnsAuto                 = { Start-SetDns 'Auto' }
    btnFlushDns                = { Start-FlushDns }
    btnClearNetworkOutput      = { Clear-Output 'txtNetworkOutput' }
    btnDnsApplyProvider        = { Start-DnsProvider }
    btnNetTracert              = { Start-NetCommand 'tracert.exe' 'google.com' }
    btnNetPing4                = { Start-NetCommand 'ping.exe' '-4 google.com' }
    btnNetPing6                = { Start-NetCommand 'ping.exe' '-6 google.com' }
    btnNetTracert4             = { Start-NetCommand 'tracert.exe' '-4 google.com' }
    btnNetTracert6             = { Start-NetCommand 'tracert.exe' '-6 google.com' }
    btnNetTracert6Dns          = { Start-NetCommand 'tracert.exe' '-6 2001:4860:4860::8888' }

    # Windows maintenance
    btnCleanTemp               = { Start-CleanTemp }
    btnEmptyRecycle            = { Start-EmptyRecycle }
    btnCleanBrowser            = { Start-CleanBrowser }
    btnCleanWU                 = { Start-CleanWU }
    btnFullRepair              = { Start-FullRepair }
    btnDISM                    = { Start-Dism }
    btnSFC                     = { Start-Sfc }
    btnResetWinsock            = { Start-NetReset 'winsock' }
    btnResetTcp                = { Start-NetReset 'tcp' }
    btnResetWU                 = { Start-ResetWU }
    btnDiskReport              = { Start-DiskReport }
    btnStartupApps             = { Start-StartupApps }
    btnRestorePoint            = { Start-RestorePoint }
    btnClearMaint              = { Clear-Output 'txtMaintOutput' }

    # Printer management
    btnPrinterRefresh          = { Start-PrinterRefresh }
    btnSetDefault              = { Start-SetDefaultPrinter }
    btnTestPage                = { Start-TestPage }
    btnSpoolerRestart          = { Start-SpoolerRestart }
    btnClearQueue              = { Start-ClearQueue }
    btnFix11b                  = { Start-Fix11b }
    btnClearPrinter            = { Clear-Output 'txtPrinterOutput' }
    btnPrnBackup               = { Start-PrinterBackup }
    btnPrnFullBackup           = { Start-PrinterFullBackup }
    btnPrnRestore              = { Start-PrinterRestoreSelected }
    btnPrnRestoreBrowse        = { Start-PrinterRestoreBrowse }
    btnPrnBackupFolder         = { Open-PathExternal (Get-PrinterBackupRoot) }
    btnPrnBackupDelete         = { Remove-PrinterBackup }
    btnPrnDrivers              = { Start-PrinterDrivers }
    btnPrnInstallInf           = { Start-InstallDriverInf }
    btnPrnAdd                  = { Start-AddPrinter }
    btnPrnWizard               = { Start-PrinterWizard }

    # Security and firewall
    btnSecurityCheck           = { Start-SecurityTask -Name 'SecCheck' -Worker 'Invoke-WorkerSecurityCheck' -Title 'Security check' }
    btnFwEnableAll             = { Start-FwEnableAll }
    btnDefenderUpdate          = { Start-SecurityTask -Name 'DefUpdate' -Worker 'Invoke-WorkerDefenderUpdate' -Title 'Update Defender signatures' -NeedAdmin $true }
    btnDefenderScan            = { Start-SecurityTask -Name 'DefScan' -Worker 'Invoke-WorkerDefenderScan' -Title 'Defender quick scan' -NeedAdmin $true }
    btnCheckHosts              = { Start-SecurityTask -Name 'Hosts' -Worker 'Invoke-WorkerHostsCheck' -Title 'Check hosts file' }
    btnBrowseFolder            = { Select-FwFolder }
    btnFwStatus                = { Start-FwStatus }
    btnFwBlock                 = { Start-FwBlock }
    btnFwUnblock               = { Start-FwUnblock }
    btnFwRules                 = { Start-SecurityTask -Name 'FwRules' -Worker 'Invoke-WorkerFwRules' -Title 'List block rules' }
    btnClearSecurity           = { Clear-Output 'txtSecurityOutput' }

    # Accounts and Active Directory
    btnDomainRefresh           = { Start-DomainInfo }
    btnWhoami                  = { Start-DomainTool -Kind 'whoami' -Title 'whoami /all' }
    btnGpUpdate                = { Start-DomainTool -Kind 'gpupdate' -Title 'gpupdate /force' }
    btnGpResult                = { Start-DomainTool -Kind 'gpresult' -Title 'gpresult' }
    btnSecureChannel           = { Start-DomainTool -Kind 'secure' -Title 'Secure channel test' }
    btnAdLookup                = { Start-AdLookup }
    btnUsersRefresh            = { Start-UsersRefresh }
    btnToggleUser              = { Start-ToggleUser }
    btnResetPassword           = { Start-ResetPassword }
    btnClearAd                 = { Clear-Output 'txtAdOutput' }

    # Windows Optimizer
    btnOptApply                = { Start-OptRun 'apply' }
    btnOptUndo                 = { Start-OptRun 'undo' }
    btnOptStatus               = { Start-OptStatus }
    btnOptStandard             = { Set-OptPreset 'Standard' }
    btnOptMinimal              = { Set-OptPreset 'Minimal' }
    btnOptAdvancedPreset       = { Set-OptPreset 'Advanced' }
    btnOptClear                = { Clear-OptSelection }

    # Install programs
    btnAppInstall              = { Start-AppRun 'install' }
    btnAppUninstall            = { Start-AppRun 'uninstall' }
    btnAppUpgrade              = { Start-AppRun 'upgrade' }
    btnAppClear                = { Clear-AppSelection }
    btnAppAddLocal             = { Add-LocalApp }
    btnAppRemoveLocal          = { Remove-LocalApp }

    # Windows Tweaks
    btnKbApply                 = { Start-KeyboardFix 'apply' }
    btnKbRevert                = { Start-KeyboardFix 'revert' }
    btnEditionInfo             = { Start-EditionInfo }
    btnEditionPro              = { Start-EditionPro }
    btnActStatus               = { Start-ActivationStatus }
    btnWmiRepair               = { Start-WmiRepair }
    btnNtpFix                  = { Start-NtpFix }
    btnUltPerfOn               = { Start-PowerPlan 'on' }
    btnUltPerfOff              = { Start-PowerPlan 'off' }
    btnOfficeChannel           = { Start-OfficeChannel }
    btnOstApply                = { Start-OutlookOst 'apply' }
    btnOstRevert               = { Start-OutlookOst 'revert' }
    btnClearTweaks             = { Clear-Output 'txtTweaksOutput' }

    # Custom commands
    btnCmdSave                 = { Save-CustomCommand }
    btnCmdRunNow               = { Start-CustomCommandCode -Title 'Unsaved command' -Code ([string]$script:UI.txtCmdCode.Text) }
    btnCmdNew                  = { $script:UI.txtCmdName.Text = ''; $script:UI.txtCmdCode.Text = ''; $script:EditingCommand = '' }
    btnCmdExport               = { Export-CustomCommands }
    btnCmdImport               = { Import-CustomCommands }
    btnCmdFolder               = { Open-PathExternal ((Get-AppStoragePaths).Config) }
    btnCmdRun                  = { Start-SavedCommand }
    btnCmdEdit                 = { Edit-SavedCommand }
    btnCmdDelete               = { Remove-SavedCommand }
    btnClearCmd                = { Clear-Output 'txtCmdOutput' }

    # Reports and logs
    btnReportsRefresh          = { Update-ReportList }
    btnReportOpen              = { Open-SelectedReport }
    btnReportDelete            = { Remove-SelectedReport }
    btnPurgeOld                = { Remove-OldReports }
    btnReportsFolder           = { Open-PathExternal (Get-ReportFolder) }

    # Settings
    btnUpdateCheck             = { Start-UpdateCheck }
    btnSaveSettings            = { Save-SettingsFromUI }
    btnResetSettings           = { Reset-SettingsToDefault }
    btnOpenData                = { Open-PathExternal ((Get-AppStoragePaths).Base) }

    # Window
    btnElevate                 = { Restart-AsAdministrator }
}

# ==========================================================
# 11. MAIN
# ==========================================================

$script:LogoBase64 = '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'

$script:CatalogJson = @'
{
 "version": 1,
 "tweaks": [
  {
   "id": "WPFTweaksActivity",
   "group": "Essential",
   "name": "Activity History - Disable",
   "desc": "Stops Windows from publishing or uploading user activities while preserving clipboard history.",
   "reg": [
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Windows\\System",
     "n": "EnableActivityFeed",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Windows\\System",
     "n": "PublishUserActivities",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Windows\\System",
     "n": "UploadUserActivities",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFTweaksHiber",
   "group": "Essential",
   "name": "Hibernation - Disable",
   "desc": "Hibernation is really meant for laptops as it saves what's in memory before turning the PC off. It really should never be used.",
   "reg": [
    {
     "p": "HKLM:\\System\\CurrentControlSet\\Control\\Session Manager\\Power",
     "n": "HibernateEnabled",
     "t": "DWord",
     "v": "0",
     "o": "1"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Explorer\\FlyoutMenuSettings",
     "n": "ShowHibernateOption",
     "t": "DWord",
     "v": "0",
     "o": "1"
    }
   ],
   "svc": [],
   "inv": "powercfg.exe /hibernate off",
   "undo": "powercfg.exe /hibernate on",
   "explorer": false
  },
  {
   "id": "WPFTweaksWidget",
   "group": "Essential",
   "name": "Widgets - Remove",
   "desc": "Removes the annoying widgets in the bottom left of the Taskbar.",
   "reg": [],
   "svc": [],
   "inv": "# Sometimes if you dont stop the Widgets process the removal may fail\n      Get-Process *Widget* | Stop-Process\n      Get-AppxPackage Microsoft.WidgetsPlatformRuntime -AllUsers | Remove-AppxPackage -AllUsers\n      Get-AppxPackage MicrosoftWindows.Client.WebExperience -AllUsers | Remove-AppxPackage -AllUsers\n      Write-Host \"Removed widgets\"",
   "undo": "",
   "explorer": true
  },
  {
   "id": "WPFTweaksRevertStartMenu",
   "group": "Essential",
   "name": "Start Menu Previous Layout - Enable",
   "desc": "Bring back the old Start Menu layout from before the gradual rollout of the new one in 25H2. On newer versions of Windows !!THIS TWEAK WILL NOT WORK!!",
   "reg": [
    {
     "p": "HKLM:\\SYSTEM\\ControlSet001\\Control\\FeatureManagement\\Overrides\\8\\3036241548",
     "n": "EnabledState",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFTweaksDisableStoreSearch",
   "group": "Essential",
   "name": "Microsoft Store Recommended Search Results - Disable",
   "desc": "Will not display recommended Microsoft Store apps when searching for apps in the Start menu.",
   "reg": [],
   "svc": [],
   "inv": "icacls \"$Env:LocalAppData\\Packages\\Microsoft.WindowsStore_8wekyb3d8bbwe\\LocalState\\store.db\" /deny *S-1-1-0:F",
   "undo": "icacls \"$Env:LocalAppData\\Packages\\Microsoft.WindowsStore_8wekyb3d8bbwe\\LocalState\\store.db\" /grant *S-1-1-0:F",
   "explorer": false
  },
  {
   "id": "WPFTweaksLocation",
   "group": "Essential",
   "name": "Location Tracking - Disable",
   "desc": "Disables Location Tracking.",
   "reg": [
    {
     "p": "HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\CapabilityAccessManager\\ConsentStore\\location",
     "n": "Value",
     "t": "String",
     "v": "Deny",
     "o": "Allow"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\Sensor\\Overrides\\{BFA794E4-F964-4FDB-90F6-51056BFE4B44}",
     "n": "SensorPermissionState",
     "t": "DWord",
     "v": "0",
     "o": "1"
    },
    {
     "p": "HKLM:\\SYSTEM\\Maps",
     "n": "AutoUpdateEnabled",
     "t": "DWord",
     "v": "0",
     "o": "1"
    }
   ],
   "svc": [
    {
     "n": "lfsvc",
     "s": "Disabled",
     "o": "Manual"
    }
   ],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFTweaksServices",
   "group": "Essential",
   "name": "Services - Set to Manual",
   "desc": "Sets some services to Manual startup and adjusts the SvcHostSplitThresholdInKB registry value to better match system memory, which can significantly reduce the number of svchost.exe processes.",
   "reg": [],
   "svc": [
    {
     "n": "CscService",
     "s": "Disabled",
     "o": "Manual"
    },
    {
     "n": "DiagTrack",
     "s": "Disabled",
     "o": "Automatic"
    },
    {
     "n": "MapsBroker",
     "s": "Manual",
     "o": "Automatic"
    },
    {
     "n": "StorSvc",
     "s": "Manual",
     "o": "Automatic"
    },
    {
     "n": "SharedAccess",
     "s": "Disabled",
     "o": "Automatic"
    }
   ],
   "inv": "$Memory = (Get-CimInstance Win32_PhysicalMemory | Measure-Object Capacity -Sum).Sum / 1KB\n      Set-ItemProperty -Path \"HKLM:\\SYSTEM\\CurrentControlSet\\Control\" -Name SvcHostSplitThresholdInKB -Value $Memory",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFTweaksBraveDebloat",
   "group": "Advanced",
   "name": "Brave Browser - Debloat",
   "desc": "Disables various annoyances like Brave Rewards, Leo AI, Crypto Wallet and VPN.",
   "reg": [
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\BraveSoftware\\Brave",
     "n": "BraveRewardsDisabled",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\BraveSoftware\\Brave",
     "n": "BraveWalletDisabled",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\BraveSoftware\\Brave",
     "n": "BraveVPNDisabled",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\BraveSoftware\\Brave",
     "n": "BraveAIChatEnabled",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\BraveSoftware\\Brave",
     "n": "BraveStatsPingEnabled",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\BraveSoftware\\Brave",
     "n": "BraveNewsDisabled",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\BraveSoftware\\Brave",
     "n": "BraveTalkDisabled",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\BraveSoftware\\Brave",
     "n": "TorDisabled",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\BraveSoftware\\Brave",
     "n": "BraveP3AEnabled",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\BraveSoftware\\Brave",
     "n": "UrlKeyedAnonymizedDataCollectionEnabled",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\BraveSoftware\\Brave",
     "n": "SafeBrowsingExtendedReportingEnabled",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\BraveSoftware\\Brave",
     "n": "MetricsReportingEnabled",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFTweaksDisableWarningForUnsignedRdp",
   "group": "Advanced",
   "name": "RDP Unsigned File Warnings - Disable",
   "desc": "Disables warnings shown when launching unsigned RDP files introduced with the latest Windows 10 and 11 updates.",
   "reg": [
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Windows NT\\Terminal Services\\Client",
     "n": "RedirectionWarningDialogVersion",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKCU:\\SOFTWARE\\Microsoft\\Terminal Server Client",
     "n": "RdpLaunchConsentAccepted",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFTweaksEdgeDebloat",
   "group": "Advanced",
   "name": "Microsoft Edge - Debloat",
   "desc": "Disables various telemetry options, popups, and other annoyances in Edge.",
   "reg": [
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\EdgeUpdate",
     "n": "CreateDesktopShortcutDefault",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Edge",
     "n": "PersonalizationReportingEnabled",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Edge\\ExtensionInstallBlocklist",
     "n": "1",
     "t": "String",
     "v": "ofefcgjbeghpigppfmkologfjadafddi",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Edge",
     "n": "ShowRecommendationsEnabled",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Edge",
     "n": "HideFirstRunExperience",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Edge",
     "n": "UserFeedbackAllowed",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Edge",
     "n": "ConfigureDoNotTrack",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Edge",
     "n": "AlternateErrorPagesEnabled",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Edge",
     "n": "EdgeCollectionsEnabled",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Edge",
     "n": "EdgeShoppingAssistantEnabled",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Edge",
     "n": "MicrosoftEdgeInsiderPromotionEnabled",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Edge",
     "n": "ShowMicrosoftRewards",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Edge",
     "n": "WebWidgetAllowed",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Edge",
     "n": "DiagnosticData",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Edge",
     "n": "EdgeAssetDeliveryServiceEnabled",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Edge",
     "n": "WalletDonationEnabled",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Edge",
     "n": "DefaultBrowserSettingsCampaignEnabled",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFTweaksConsumerFeatures",
   "group": "Essential",
   "name": "ConsumerFeatures - Disable",
   "desc": "Stops promoted app installs and reduces app suggestions from Microsoft Store content.",
   "reg": [
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Windows\\CloudContent",
     "n": "DisableWindowsConsumerFeatures",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFTweaksTelemetry",
   "group": "Essential",
   "name": "Telemetry - Disable",
   "desc": "Disables Microsoft Telemetry.",
   "reg": [
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\AdvertisingInfo",
     "n": "Enabled",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Privacy",
     "n": "TailoredExperiencesWithDiagnosticDataEnabled",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\Speech_OneCore\\Settings\\OnlineSpeechPrivacy",
     "n": "HasAccepted",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\Input\\TIPC",
     "n": "Enabled",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\InputPersonalization",
     "n": "RestrictImplicitInkCollection",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\InputPersonalization",
     "n": "RestrictImplicitTextCollection",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\InputPersonalization\\TrainedDataStore",
     "n": "HarvestContacts",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\Personalization\\Settings",
     "n": "AcceptedPrivacyPolicy",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Policies\\DataCollection",
     "n": "AllowTelemetry",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced",
     "n": "Start_TrackProgs",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Windows\\System",
     "n": "PublishUserActivities",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\Siuf\\Rules",
     "n": "NumberOfSIUFInPeriod",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    }
   ],
   "svc": [],
   "inv": "# Disable Defender Auto Sample Submission\n      Set-MpPreference -SubmitSamplesConsent 2\n      # Disable (Connected User Experiences and Telemetry) Service\n      Set-Service -Name diagtrack -StartupType Disabled\n      # Disable (Windows Error Reporting Manager) Service\n      Set-Service -Name wermgr -StartupType Disabled\n      # Disable PowerShell 7 telemetry\n      [Environment]::SetEnvironmentVariable('POWERSHELL_TELEMETRY_OPTOUT', '1', 'Machine')\n      Remove-ItemProperty -Path \"HKCU:\\Software\\Microsoft\\Siuf\\Rules\" -Name PeriodInNanoSeconds",
   "undo": "# Enable Defender Auto Sample Submission\n      Set-MpPreference -SubmitSamplesConsent 1\n      # Enable (Connected User Experiences and Telemetry) Service\n      Set-Service -Name diagtrack -StartupType Automatic\n      # Enable (Windows Error Reporting Manager) Service\n      Set-Service -Name wermgr -StartupType Automatic\n      # Enable PowerShell 7 telemetry\n      [Environment]::SetEnvironmentVariable('POWERSHELL_TELEMETRY_OPTOUT', '', 'Machine')",
   "explorer": false
  },
  {
   "id": "WPFTweaksDeliveryOptimization",
   "group": "Essential",
   "name": "Delivery Optimization - Disable",
   "desc": "Stops Windows from using your bandwidth to upload updates to other PCs on the internet or local network.",
   "reg": [
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Windows\\DeliveryOptimization",
     "n": "DODownloadMode",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFTweaksDisableBitLocker",
   "group": "Essential",
   "name": "BitLocker - Disable",
   "desc": "Disables BitLocker.",
   "reg": [],
   "svc": [],
   "inv": "Disable-BitLocker -MountPoint $Env:SystemDrive",
   "undo": "Enable-BitLocker -MountPoint $Env:SystemDrive",
   "explorer": false
  },
  {
   "id": "WPFTweaksUTC",
   "group": "Advanced",
   "name": "Date & Time - Set Time to UTC",
   "desc": "Essential for computers that are dual booting. Fixes the time sync with Linux systems.",
   "reg": [
    {
     "p": "HKLM:\\SYSTEM\\CurrentControlSet\\Control\\TimeZoneInformation",
     "n": "RealTimeIsUniversal",
     "t": "QWord",
     "v": "1",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFTweaksRemoveOneDrive",
   "group": "Advanced",
   "name": "Microsoft OneDrive - Remove",
   "desc": "Denies permission to remove OneDrive user files, then uses its own uninstaller to remove it and restores the original permission afterward.",
   "reg": [],
   "svc": [],
   "inv": "# Deny permission to remove OneDrive folder\n      icacls $Env:OneDrive /deny \"*S-1-5-32-544:(D,DC)\"\n      Write-Host \"Uninstalling OneDrive...\"\n      Start-Process -FilePath (Join-Path $Env:SystemRoot \"System32\\OneDriveSetup.exe\") -ArgumentList '/uninstall' -Wait\n      # Some of OneDrive files use explorer, and OneDrive uses FileCoAuth\n      Write-Host \"Removing leftover OneDrive Files...\"\n      Stop-Process -Name FileCoAuth,Explorer\n      Remove-Item \"$Env:LocalAppData\\Microsoft\\OneDrive\" -Recurse -Force\n      Remove-Item \"$Env:ProgramData\\Microsoft OneDrive\" -Recurse -Force\n      # Grant back permission to access OneDrive folder\n      icacls $Env:OneDrive /grant \"*S-1-5-32-544:(D,DC)\"\n      if (-not (Get-ChildItem -Path $Env:OneDrive)) {\n          Remove-Item -Path $Env:OneDrive -Recurse\n          [Environment]::SetEnvironmentVariable('OneDrive', $null, 'User')\n      }\n      # Disable OneSyncSvc\n      Set-Service -Name OneSyncSvc -StartupType Disabled",
   "undo": "Write-Host \"Installing OneDrive\"\n      winget install Microsoft.Onedrive --source winget\n      # Enabled OneSyncSvc\n      Set-Service -Name OneSyncSvc -StartupType Automatic",
   "explorer": false
  },
  {
   "id": "WPFTweaksRemoveHomeAndGallery",
   "group": "Advanced",
   "name": "File Explorer Home and Gallery - Disable",
   "desc": "Removes the Home and Gallery from Explorer and sets This PC as default.",
   "reg": [
    {
     "p": "HKCU:\\Software\\Classes\\CLSID\\{f874310e-b6b7-47dc-bc84-b9e6b38f5903}",
     "n": "System.IsPinnedToNameSpaceTree",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKCU:\\Software\\Classes\\CLSID\\{e88865ea-0e1c-4e20-9aa6-edcd0212c87c}",
     "n": "System.IsPinnedToNameSpaceTree",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced",
     "n": "LaunchTo",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFTweaksDisplay",
   "group": "Advanced",
   "name": "Visual Effects - Set to Best Performance",
   "desc": "Sets the system preferences to performance. You can do this manually with sysdm.cpl as well.",
   "reg": [
    {
     "p": "HKCU:\\Control Panel\\Desktop",
     "n": "DragFullWindows",
     "t": "String",
     "v": "0",
     "o": "1"
    },
    {
     "p": "HKCU:\\Control Panel\\Desktop",
     "n": "MenuShowDelay",
     "t": "String",
     "v": "200",
     "o": "400"
    },
    {
     "p": "HKCU:\\Control Panel\\Desktop\\WindowMetrics",
     "n": "MinAnimate",
     "t": "String",
     "v": "0",
     "o": "1"
    },
    {
     "p": "HKCU:\\Control Panel\\Keyboard",
     "n": "KeyboardDelay",
     "t": "DWord",
     "v": "0",
     "o": "1"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced",
     "n": "ListviewAlphaSelect",
     "t": "DWord",
     "v": "0",
     "o": "1"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced",
     "n": "ListviewShadow",
     "t": "DWord",
     "v": "0",
     "o": "1"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced",
     "n": "TaskbarAnimations",
     "t": "DWord",
     "v": "0",
     "o": "1"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\VisualEffects",
     "n": "VisualFXSetting",
     "t": "DWord",
     "v": "3",
     "o": "1"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\DWM",
     "n": "EnableAeroPeek",
     "t": "DWord",
     "v": "0",
     "o": "1"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced",
     "n": "TaskbarMn",
     "t": "DWord",
     "v": "0",
     "o": "1"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced",
     "n": "ShowTaskViewButton",
     "t": "DWord",
     "v": "0",
     "o": "1"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Search",
     "n": "SearchboxTaskbarMode",
     "t": "DWord",
     "v": "0",
     "o": "1"
    }
   ],
   "svc": [],
   "inv": "Set-ItemProperty -Path \"HKCU:\\Control Panel\\Desktop\" -Name \"UserPreferencesMask\" -Type Binary -Value ([byte[]](144,18,3,128,16,0,0,0))",
   "undo": "Remove-ItemProperty -Path \"HKCU:\\Control Panel\\Desktop\" -Name \"UserPreferencesMask\"",
   "explorer": false
  },
  {
   "id": "WPFTweaksReservedStorage",
   "group": "Advanced",
   "name": "Disable Reserved Storage",
   "desc": "Disables Windows Reserved Storage (7-10 GB held for updates/temp files). Recommended only on small drives. Re-enable before major Windows feature updates to avoid installation failures.",
   "reg": [],
   "svc": [],
   "inv": "DISM /Online /Set-ReservedStorageState /State:Disabled",
   "undo": "DISM /Online /Set-ReservedStorageState /State:Enabled",
   "explorer": false
  },
  {
   "id": "WPFTweaksEndTaskOnTaskbar",
   "group": "Essential",
   "name": "End Task With Right Click - Enable",
   "desc": "Enables option to end task when right-clicking a program in the taskbar.",
   "reg": [
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced\\TaskbarDeveloperSettings",
     "n": "TaskbarEndTask",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFTweaksStorage",
   "group": "Advanced",
   "name": "Storage Sense - Disable",
   "desc": "Storage Sense deletes temp files automatically.",
   "reg": [
    {
     "p": "HKCU:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\StorageSense\\Parameters\\StoragePolicy",
     "n": "01",
     "t": "DWord",
     "v": "0",
     "o": "1"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFTweaksWPBT",
   "group": "Essential",
   "name": "Windows Platform Binary Table (WPBT) - Disable",
   "desc": "If enabled, WPBT allows your computer vendor to execute programs at boot time, such as anti-theft software, software drivers, as well as force install software without user consent. Poses potential security risk.",
   "reg": [
    {
     "p": "HKLM:\\SYSTEM\\CurrentControlSet\\Control\\Session Manager",
     "n": "DisableWpbtExecution",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFTweaksPreventDeviceMetadataFromNetwork",
   "group": "Essential",
   "name": "Prevent Device Companion Apps",
   "desc": "Prevents additional software from being installed when plugging in devices (e.g. Ads when plugging in a monitor). Poses potential security risk.",
   "reg": [
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Windows\\Device Metadata",
     "n": "PreventDeviceMetadataFromNetwork",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFTweaksRazerBlock",
   "group": "Advanced",
   "name": "Razer Software Auto-Install - Disable",
   "desc": "Blocks ALL Razer Software installations. The hardware works fine without any software.",
   "reg": [
    {
     "p": "HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\DriverSearching",
     "n": "SearchOrderConfig",
     "t": "DWord",
     "v": "0",
     "o": "1"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Device Installer",
     "n": "DisableCoInstallers",
     "t": "DWord",
     "v": "1",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "$RazerPath = \"$Env:SystemRoot\\Installer\\Razer\"\n      if (Test-Path $RazerPath) {\n        Remove-Item $RazerPath\\* -Recurse -Force\n      } else {\n        New-Item -Path $RazerPath -ItemType Directory\n      }\n      icacls $RazerPath /deny \"*S-1-1-0:(W)\"",
   "undo": "icacls \"$Env:SystemRoot\\Installer\\Razer\" /remove:d *S-1-1-0",
   "explorer": false
  },
  {
   "id": "WPFTweaksLogiBlock",
   "group": "Advanced",
   "name": "Logitech Download Assistant Auto-Install - Disable",
   "desc": "Blocks the Logi Download Assistant that Windows Update keeps reinstalling with Logitech device drivers. Logitech hardware keeps working without it.",
   "reg": [],
   "svc": [],
   "inv": "Stop-Process -Name \"logi_download_assistant\" -Force -ErrorAction SilentlyContinue\n      $ProgramFiles64 = if ($Env:ProgramW6432) { $Env:ProgramW6432 } else { $Env:ProgramFiles }\n      $LogiPath = \"$ProgramFiles64\\LogiDownloadAssistant\"\n      if (Test-Path $LogiPath) {\n        Remove-Item $LogiPath\\* -Recurse -Force\n      } else {\n        New-Item -Path $LogiPath -ItemType Directory\n      }\n      icacls $LogiPath /deny \"*S-1-1-0:(W)\"\n      if ($LASTEXITCODE -ne 0) { throw \"icacls failed to deny write access on $LogiPath (exit code $LASTEXITCODE)\" }",
   "undo": "$ProgramFiles64 = if ($Env:ProgramW6432) { $Env:ProgramW6432 } else { $Env:ProgramFiles }\n      $LogiPath = \"$ProgramFiles64\\LogiDownloadAssistant\"\n      if (Test-Path $LogiPath) {\n        icacls $LogiPath /remove:d \"*S-1-1-0\"\n        if ($LASTEXITCODE -ne 0) { throw \"icacls failed to remove the write-deny rule on $LogiPath (exit code $LASTEXITCODE)\" }\n      }",
   "explorer": false
  },
  {
   "id": "WPFTweaksDisableNotifications",
   "group": "Advanced",
   "name": "System Tray Notifications & Calendar - Disable",
   "desc": "Disables all Notifications INCLUDING Calendar.",
   "reg": [
    {
     "p": "HKCU:\\Software\\Policies\\Microsoft\\Windows\\Explorer",
     "n": "DisableNotificationCenter",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\PushNotifications",
     "n": "ToastEnabled",
     "t": "DWord",
     "v": "0",
     "o": "1"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFTweaksRightClickMenu",
   "group": "Advanced",
   "name": "Right-Click Menu Previous Layout - Enable",
   "desc": "Restores the classic context menu when right-clicking in File Explorer, replacing the simplified Windows 11 version.",
   "reg": [],
   "svc": [],
   "inv": "New-Item -Path \"HKCU:\\Software\\Classes\\CLSID\\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\" -Name InprocServer32 -Value \"\" -Force\n      Stop-Process -Name explorer",
   "undo": "Remove-Item -Path \"HKCU:\\Software\\Classes\\CLSID\\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}\" -Recurse",
   "explorer": false
  },
  {
   "id": "WPFTweaksIPv46",
   "group": "Advanced",
   "name": "IPv6 - Set IPv4 as Preferred",
   "desc": "Setting the IPv4 preference can have latency and security benefits on private networks where IPv6 is not configured.",
   "reg": [
    {
     "p": "HKLM:\\SYSTEM\\CurrentControlSet\\Services\\Tcpip6\\Parameters",
     "n": "DisabledComponents",
     "t": "DWord",
     "v": "32",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFTweaksTeredo",
   "group": "Advanced",
   "name": "Teredo - Disable",
   "desc": "Teredo network tunneling is an IPv6 feature that can cause additional latency, but may cause problems with some games.",
   "reg": [
    {
     "p": "HKLM:\\SYSTEM\\CurrentControlSet\\Services\\Tcpip6\\Parameters",
     "n": "DisabledComponents",
     "t": "DWord",
     "v": "1",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "netsh interface teredo set state disabled",
   "undo": "netsh interface teredo set state default",
   "explorer": false
  },
  {
   "id": "WPFTweaksDisableIPv6",
   "group": "Advanced",
   "name": "IPv6 - Disable",
   "desc": "Disables IPv6.",
   "reg": [
    {
     "p": "HKLM:\\SYSTEM\\CurrentControlSet\\Services\\Tcpip6\\Parameters",
     "n": "DisabledComponents",
     "t": "DWord",
     "v": "255",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "Disable-NetAdapterBinding -Name * -ComponentID ms_tcpip6",
   "undo": "Enable-NetAdapterBinding -Name * -ComponentID ms_tcpip6",
   "explorer": false
  },
  {
   "id": "WPFTweaksDisableBGapps",
   "group": "Advanced",
   "name": "Background Apps - Disable",
   "desc": "Disables all Microsoft Store apps from running in the background, which has to be done individually since Windows 11.",
   "reg": [
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\BackgroundAccessApplications",
     "n": "GlobalUserDisabled",
     "t": "DWord",
     "v": "1",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFTweaksDisableExplorerAutoDiscovery",
   "group": "Essential",
   "name": "File Explorer Automatic Folder Discovery - Disable",
   "desc": "Windows Explorer automatically tries to guess the type of the folder based on its contents, slowing down the browsing experience. WARNING! Will disable File Explorer grouping.",
   "reg": [],
   "svc": [],
   "inv": "# Previously detected folders\n      $bags = \"HKCU:\\Software\\Classes\\Local Settings\\Software\\Microsoft\\Windows\\Shell\\Bags\"\n      # Folder types lookup table\n      $bagMRU = \"HKCU:\\Software\\Classes\\Local Settings\\Software\\Microsoft\\Windows\\Shell\\BagMRU\"\n      # Flush Explorer view database\n      Remove-Item -Path $bags -Recurse -Force\n      Write-Host \"Removed $bags\"\n      Remove-Item -Path $bagMRU -Recurse -Force\n      Write-Host \"Removed $bagMRU\"\n      # Every folder\n      $allFolders = \"HKCU:\\Software\\Classes\\Local Settings\\Software\\Microsoft\\Windows\\Shell\\Bags\\AllFolders\\Shell\"\n      if (!(Test-Path $allFolders)) {\n        New-Item -Path $allFolders -Force\n        Write-Host \"Created $allFolders\"\n      }\n      # Generic view\n      New-ItemProperty -Path $allFolders -Name \"FolderType\" -Value \"NotSpecified\" -PropertyType String -Force\n      Write-Host \"Set FolderType to NotSpecified\"\n      Write-Host Please sign out and back in, or restart your computer to apply the changes!",
   "undo": "# Previously detected folders\n      $bags = \"HKCU:\\Software\\Classes\\Local Settings\\Software\\Microsoft\\Windows\\Shell\\Bags\"\n      # Folder types lookup table\n      $bagMRU = \"HKCU:\\Software\\Classes\\Local Settings\\Software\\Microsoft\\Windows\\Shell\\BagMRU\"\n      # Flush Explorer view database\n      Remove-Item -Path $bags -Recurse -Force\n      Write-Host \"Removed $bags\"\n      Remove-Item -Path $bagMRU -Recurse -Force\n      Write-Host \"Removed $bagMRU\"\n      Write-Host Please sign out and back in, or restart your computer to apply the changes!",
   "explorer": false
  },
  {
   "id": "WPFToggleDetailedBSoD",
   "group": "Preferences",
   "name": "BSoD Verbose Mode",
   "desc": "Gives more information when you blue screen.",
   "reg": [
    {
     "p": "HKLM:\\SYSTEM\\CurrentControlSet\\Control\\CrashControl",
     "n": "DisplayParameters",
     "t": "DWord",
     "v": "1",
     "o": "0"
    },
    {
     "p": "HKLM:\\SYSTEM\\CurrentControlSet\\Control\\CrashControl",
     "n": "DisableEmoticon",
     "t": "DWord",
     "v": "1",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFToggleBatteryPercentage",
   "group": "Preferences",
   "name": "System Tray Battery Percentage",
   "desc": "Shows numeric battery percentage next to the battery icon in the system tray.",
   "reg": [
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced",
     "n": "IsBatteryPercentageEnabled",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFToggleDarkMode",
   "group": "Preferences",
   "name": "Dark Theme for Windows",
   "desc": "Dark Mode for the system and applications.",
   "reg": [
    {
     "p": "HKCU:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
     "n": "AppsUseLightTheme",
     "t": "DWord",
     "v": "0",
     "o": "1"
    },
    {
     "p": "HKCU:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
     "n": "SystemUsesLightTheme",
     "t": "DWord",
     "v": "0",
     "o": "1"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": true
  },
  {
   "id": "WPFToggleShowExt",
   "group": "Preferences",
   "name": "File Explorer File Extensions",
   "desc": "Shows .file extensions in Explorer (.exe, .png, etc.)",
   "reg": [
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced",
     "n": "HideFileExt",
     "t": "DWord",
     "v": "0",
     "o": "1"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": true
  },
  {
   "id": "WPFToggleHiddenFiles",
   "group": "Preferences",
   "name": "File Explorer Hidden Files",
   "desc": "Reveals hidden files in Explorer.",
   "reg": [
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced",
     "n": "Hidden",
     "t": "DWord",
     "v": "1",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": true
  },
  {
   "id": "WPFToggleVerboseLogon",
   "group": "Preferences",
   "name": "Logon Verbose Mode",
   "desc": "Show detailed messages during startup/shutdown.",
   "reg": [
    {
     "p": "HKLM:\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Policies\\System",
     "n": "VerboseStatus",
     "t": "DWord",
     "v": "1",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFToggleNewOutlook",
   "group": "Preferences",
   "name": "Microsoft Outlook New Version",
   "desc": "This will ensure the new Outlook application is used.",
   "reg": [
    {
     "p": "HKCU:\\SOFTWARE\\Microsoft\\Office\\16.0\\Outlook\\Preferences",
     "n": "UseNewOutlook",
     "t": "DWord",
     "v": "1",
     "o": "0"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\Office\\16.0\\Outlook\\Options\\General",
     "n": "HideNewOutlookToggle",
     "t": "DWord",
     "v": "0",
     "o": "1"
    },
    {
     "p": "HKCU:\\Software\\Policies\\Microsoft\\Office\\16.0\\Outlook\\Options\\General",
     "n": "DoNewOutlookAutoMigration",
     "t": "DWord",
     "v": "0",
     "o": "0"
    },
    {
     "p": "HKCU:\\Software\\Policies\\Microsoft\\Office\\16.0\\Outlook\\Preferences",
     "n": "NewOutlookMigrationUserSetting",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFToggleScrollbars",
   "group": "Preferences",
   "name": "Scrollbars Always Visible",
   "desc": "If enabled, scrollbars will always be visible. If disabled, Windows will automatically hide scrollbars when not in use.",
   "reg": [
    {
     "p": "HKCU:\\Control Panel\\Accessibility",
     "n": "DynamicScrollbars",
     "t": "DWord",
     "v": "0",
     "o": "1"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFToggleMouseAcceleration",
   "group": "Preferences",
   "name": "Mouse Acceleration",
   "desc": "Makes it so Cursor movement is affected by the speed of your physical mouse movements.",
   "reg": [
    {
     "p": "HKCU:\\Control Panel\\Mouse",
     "n": "MouseSpeed",
     "t": "DWord",
     "v": "1",
     "o": "0"
    },
    {
     "p": "HKCU:\\Control Panel\\Mouse",
     "n": "MouseThreshold1",
     "t": "DWord",
     "v": "6",
     "o": "0"
    },
    {
     "p": "HKCU:\\Control Panel\\Mouse",
     "n": "MouseThreshold2",
     "t": "DWord",
     "v": "10",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFToggleNumLock",
   "group": "Preferences",
   "name": "Num Lock on Startup",
   "desc": "Toggle the Num Lock key state when your computer starts.",
   "reg": [
    {
     "p": "HKU:\\.Default\\Control Panel\\Keyboard",
     "n": "InitialKeyboardIndicators",
     "t": "String",
     "v": "2",
     "o": "0"
    },
    {
     "p": "HKCU:\\Control Panel\\Keyboard",
     "n": "InitialKeyboardIndicators",
     "t": "String",
     "v": "2",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFToggleWindowSnapping",
   "group": "Preferences",
   "name": "Window Snapping",
   "desc": "Toggles the window snapping feature when dragging windows.",
   "reg": [
    {
     "p": "HKCU:\\Control Panel\\Desktop",
     "n": "WindowArrangementActive",
     "t": "String",
     "v": "1",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFToggleStandbyFix",
   "group": "Preferences",
   "name": "S0 Sleep Network Connectivity",
   "desc": "Toggles network connectivity during S0 Sleep which is low power idle in modern laptops.",
   "reg": [
    {
     "p": "HKCU:\\SOFTWARE\\Policies\\Microsoft\\Power\\PowerSettings\\f15576e8-98b7-4186-b944-eafa664402d9",
     "n": "ACSettingIndex",
     "t": "DWord",
     "v": "1",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFToggleS3Sleep",
   "group": "Preferences",
   "name": "S3 Sleep",
   "desc": "Toggles between Modern Standby and S3 Sleep, which cuts off power to the CPU while continuing to refresh the memory.",
   "reg": [
    {
     "p": "HKLM:\\SYSTEM\\CurrentControlSet\\Control\\Power",
     "n": "PlatformAoAcOverride",
     "t": "DWord",
     "v": "0",
     "o": "<RemoveEntry>"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFToggleHideSettingsHome",
   "group": "Preferences",
   "name": "Settings Home Page",
   "desc": "Toggles the Home Page in the Windows Settings app.",
   "reg": [
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Policies\\Explorer",
     "n": "SettingsPageVisibility",
     "t": "String",
     "v": "show:home",
     "o": "hide:home"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFToggleBingSearch",
   "group": "Preferences",
   "name": "Start Menu Bing Search",
   "desc": "Toggles Bing web search results in Windows Search.",
   "reg": [
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Search",
     "n": "BingSearchEnabled",
     "t": "DWord",
     "v": "1",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFToggleLoginBlur",
   "group": "Preferences",
   "name": "Logon Screen Acrylic Blur",
   "desc": "Toggles the acrylic blur effect on login screen background.",
   "reg": [
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Windows\\System",
     "n": "DisableAcrylicBackgroundOnLogon",
     "t": "DWord",
     "v": "0",
     "o": "1"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFToggleDisableLockscreen",
   "group": "Preferences",
   "name": "Lock Screen - Disable",
   "desc": "Skips the lock screen entirely and goes directly to the sign-in screen on boot and wake.",
   "reg": [
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Windows\\Personalization",
     "n": "NoLockScreen",
     "t": "DWord",
     "v": "1",
     "o": "<RemoveEntry>"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFToggleStartMenuRecommendations",
   "group": "Preferences",
   "name": "Start Menu Recommendations",
   "desc": "Toggles the recommendations section in the Start Menu. WARNING: This will also disable Windows Spotlight on your Lock Screen as a side effect.",
   "reg": [
    {
     "p": "HKLM:\\SOFTWARE\\Microsoft\\PolicyManager\\current\\device\\Start",
     "n": "HideRecommendedSection",
     "t": "DWord",
     "v": "0",
     "o": "1"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Microsoft\\PolicyManager\\current\\device\\Education",
     "n": "IsEducationEnvironment",
     "t": "DWord",
     "v": "0",
     "o": "1"
    },
    {
     "p": "HKLM:\\SOFTWARE\\Policies\\Microsoft\\Windows\\Explorer",
     "n": "HideRecommendedSection",
     "t": "DWord",
     "v": "0",
     "o": "1"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": true
  },
  {
   "id": "WPFToggleStickyKeys",
   "group": "Preferences",
   "name": "Sticky Keys",
   "desc": "Toggles the Sticky Keys, which activate when clicking shift rapidly.",
   "reg": [
    {
     "p": "HKCU:\\Control Panel\\Accessibility\\StickyKeys",
     "n": "Flags",
     "t": "DWord",
     "v": "506",
     "o": "58"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFToggleTaskbarAlignment",
   "group": "Preferences",
   "name": "Taskbar Centered Icons",
   "desc": "Toggles the Taskbar alignment either to the left or center.",
   "reg": [
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced",
     "n": "TaskbarAl",
     "t": "DWord",
     "v": "1",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": true
  },
  {
   "id": "WPFToggleTaskbarSearch",
   "group": "Preferences",
   "name": "Taskbar Search Icon",
   "desc": "Toggles the Search Button on the Taskbar.",
   "reg": [
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Search",
     "n": "SearchboxTaskbarMode",
     "t": "DWord",
     "v": "1",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFToggleTaskView",
   "group": "Preferences",
   "name": "Taskbar Task View Icon",
   "desc": "Toggles the Task View Button in the Taskbar.",
   "reg": [
    {
     "p": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Advanced",
     "n": "ShowTaskViewButton",
     "t": "DWord",
     "v": "1",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFToggleGameMode",
   "group": "Preferences",
   "name": "Game Mode",
   "desc": "Toggles Windows prioritizes gaming performance by allocating system resources to games.",
   "reg": [
    {
     "p": "HKCU:\\Software\\Microsoft\\GameBar",
     "n": "AllowAutoGameMode",
     "t": "DWord",
     "v": "1",
     "o": "0"
    },
    {
     "p": "HKCU:\\Software\\Microsoft\\GameBar",
     "n": "AutoGameModeEnabled",
     "t": "DWord",
     "v": "1",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFToggleLongPaths",
   "group": "Preferences",
   "name": "Enable Long Paths",
   "desc": "Toggles support for file paths longer than 260 characters in Explorer.",
   "reg": [
    {
     "p": "HKLM:\\SYSTEM\\CurrentControlSet\\Control\\FileSystem",
     "n": "LongPathsEnabled",
     "t": "DWord",
     "v": "1",
     "o": "0"
    }
   ],
   "svc": [],
   "inv": "",
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFFeaturesdotnet",
   "group": "Features",
   "name": ".NET Framework (Versions 2, 3, 4) - Enable",
   "desc": ".NET and .NET Framework is a developer platform made up of tools, programming languages, and libraries for building many different types of applications.",
   "feat": [
    "NetFx4-AdvSrvs",
    "NetFx3"
   ],
   "inv": "",
   "reg": [],
   "svc": [],
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFFeatureshyperv",
   "group": "Features",
   "name": "Hyper-V - Enable",
   "desc": "Hyper-V is a hardware virtualization product developed by Microsoft that allows users to create and manage virtual machines.",
   "feat": [
    "Microsoft-Hyper-V-All"
   ],
   "inv": "",
   "reg": [],
   "svc": [],
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFFeatureslegacymedia",
   "group": "Features",
   "name": "Legacy Media Components (WMP, DirectPlay) - Enable",
   "desc": "Enables legacy programs from previous versions of Windows.",
   "feat": [
    "WindowsMediaPlayer",
    "MediaPlayback",
    "DirectPlay",
    "LegacyComponents"
   ],
   "inv": "",
   "reg": [],
   "svc": [],
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFFeaturewsl",
   "group": "Features",
   "name": "Windows Subsystem for Linux (WSL) - Enable",
   "desc": "Windows Subsystem for Linux is an optional feature of Windows that allows Linux programs to run natively on Windows without the need for a separate virtual machine or dual booting.",
   "feat": [
    "VirtualMachinePlatform",
    "Microsoft-Windows-Subsystem-Linux"
   ],
   "inv": "",
   "reg": [],
   "svc": [],
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFFeaturenfs",
   "group": "Features",
   "name": "Network File System (NFS) - Enable",
   "desc": "Network File System (NFS) is a mechanism for storing files on a network.",
   "feat": [
    "ServicesForNFS-ClientOnly",
    "ClientForNFS-Infrastructure",
    "NFS-Administration"
   ],
   "inv": "nfsadmin client stop\nSet-ItemProperty -Path 'HKLM:\\SOFTWARE\\Microsoft\\ClientForNFS\\CurrentVersion\\Default' -Name 'AnonymousUID' -Type DWord -Value 0\nSet-ItemProperty -Path 'HKLM:\\SOFTWARE\\Microsoft\\ClientForNFS\\CurrentVersion\\Default' -Name 'AnonymousGID' -Type DWord -Value 0\nnfsadmin client start\nnfsadmin client localhost config fileaccess=755 SecFlavors=+sys -krb5 -krb5i",
   "reg": [],
   "svc": [],
   "undo": "",
   "explorer": false
  },
  {
   "id": "WPFFeatureRegBackup",
   "group": "Features",
   "name": "Registry Backup (Daily Task 12:30am) - Enable",
   "desc": "Enables daily registry backup, previously disabled by Microsoft in Windows 10 1803.",
   "feat": [],
   "inv": "New-ItemProperty -Path 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Configuration Manager' -Name 'EnablePeriodicBackup' -Type DWord -Value 1 -Force\n      New-ItemProperty -Path 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Configuration Manager' -Name 'BackupCount' -Type DWord -Value 2 -Force\n      $action = New-ScheduledTaskAction -Execute 'schtasks' -Argument '/run /i /tn \"\\Microsoft\\Windows\\Registry\\RegIdleBackup\"'\n      $trigger = New-ScheduledTaskTrigger -Daily -At 00:30\n      Register-ScheduledTask -Action $action -Trigger $trigger -TaskName 'AutoRegBackup' -Description 'Create System Registry Backups' -User 'System'",
   "reg": [],
   "svc": [],
   "undo": "Remove-ItemProperty -Path 'HKLM:\\SYSTEM\\CurrentControlSet\\Control\\Session Manager\\Configuration Manager' -Name 'EnablePeriodicBackup' -ErrorAction SilentlyContinue",
   "explorer": false
  },
  {
   "id": "WPFFeatureEnableLegacyRecovery",
   "group": "Features",
   "name": "Legacy F8 Boot Recovery - Enable",
   "desc": "Enables Advanced Boot Options screen that lets you start Windows in advanced troubleshooting modes.",
   "feat": [],
   "inv": "bcdedit /set bootmenupolicy legacy",
   "reg": [],
   "svc": [],
   "undo": "bcdedit /set bootmenupolicy standard",
   "explorer": false
  },
  {
   "id": "WPFFeatureDisableLegacyRecovery",
   "group": "Features",
   "name": "Legacy F8 Boot Recovery - Disable",
   "desc": "Disables Advanced Boot Options screen that lets you start Windows in advanced troubleshooting modes.",
   "feat": [],
   "inv": "bcdedit /set bootmenupolicy standard",
   "reg": [],
   "svc": [],
   "undo": "bcdedit /set bootmenupolicy legacy",
   "explorer": false
  },
  {
   "id": "WPFFeaturesSandbox",
   "group": "Features",
   "name": "Windows Sandbox - Enable",
   "desc": "Windows Sandbox is a lightweight virtual machine that provides a temporary desktop environment to safely run applications and programs in isolation.",
   "feat": [
    "Containers-DisposableClientVM"
   ],
   "inv": "",
   "reg": [],
   "svc": [],
   "undo": "",
   "explorer": false
  }
 ],
 "debloat": [
  {
   "id": "Microsoft.WindowsFeedbackHub",
   "group": "Debloat",
   "name": "Feedback Hub",
   "desc": "Allows users to submit bug reports, feature suggestions, and diagnostic data directly to Microsoft.",
   "store": "9NBLGGH4R32N"
  },
  {
   "id": "Microsoft.GetHelp",
   "group": "Debloat",
   "name": "Get Help",
   "desc": "Provides access to automated troubleshooting guides, support documentation, and direct Microsoft customer assistance.",
   "store": "9PKDZBMV1H3T"
  },
  {
   "id": "Microsoft.OutlookForWindows",
   "group": "Debloat",
   "name": "Outlook for Windows",
   "desc": "Provides modern email management, calendar scheduling, and contact organization features.",
   "store": "9NRX63209R7B"
  },
  {
   "id": "MSTeams",
   "group": "Debloat",
   "name": "Microsoft Teams",
   "desc": "Facilitates instant messaging, video conferencing, file sharing, and workspace collaboration.",
   "store": "XP8BT8DW290MPQ"
  },
  {
   "id": "Clipchamp.Clipchamp",
   "group": "Debloat",
   "name": "Clipchamp",
   "desc": "Provides a user-friendly video editor with built-in templates, effects, and timeline editing tools.",
   "store": "9P1J8S7CCWWT"
  },
  {
   "id": "Microsoft.MicrosoftOfficeHub",
   "group": "Debloat",
   "name": "Microsoft 365",
   "desc": "Serves as a centralized launcher and dashboard for accessing cloud-based Microsoft 365 apps and recent documents.",
   "store": "9WZDNCRD29V9"
  },
  {
   "id": "Microsoft.ZuneMusic",
   "group": "Debloat",
   "name": "Media Player",
   "desc": "Plays local audio and video files with modern playlist management and casting capabilities.",
   "store": "9WZDNCRFJ3PT"
  },
  {
   "id": "Microsoft.BingSearch",
   "group": "Debloat",
   "name": "Bing Search",
   "desc": "Integrates Microsoft Bing search capabilities and web services directly into the operating system.",
   "store": "9NZBF4GT040C"
  },
  {
   "id": "MicrosoftCorporationII.QuickAssist",
   "group": "Debloat",
   "name": "Quick Assist",
   "desc": "Enables secure remote technical support and screen sharing over an internet connection.",
   "store": "9P7BP5VNWKX5"
  },
  {
   "id": "Microsoft.Windows.DevHome",
   "group": "Debloat",
   "name": "Dev Home",
   "desc": "Provides a specialized dashboard for software developer environment setups, repository syncing, and hardware widgets.",
   "store": "9N8MHTPHNGVV"
  },
  {
   "id": "MicrosoftWindows.CrossDevice",
   "group": "Debloat",
   "name": "Mobile Devices",
   "desc": "Manages system-level background connectivity with paired mobile devices. Removing this may disable cross-device features such as phone screen mirroring, file transfer, and mobile hotspot handoff integrated into Windows Settings.",
   "store": "9NTXGKQ8P7N0"
  },
  {
   "id": "Microsoft.Todos",
   "group": "Debloat",
   "name": "To Do",
   "desc": "Creates, tracks, and synchronizes personal tasks, smart lists, and daily reminders.",
   "store": "9NBLGGH5R558"
  },
  {
   "id": "Microsoft.PowerAutomateDesktop",
   "group": "Debloat",
   "name": "Power Automate",
   "desc": "Automates repetitive workflows and desktop tasks using low-code visual scripting.",
   "store": "9NFTCH6J7FHV"
  },
  {
   "id": "Microsoft.YourPhone",
   "group": "Debloat",
   "name": "Phone Link",
   "desc": "Synchronizes text messages, phone notifications, photos, and calls from a mobile device to the desktop.",
   "store": "9NMPJ99VJBWV"
  },
  {
   "id": "Microsoft.MicrosoftStickyNotes",
   "group": "Debloat",
   "name": "Sticky Notes",
   "desc": "Creates quick, floating text notes on the desktop that automatically sync across devices.",
   "store": "9NBLGGH4QGHW"
  },
  {
   "id": "Microsoft.WindowsSoundRecorder",
   "group": "Debloat",
   "name": "Sound Recorder",
   "desc": "Records and trims live audio inputs with simple microphone adjustment controls.",
   "store": "9WZDNCRFHWKN"
  },
  {
   "id": "Microsoft.WindowsAlarms",
   "group": "Debloat",
   "name": "Clock",
   "desc": "Features world clocks, alarms, countdown timers, stopwatches, and dedicated focus session tracking.",
   "store": "9WZDNCRFJ3PR"
  },
  {
   "id": "Microsoft.Paint",
   "group": "Debloat",
   "name": "Paint",
   "desc": "Provides built-in digital sketching, basic image editing, and pixel-level graphic manipulation tools.",
   "store": "9PCFS5B6T72H"
  },
  {
   "id": "Microsoft.WindowsNotepad",
   "group": "Debloat",
   "name": "Notepad",
   "desc": "Provides a lightweight text editor with multi-tab support for plain text files and code snippets.",
   "store": "9MSMLRH6LZF3"
  },
  {
   "id": "Microsoft.ScreenSketch",
   "group": "Debloat",
   "name": "Snipping Tool",
   "desc": "Captures screenshots or screen recordings with built-in markup, image cropping, and optical character recognition (OCR).",
   "store": "9MZ95KL8MR0L"
  },
  {
   "id": "Microsoft.Copilot",
   "group": "Debloat",
   "name": "Copilot",
   "desc": "Launches the Microsoft AI companion for contextual answers, creative writing assistance, and intelligent web search.",
   "store": "9NHT9RB2F4HD"
  },
  {
   "id": "Microsoft.WindowsCalculator",
   "group": "Debloat",
   "name": "Calculator",
   "desc": "Performs standard arithmetic, scientific operations, programming calculations, and unit conversions.",
   "store": "9WZDNCRFHVN5"
  },
  {
   "id": "Microsoft.WindowsCamera",
   "group": "Debloat",
   "name": "Camera",
   "desc": "Captures photographs and records video files via connected webcams or imaging hardware.",
   "store": "9WZDNCRFJBBG"
  },
  {
   "id": "Microsoft.Windows.Photos",
   "group": "Debloat",
   "name": "Photos",
   "desc": "Organizes, views, and crops local images with basic color adjustment and album creation tools.",
   "store": "9WZDNCRFJBH4"
  },
  {
   "id": "Microsoft.BingNews",
   "group": "Debloat",
   "name": "News",
   "desc": "Aggregates breaking news headlines, personalized article feeds, and world current events.",
   "store": "9WZDNCRFHVFW"
  },
  {
   "id": "Microsoft.BingWeather",
   "group": "Debloat",
   "name": "Weather",
   "desc": "Displays local real-time weather tracking, radar maps, and historical meteorological forecasts.",
   "store": "9WZDNCRFJ3Q2"
  },
  {
   "id": "Microsoft.GamingApp",
   "group": "Debloat",
   "name": "Xbox App",
   "desc": "Serves as the primary gaming library manager, social community interface, and PC Game Pass dashboard.",
   "store": "9MV0B5HZVK9Z"
  },
  {
   "id": "Microsoft.XboxGamingOverlay",
   "group": "Debloat",
   "name": "Xbox Game Bar",
   "desc": "Provides customizable in-game status widgets, audio balancing sliders, system monitoring tools, and gameplay recording.",
   "store": "9NZKPSTSNW4P"
  },
  {
   "id": "Microsoft.XboxIdentityProvider",
   "group": "Debloat",
   "name": "Xbox Identity Provider",
   "desc": "Manages Xbox network user authentication and background account validation for connected titles. Warning: removing this may break Microsoft account sign-in for non-Xbox games and apps that rely on this authentication pipeline.",
   "store": "9WZDNCRD1HKW"
  },
  {
   "id": "Microsoft.XboxSpeechToTextOverlay",
   "group": "Debloat",
   "name": "Xbox Speech To Text Overlay",
   "desc": "Provides system-level live accessibility captions and voice-to-text translation for gaming chat networks.",
   "store": ""
  },
  {
   "id": "Microsoft.Xbox.TCUI",
   "group": "Debloat",
   "name": "Xbox TCUI",
   "desc": "Provides core account connection UI modules for single sign-on flows within game titles. Warning: removing this may break Microsoft account authentication in games and apps that do not otherwise require the Xbox app.",
   "store": ""
  },
  {
   "id": "Microsoft.StartExperiencesApp",
   "group": "Debloat",
   "name": "Start Experiences App",
   "desc": "Powers the Windows Widgets board, delivering a personalized feed of news, weather, sports, and finance content.",
   "store": "9PC1H9VN18CM"
  },
  {
   "id": "Microsoft.MicrosoftSolitaireCollection",
   "group": "Debloat",
   "name": "Solitaire Collection",
   "desc": "Bundles built-in card game modes including Klondike, Spider, FreeCell, Pyramid, and TriPeaks alongside daily challenges.",
   "store": ""
  },
  {
   "id": "Microsoft.ZuneVideo",
   "group": "Debloat",
   "name": "Movies & TV",
   "desc": "The default video player and storefront for purchasing or renting media.",
   "store": "9WZDNCRFJ3P2"
  }
 ],
 "apps": [
  {
   "id": "Brave.Brave",
   "name": "Brave",
   "cat": "Browsers",
   "desc": "Brave is a privacy-focused web browser that blocks ads and trackers, offering a faster and safer browsing experience.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAFSUlEQVR42u2aa2xURRTHf3PvLgW2tAVaEBYTWnzUViqENgUBaQigEmI1NIiJCeJbQUwQBVIoiKmhEmOgyjvyMAQFleADTH1AGoRClVYosC2ghYpgFQnyaLfdO+OH2+7dR6lYuqXbeL7duXPP/M+cx5xz5gqaofqsZEU7IPvHR8S13on2DPx6BBHhALw5QbRwAx+IVSPMSQu33Q/UQthrQITj7geZUDiTrdVU2cuJnrsJYmKbn3jpAkb246izp9qRBrrFoGWv+nfwAN26o2WvhOgeN1cA0cuJSEhCxDnRX8tH9O1//d/2vhV91lKI7ePl0XZOrOvo03IRIye0qi2rwi8wlmeDYYTQBzQNfUYe4t4H/MdrLkNnBwifzORCNerwARAg7k6H7nE+aCXU1kAXh7WT901A1zSM/DkgZWgE0MZNDgZ/oRrP7Eeh9iqi3wBwxsPZU6iKQyZQAKEhEgdD737wWyWq6gR0jcSWtwWie1pCjBiPVvETcuem0JiQcCagv7Pd2mnDg7FwKspV0jL7TU5Dn78WdN07ZrzyCOr08dA4sfrjDNTXeZ/l5mUm+C4ORL8BpkP2cjbrvCIhCeFMgM5dUUeKkVuX++QHbtTvVaHzAZGaAZ0iTGFcJcjP1pvj/RPRxmQh0sdCRGdU9RnUp6uR337SYHqTEA8/ZUYbdw1qXwHym62o8lLktjWI1AzEbQPBHoEYkoHa+1VoNKANHeez+0u9Nq6O/YiRPxfPM6OQKxcg7HZISLY+TEhGaDpyxXw8T4/CeC8bVV7awEgiNy+z1hh2f+g0oC6etyqgyOjgCTVXzF232f3DYaULWVGK/G5b04wjo/zWCNlBpg7vt46DF99A9E9s2tTSRqMqXdZ3leWItNFNz01IQn92oc8aRSEU4MgBK0Y7otDnrUb08T+BRcowRMpQVJUVSdTpCsSQDERSakBUi0fPXgWObl5zUmUHQphKXLmEOllmPUf3QF+wFmL7WKDSx0KdGyJjrHmOKPDUI9LHWPPinGYIjepuCfrzUbjyd2izUVW2H3F7ijXQ8xb0easxZmaaDrkhD+pqsC0vgIt/mn2DqB7ILzciP3y3wf5saDlroGfvAN5FhDyZ8/UD7252dUDjcVjnRm5YgjF3Mqq2BnX1MsacScgP3oZ6dyMXhE8a0Rzv1hfAVeIDpMF0i7620gYfc1CFn6N2bUNVlvszMQxk8a6AIteNch1sg4Km3o1ylSAGDvVp1HQK1kpGJlrWC6Ak6vw51J4d/u9tdn+By0tN32mLeiBQ1dqohxB33GNVZi8tRp+Wi6o6jvr1JPqMPPRpuRDX15yTlIoYMT6AZxFtVlKqsgBbtUegv74eVelCxCehSgoxZk8yowogBiSjTXwOW/4O1C/HEPF3gW67YftveVdC07Ct2wtdI4Ns21gwxUoTAhe7cxD6oo2gaUH1hGfq8P9czLS8pJQSdbS4yWpNe+xlvxzfSzGx5jtNa+KALG4R+BuqidUPu6+Z49uWbDULmMaxxMHY3tqCSE5rmldgRGqTxlYXB7b8ndfuLhge5PtvAgLtyblBNu+li+fxTH8Qaq+2fWdOpAxDn/Mu2CNa2OB0Yyyejjq07+b0hdShfRg5U1rUpFLnTmPkPHFD4FulsaVOlGG8moUs+AjUdShTKWTBFoxZE1EnDrev5q4YNBz9+UVBSZqX/qrGWJGDKt3TPpu7qvR7PDMzkbuCKy+1ezuemZmtCj6k7XUxeKQZfQC5bjHqYCH8fz/QAe8HtOYukQmD69aOcUsZjlpoxNwxNBBuWvDF2rF+9gjH323+ASkNGYl0BksEAAAAAElFTkSuQmCC"
  },
  {
   "id": "Google.Chrome",
   "name": "Chrome",
   "cat": "Browsers",
   "desc": "Google Chrome is a widely used web browser known for its speed, simplicity, and seamless integration with Google services.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEGklEQVR42u2aS2xUVRjHf+feebYdMrYM0g4KlaEtWtyQlGrraFRISEwMAaOGKkrYGKOJC1aSaIKNbuzGmCi60USJVYKsuiBpExJsKY3EgIQ+mJK02JZ2+nD6mNe9xwUh9s7g9E57O/Q2fss7M2f+/+9xzv/7zhXksOebZyVrwNo/LBH/9ZlYy8DNEBF2AJ6LiGI38JlYFWxuit28nxkF20dA2NH7WSlkZ3NYudgGr6A+pLInpPLYJoWyEkGxW7CQlMTiMBTVuTas0dmv0T+qr50UqtykcPRZF/UhFUWY+03viM43HUmu3NIeHIESj+DdvS721joQYnlrXOzTaGlLMD0nC1sDwVKFL970sG/X8sEDNFSpfHXUy47NSuFq4IktKp++6qbYnY18Zl7SOaDRE9EY/1syNSfxeaG0WFD7iEpjtUrwISPYgE/QUOWgfzS5+im02S/48ogXf7ERfGxB8sNvKX7tSZHKkdYCeKbGwbHnnARL7xL5qSvFqfbk6kfA7YDmVzxZ4AfGdE60xhmPLe0LCVy4kab7ZprjL7kZm5HLBp83gYN1TrYFjOG/flvn+I8LxFP5/XE8BZ+cTSALdZD5iwWvP+00PJuIST4+E88b/OJoFOwkPlTnpMhlTJ2v25NEH7ASMUVAAPt2GbMtcken43raHlronixYbOevppHSJmKuuiL7a103NbCLmMs8eHQJw1FzYqzcL6gqV/MG1j+q89eUbg2BzBN3ak6im0yf3ZUqH+x3503g244kpzt1+/YD/iJhXQ3MJWTW4isRcGbM5bSwBoYnjaFUFdhSqjBkog4mYpLfB5cu+K0B404XW7CQQO9INtD6kGqKQNeARtfA0gQ+P+yhrOTfYp+el9al0OAdnYkMofZirQOrssipQlVGP9A3oltHQALnrxlP3dDDCuGd1rTUddtVihbtdMk09I5o1mqhX7pTzGcU8zsvuLKkdd4NCXC4wWV4djmi5ewplkVgek5yutMoOwMbBB8dcONeQSCaGp1Ulxth/HwptTo98ZnuFIPjxtx88lGVliZvllYy4/m3wi6OhI3e/3NY4+qQtjoEEmk40RrPmiDUVCicOubl5d1OHIo5cdjS5OGNRqdhI0ikoaUtufpjlceDCp+95rlvUx+dlVzsS9MT0RibudvUuxyw0adQU6EQrnGwM6hk7WC6hJNnE1y4kS7MXChYqnDykJutG1euRhaSkuZzCTr7tcLNhW5P6rz3XZy2P9Kmhd39bCiq8/738WWBt2y0uC2g8HbYxVM7VFSTLonOSlovpTi3xBimoON1n1ewZ7tKfUilMqBQ5hP4PILpecnMvGRyVjIwpnM5onHllraiyP1/P7BmCOS6RMYG163r45bSjlG4h3l9RMBuUViMdX297GHH123+AQ0dkROUQspUAAAAAElFTkSuQmCC"
  },
  {
   "id": "Hibbiki.Chromium",
   "name": "Chromium",
   "cat": "Browsers",
   "desc": "Chromium is the open-source project that serves as the foundation for various web browsers, including Chrome.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACXElEQVR42u2aX2/SUBjGn1P6T5mWiQ4KzrkpDh2b7k4vTHSL0V35Edydn8k7/QyLiXLjEkP8E2NwLGsDEhhGBRKlZdFBS8ELZxDKyJaQtIf0vXyb0zy/856e9zw5JRgSz5487cAF8ejxOjnsGXGz8KOAEBqEDwNhaBPfr5UB5cHQNvv9VaC+AoTG2bctIQ/AA/AAPADHgh35CzkWFy/NIhwJI3g2CFEUwfM8rLaFxn4Dek1DtVxFqViCrunu6QOEECRuJLBwPQGe5480JrWZQj772fkKcDyHlfurCMmh443jWOeXEMMwuHPvrk18q9WCklFQzBewV98DCOCfmIAclTF/bR5SQHLHNxBfiEOOyj25ZqOJ5PMkaj9+9uT1mga9pkHdVhCLx2BZbWcBfD4fFpeXbPm3r9/YxPdHTs05v42G5BAEUeidZU3HbmGXjj4QksO23LcvX+lpZCf9J2w5Xa/TAzBov2+ZJj0AhmEM6MQcPQC/f+3bcpJ0mh6AyveyLReZjtIEUEGz0eytQEDCzOwMHQCWZSGT3rLlb96+hcngmaFjL8djmIvNOX+UULdVnL8wjXCk2xMEUcDawzUomR0U80XU63UQEPhPHZyFrl6BNBnA+9Q75wHa7TY2k6+w8mAVU+Gp7otZFovLSwOPGq5zZIZh4OXGC6Q/pAdurYeFabbc48g6nQ62Pn6CktnpOrJzQQii8NeRWQeOTNNRLVdQKozGkY3cUpqmiZyaRU7NeqbeA/AAPAAPgAKAYZfIoOC6dTyWEI1V+Kd5fD5imqrwv9bx+tmDxt9t/gCb5dp7rceb2gAAAABJRU5ErkJggg=="
  },
  {
   "id": "Microsoft.Edge",
   "name": "Edge",
   "cat": "Browsers",
   "desc": "Microsoft Edge is a modern web browser built on Chromium, offering performance, security, and integration with Microsoft services.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAA1ElEQVR42mNkwANWpEX/ZxgEIGLWUkZccoyD2eHEeIRxKDgcn0eYhprj0d3KxDDEAdNQC330WBjyMcA4FEMfIwmNemDUA6MeGPXAgAEWahhiGpfCoGTtQJKe2wd2M5xbvnA0BkaTEC5waFIXw/Orl0ZjYNQDIzYP2OWV4ZXfUJzJ8PPL59EYGE1Co8XoqAdGPTDqgaFZkX15/ZJha03xaAyMjsyNxsCoB0Y9MOqBUQ8MbQ/gm0RmGALTrcMjCQ3FWIC5efhk4qEUC8huHV6LPYbichsAtLdGWOxatzIAAAAASUVORK5CYII="
  },
  {
   "id": "Mozilla.Firefox",
   "name": "Firefox",
   "cat": "Browsers",
   "desc": "Mozilla Firefox is an open-source web browser known for its customization options, privacy features, and extensions.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEDklEQVR42u2aa0wUVxTHf7sgLLAgIiBgV0BRpIraUKhrRSImaqsCRo0xmpi2xsS2PvjQNP3QxDSa9IOJSbXVxDRpGqmJ4jNqNLFYg4gSMfgERfFJFASFAvLe7Ye7Zl122Ae9szDE82V37py5c/73nHted3S4IGu+2coQIN3OUl2/94ay4J4A0WlBcFdA9FoTvq+sejROeq2tfl8taF4DOi2uvpMJaZn8pc4WlwRTMyEhFaJMEBwGen/oaoemenh2F+6VQWUpdHUMIROamAbT5kJPF7yogZbXYOkFYzhEx0PidEicBnqbwjvaoOwk/L0fWhoHGcCYBCHsy6eu+UJHw6w8yFoJBqMY62yH03vhYiFYrYOogeAw+PBTSJgKo2LAaoGGWqg4B49uOfIaR8GK7yF1jn3sehEU/CQ06NM9EBQKC9eBORf8Axzv9XYDVqithu5O+3jra/jjB1jwFcz/UoxNzxZa+f076On2SgS/rWbTVq+eCIsUm3JcCnzzKyRngN7PkaepDvZuhrJTwryU6P41CDCIvQEQORYi4uDmBRXdaPQ4yF4NpsmwYReERzvztDTC7q+Fx3FHp/bA49v267QFMDNHJQAjAuGLn6HmuvgNDFaI7xb480d49dyzOS0WOLHLcWzJtxASrgKA7DViA076GEZGKfNcPQMPKrzbRw9vwPMH7+wro9CyVAABBpizEhqeQcaS/vmKCgbmDKquOF7PzBUalwYgZZZYmdjx4D9Cmae2GuoeiriwdjtkrvAcQP2jPt7NCClmiQCSM2yaCHJtCrHjYfM+iJsAJUc8B9DxxnlsUrpEAB8ku+dpqoO8fDCEiMDUn/tUjCdG5zFTikQAEbEehMQASPrIBqbB+yTQ6Z0xEgEEhbrniZ0AOtt04ZFeOHI9TJmt8M4wH9cDUSb7/9QsOxh3lL5I5E/OQUUigM429zwxifYcf0wiZC53/0z8FMjbonyvrVkigFcvPJjJT8SLt5SzCbJWKWtCp4NPFsOGXyCwH8/WWCsxG31apbzR3Nl27kYw50D5WZEb9XSLedI/dz/fkzsSAVRdFis2EIqOh8/WDyA6X5ZoQpWXoL3Vd5V6SyNUl0sE0NUBpcd8B6C4EHp7JLvR8wXw5l/1hW9+CcUHVUin25rh6E71ARTuEMW+KhVZ+VkoPa6e8Of/gtvFKnfmDu+AG//IF/7qGTj5G+q3Fi29omy8dESO4FYrFO2HA9tESerTvtCMebA0H0IjBvZ8U52w+Tslg9iZM4SI6mv2MtF980jweig+BCWH/3ePVF57Xe8HSWmiejNNhtFjwWDrXLS3itzmSSXcvQI1FaIjwfvzgWFwRubqEBkNHLcOj1NKLWrhrczDQwNa08K7sg6vjz20+LnNf0KKPlgo7JPKAAAAAElFTkSuQmCC"
  },
  {
   "id": "Mozilla.Firefox.ESR",
   "name": "Firefox ESR",
   "cat": "Browsers",
   "desc": "Mozilla Firefox is an open-source web browser known for its customization options, privacy features, and extensions. Firefox ESR (Extended Support Release) rece",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEDklEQVR42u2aa0wUVxTHf7sgLLAgIiBgV0BRpIraUKhrRSImaqsCRo0xmpi2xsS2PvjQNP3QxDSa9IOJSbXVxDRpGqmJ4jNqNLFYg4gSMfgERfFJFASFAvLe7Ye7Zl122Ae9szDE82V37py5c/73nHted3S4IGu+2coQIN3OUl2/94ay4J4A0WlBcFdA9FoTvq+sejROeq2tfl8taF4DOi2uvpMJaZn8pc4WlwRTMyEhFaJMEBwGen/oaoemenh2F+6VQWUpdHUMIROamAbT5kJPF7yogZbXYOkFYzhEx0PidEicBnqbwjvaoOwk/L0fWhoHGcCYBCHsy6eu+UJHw6w8yFoJBqMY62yH03vhYiFYrYOogeAw+PBTSJgKo2LAaoGGWqg4B49uOfIaR8GK7yF1jn3sehEU/CQ06NM9EBQKC9eBORf8Axzv9XYDVqithu5O+3jra/jjB1jwFcz/UoxNzxZa+f076On2SgS/rWbTVq+eCIsUm3JcCnzzKyRngN7PkaepDvZuhrJTwryU6P41CDCIvQEQORYi4uDmBRXdaPQ4yF4NpsmwYReERzvztDTC7q+Fx3FHp/bA49v267QFMDNHJQAjAuGLn6HmuvgNDFaI7xb480d49dyzOS0WOLHLcWzJtxASrgKA7DViA076GEZGKfNcPQMPKrzbRw9vwPMH7+wro9CyVAABBpizEhqeQcaS/vmKCgbmDKquOF7PzBUalwYgZZZYmdjx4D9Cmae2GuoeiriwdjtkrvAcQP2jPt7NCClmiQCSM2yaCHJtCrHjYfM+iJsAJUc8B9DxxnlsUrpEAB8ku+dpqoO8fDCEiMDUn/tUjCdG5zFTikQAEbEehMQASPrIBqbB+yTQ6Z0xEgEEhbrniZ0AOtt04ZFeOHI9TJmt8M4wH9cDUSb7/9QsOxh3lL5I5E/OQUUigM429zwxifYcf0wiZC53/0z8FMjbonyvrVkigFcvPJjJT8SLt5SzCbJWKWtCp4NPFsOGXyCwH8/WWCsxG31apbzR3Nl27kYw50D5WZEb9XSLedI/dz/fkzsSAVRdFis2EIqOh8/WDyA6X5ZoQpWXoL3Vd5V6SyNUl0sE0NUBpcd8B6C4EHp7JLvR8wXw5l/1hW9+CcUHVUin25rh6E71ARTuEMW+KhVZ+VkoPa6e8Of/gtvFKnfmDu+AG//IF/7qGTj5G+q3Fi29omy8dESO4FYrFO2HA9tESerTvtCMebA0H0IjBvZ8U52w+Tslg9iZM4SI6mv2MtF980jweig+BCWH/3ePVF57Xe8HSWmiejNNhtFjwWDrXLS3itzmSSXcvQI1FaIjwfvzgWFwRubqEBkNHLcOj1NKLWrhrczDQwNa08K7sg6vjz20+LnNf0KKPlgo7JPKAAAAAElFTkSuQmCC"
  },
  {
   "id": "Ablaze.Floorp",
   "name": "Floorp",
   "cat": "Browsers",
   "desc": "Floorp is an open-source web browser project that aims to provide a simple and fast browsing experience.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAzUlEQVR42mNkwANWVvX8ZxgEILythBGXHONgdjgxHmEcCg7H5xGmoeZ4dLcyMQxxwDTUQh89FoZ8DDAOxdDHSEKjHhj1wKgHRj0wYICFGoaYBroxKJrokqTnzokLDOc27x2NgdEkhAscWriW4cWtB6MxMOqBEZsH7OKD8cpvbJ3G8PPb99EYGE1Co8XoqAdGPTDqgVEPjHqAYXRkbjQJjXpg1AOjHhj1wEB5AN8kMsMQmG4dHkloKMYCzM3DJxMPpVhAduvwWuwxFJfbAAD/mUFoRhBNbgAAAABJRU5ErkJggg=="
  },
  {
   "id": "ImputNet.Helium",
   "name": "Helium",
   "cat": "Browsers",
   "desc": "Private, fast, and honest web browser.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAFhElEQVR42u2aa0yTVxjHf29bS1tXaHkLqMiQirChMi5zajRZIvMeFzMd2WaUKBpjFmdYZJ9mlmzZB7PN6ViWaZxZNs2iUaMxMgVviQRvyKJxTiHIHZRboaWF0su7D2CzClJgL4yanS9Nn3P7/89znuc85zmvwCBF98cXEuOgOFJ3Cc+rE8Yz8KEQEYIB+GBEFMEG/lmsCoK8KIJt9Z/VQtBrQAjG1e+3hYK5qOQaSKNQsVQfzyJ9HOm6KUwLMWBUagFoc3dR3dNOiaOBi7ZHFNoq6Pa6x8cWMiq15ETOJ9uUhkGpGVIfi6eLgy2l7G26Rrun+78jsC48md3Ri30rPdzS5u5iZ/15jlruja0NqAUlP768igMvvz1i8ADhKi2HYleTF7OCCYJibAhMEBQcnraG9eGvyWaIm8Q0fp22ZkQkht0jL2YlK8MSZPcmq8IS2TN12egSWBee/K9W/rKtkgUPDxJ650tS/vqBw213+mki0zhrdAgYlVp2Ry8eMfib9noyK4/xXvhsbiVuJTdqIbn1BRxpu+vX7uvoJYQN0ZsN6xzIiZw/ZIO9aa/nrLWMSqcFhSCQECJS1FnDtog5bI+YC0CixoRL8vBNUzHrwpN9fUWVjh2R8/i88Yp8BLQKFdmmtIDtHrs62Vpzhgu2igHrN4qpfv9na6Oo6Wnv126zmMbux1dxSh55CCzRxwc8pB67Osko/5mqPkBxaiNzJkbjkbwU2WuwuLswhxj9+pztKCNZO6nfWKJKR4beTL61XB4CGaHmgG221Z6hqqcdtaBk79TlbBBTfNc9t+TF5nViVGq52llNubOV245Gfmu7y+npHww43luh0+UjkKqdPGj9bUcDBdbebbNn6jKyxBTa3F0cb/8TCVhrSEJU6Xji6mRlxWE8ksQivZnCGVmk66YMOGaabrJ8NhAXYhi0/ve+lYpRh5ElpmDxdLGw7Ceq+7bTnifFXEvcglGlxaDU0up2+IK+586pNsrnRgO5tQqnBYDXdVNQIHDCct8HHqDOZeWo5R5qQckbumgAHnS3DDrmUANDWe4Dqr4QwNXnNRRC/2zNU9nTXwlp7C40HQFC3iRNBADF9lqckoc1hiQ/jxOrNpBpnIlL8nLLXg9AfEh4wJBbNhuodLZj1A18iN2w1/kM2OZxYvM4Mal0FCVkc7z9PpIksdY4E4NSw3dN12ly2xH6Yp9Ac8pGoNTRMKBXuGKrJLPyGB9GzGWLKR1ziBGTSkedy4qo1JEt9h5+PZKHfU3X2dV4EYB3DEm82qe1587Z1SAfgQu2R2w2pfeTf9Z4mU8nvclHkfN8smJ7LUvLf+ElpZo5umiUgsBtRyOtbgcAr2hM7ItZHnDOQmuFfAQKbRVYPF39YqH73c18r4/zk1U5LXiRsHqcXLQ98sthvmucybdTlwf0MK1uB5dslfIR6Pa6OdhSSm7UAj95rNrATUc9s7VRPtl1ex0ZejOLQ6dT1t2KW/KSoBFZETqDRI1pSKD2t5TQM4Q4aFjR6N6ma2wSUxFVOp/sk6gFbK/Np8frIVU3mXxrGUcsdymI3zDoITVYaXbbyWu+IX843e7pJre+gEOxq32y3suHwFdPiqhp7GCWNpJT5vdHDB5gZ915rB7n6GUl8mJWsElMYzTKgZYScurOje6d+OO6c5zpeCg7+NMdD8itLxj9S71L8rK+6gSHWktlXfkNVSdxS96xyQu5JC/ba/PZWH3K599HarBZVSfJqTs3IvCypBbDlBp2RM5js5jm56EC+fn9LSXkNd8YlsGOano9RFCSoTeTEWruTe6qDZhUE5GQaHE7epO79gYu2Cq4ZKscsp///31g3BMY7BGZIHhufTFeKYNRC08xvxgaCDYt/BPri/WxRzB+bvM3cmkn3R/GOtcAAAAASUVORK5CYII="
  },
  {
   "id": "LibreWolf.LibreWolf",
   "name": "LibreWolf",
   "cat": "Browsers",
   "desc": "LibreWolf is a privacy-focused web browser based on Firefox, with additional privacy and security enhancements.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAFKElEQVR42u2aa2yTVRjHf2+3dg62hU4KbOzCxjamyBAY0RgShESMJN4FkagoH3SIUWAQxUuiJoYgApHIGHxQNEG8IBL9sqGiYlRYiGNsA2S2TMbm6G4I66Bd1/rhaX3frqVr5d2ki8+XnvdcnvP8z3nOczmnCuFoj9fLtUAPKcqVmpRrWvAIgCgxIXgYIIaYE76frAZinAwxt/r9diHmd0CJydUPUqEYpni9GF0XB/PHwR1jYKYZckZCqkna2p3Q2ANVnbDfDhWt4PRcIyqUaoI1BfB0DphNkY3pcEG5DTY2QJfrPwSwJBs2FakrHS21O+H5GvioaYgBmAxQPg2enBBY/3s37G6C79rg5EVZaYMCqUa4MQVmW2BRBuQlBY7bcRqWV4PbOwQAjAbYcyvck6bWWR2wtg4+bwaPj5vZBGajqjJ/9fqshgL3p8OGKXJO/PRFCyw8FD2IqAG8NyNw5d9vhGePQk8fTEqG5RPh7jSYMCJwnM0B+1pgq1XKSfGwYzo8kqn22W6DkupBBLAkG3YWq99vnoRX6iExDt6aAstyIU4Jz6PXA1us8HIduDywsQhW5qvti6tEDXUHkGqChjvVA/vBH/DEEbjeBBWzoNgc+aQuD3zfBg8fFtX6cCY8miVtbU4oqITzvTo7sjUFqvBWByw/KisfrfCtl2HOQfihHb66TQxCSTWcdki7JQFW5evsiRPjxM776YVacLjlIEYj/C8dUHwAfu6AX7tg1mh4Y7LwWlun9luWK8B0A3DXONVJWR1iMQqToSR34LHne8W8vnYcZh+E5ktS7/ZCxTlYmSfW6LNmdRdGJ8C8sToCmDdGLe9uElP5zMTwB9bhhpfqYFIlrKiB10/IAfbTN3ZYcEjM8rJc4ak9vLoCmKFRkwN2+b03LbhfVSeUHoMHD0FOBaz7DeIVONwVmu/j2T5e6T7ebWrbTLOOwVyuxuEcvyAHLWtEcL/1p2Bvc2Bdy+XQPDdPhRV5Ui5IEr9w8mLoOa96B0YZ1XJXL4y+QuxTNk2EGYgWZarCa810pyvwe9DygSvd0qQaB3ZkKUaxXkGqoAxiQqN1KqkmcTahaFcTnLgYntfqfMhIDB1ia3e206UjAJtDLRcmC4AzPYF9zl4S/zAQ+T2ulk51i0cuTA4951UDOKKxInMs8ruvJbDP0iNgd4bnYzYFRqB+8vO63RJ6zqsGUHlOE2xlSki8zQZ9vijqyz/ha3sEeYQSOrgrtwlPbWRa0aojgIpzqk7mJcED6WLyym2iOqtqIpssxRhct8UqHnjBeHV32p2RLUjEAC73ibD/2PspMDIeVtfCDfslvIiElk4Ijo1erRcfsF5jmbbaJGLV1Yy+3SAr43cy26aBsw+63ZGNH58IpfmBws//SRZn+3TI9jlGuxM2NwzCvVCXC1YcU78fy4INRZFPNMcicY/bK7cRc38Uy7OxSM6Vn547qqafujuyXWckAfdTab5kaCPjIwvJNzVAYSWsPiYOb2dxYDZWZoVPzg5BUv/pLXBfulrX2AMv1kpI7BmAm0GBhRmw7qbAvHlvs2Rog57U+0G8ezM8lRPs8D5ugm/tUH9B4qZ4RazP5BSYaxFT2d8XlFnlfmhIrlW0tDgT3pkqCci/IbtTdD5atdH1anGUEUoLoCQnciDtTjGVmxuiO7CDer2eYJAsat5Y9XLXkgBeL7S5oNEBVV1Q2SpOyuX5/31guLyRhXlEJgaeW4fJK2Us7oJP5mGyA7G2CxpZh9mfPWLw7zZ/A/AY1RZ4Q8bSAAAAAElFTkSuQmCC"
  },
  {
   "id": "MullvadVPN.MullvadBrowser",
   "name": "Mullvad Browser",
   "cat": "Browsers",
   "desc": "Mullvad Browser is a privacy-focused web browser, developed in partnership with the Tor Project.",
   "icon": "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"
  },
  {
   "id": "TorProject.TorBrowser",
   "name": "Tor Browser",
   "cat": "Browsers",
   "desc": "Tor Browser is designed for anonymous web browsing, utilizing the Tor network to protect user privacy and security.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAF+ElEQVR42u2aW0yTZxjHfz1QSoEWSgragoJtwaqAiDgz1MlgZCJuyTRmi1uidzOb3iwmZpvJMl3ibrabRZfdLVu2uZltcQySzcMyRYaKE9RisVikLZVSW84H6WEXlc9T1BbKZs2eq6/f96bv//+cvud53k/EI2RP9echngDZ+9ubooc9Ez3JwCMhIooH4I8iIo438PdjFRPnIo437d9vhbi3gCgetf+AC8WzSGP2RzIJxrJ56Jdlo8vXkD4nFYVSDsDowDi+3iGcFjfWFgfWc3b8k4Enw4WSUhMp31TM8hqTAPhxMjo4ztlfzZw+3MbY8MR/R6C40kjN9nKSUhMfuqbzbycpaUmotUoSEu81+OjAOPUHG2k7Yf13XUgiFVP79mpK1y187Novd9eFg00iJseUReFaPUur8pElJaBQydm0u5LcIi11n50iGAhGj+U5fe0H0YLf/N4LFD1viGj9xOgkaVmp+G/5cXV66DjTzbmGdhIVMrRGDSIRaI0asnLVmE/ZCIVCs0vgpZ1rIgYPYFiew+LVC1j58hIKKwyIxCLs5l6uNHXhuuqhYOV8pAkSNPPSSU5LoqO5e/YIFFcaqdxaNm1/VSjlGMvmsWSNHseVXmxtPdguOFmy1oA0QYIuX4PHOYC7yxt7Akmpiby+d90Dgfg4+XpPA/Z2N8FAELVWiUgsQqGUs7QqH1enB1trD+4uL4VrDYhEkFuopaWhHf+tQGwJrN1SiqE0J2qtH/74OE6Lm4t/dNJ63IomOw21VoVYIsZUnkdniwNbaw/KjGS0Rg0yuZSAP4SttSd2BKQyCZt2V0atfYDlNSb0JdmEQiG6L92g7bgVhVJOdkEmEqmYvKKwxrvNvazYsBiJVEzm/HSafrpIKBiKDYGClbksqy6Ylt8nKmRk6FQsXrWA+UvmcKWpiyunu8hZmIlaq0KhlDPsG8PW2oMqMwVdvoYEuRSnpY+bzoHY1EKG0uxpB67PNShcL1iq49X3q4HQPXl/xYZFAFy864Wmj3DPiAhojZppE/h067d8sfMn+t1DYRIlOhav0eN1DXL1rB0Azbx01FoV9vZeIXh1+ZrYEVDPVc6oXnFY3Hy/7+g96ThcZjiEe3P1GQT8Qby3LRbpnhERkKfIZlw1OixufDfCVsjKU992ryHheapaAcDIwJiQtp+4fkAkimSoMwsNzdjQxIw3yjFlkZaVCkDvNe8DbjLkHQUgWZUU1Z4REZgy/UzAb363Svh94VhHONMsu5NpXFYPEqkYtTZMyntX9ppxOe3s6Is4K9wv73y1BVVmyp3+4LwD88lrZOhUQnru6/bhdQ2SV6RFmiAJ72npi50FrOfs09b+/eAP7fsdEFG7YzViSXj75iOXASisuFPlWlvssbOA9Zyd0YFxFCp51AT63UP0XvNy4VgH5pPXboNfhb5EB4DH3k9LQzsp6QohvY4MjNN53hE7Av7JAGfrzTz32rKoCXzyxjfCdYZORe2O1QL4yQk/P+w/RsAfpGpbmVBrnfnlMgF/MLYt5enDbZTVLIraCgXPzCd9biqG0hwMpdmC20xO+Plu72+4rB5M5XmUVIfb02HfGE0/tsW+Jx4bnqD+YCObdldGRWDLhy8+cM9j7+eH/cdwWT3kmLLYuKtCeEfUH2hkfOTW7DT1bSes5BZpWV5jmlZA93X7aD5ymZaGdgL+IKbyPDbuqkCWlBB2nTozl/7snN2pRN1np0hWyTGV50W0vv5gI0M3R3FZPUJuT0lXULWtjJLqhYLmzY026g80zv5YJRgIcuijo6x/q5yy9Yseu/6vny8J04y8Ii2FFQaKK433NEdn6szUH2ic1lhlRoOtwgoDNdvLSX5EYNtae0i+PdiaeklNybBvjPoDjVG7TUxHi/IUGc++UsyK2sgz1MjAOGd+uUzTj21RBeysjtclUjGG0hz0pVPDXSXJaWFCI/3j+G4M4rT0YW2x03neEXGe/9em0wF/EEvzdSzN1/n/fCAaAo86RCYOjlufjlPKeLTCFOanwwLxZoW7sT5dH3vE4+c2/wCxwD5ZxB463QAAAABJRU5ErkJggg=="
  },
  {
   "id": "eloston.ungoogled-chromium",
   "name": "Ungoogled Chromium",
   "cat": "Browsers",
   "desc": "Ungoogled Chromium is a version of Chromium without Google's integration for enhanced privacy and control.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABnElEQVR42mNkwANKJgX9ZxgEoCdvHSMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALJZpDnbMYzLScUcTmbGphuPnwPIZaMUFphtKYSShiNx9dYJizsXk0CY16YNQDox4Y9cCoB0Y9MDI98P//PxL6foyU6aeFB378/IYhxsbCjlUtNvHvWPTT1QMfvrzFEBMRkMSqFpv4xy9vBtYD955dwxDTVbbAqhab+L2n1wbWA89e32d4/PI2ipisuApDmHM2gzC/BAMTEzMDP48wg6dlNIOeiiWKuvefXjHcfHSBYcCHVWTElBmygpsZWHGkfWzg3/9/DPM2t2HtN9C9GH3y6i7D7I3NDB8+E5eev37/xLBoaxdVHE/VgS0WZlYGPRVLBi1FEwZpUSUGHi5+BjZWDobfv38yfPn+ieH5mwcMNx9dYDh/8xDDz98/GEZH5kZr4lEPjHpg1AOjHqCKB/BNIjMMgenW4ZGEhmIswNw8fDLxUIoFZLcOr8UeQ3G5DQAW9YzBUeuPIwAAAABJRU5ErkJggg=="
  },
  {
   "id": "Vivaldi.Vivaldi",
   "name": "Vivaldi",
   "cat": "Browsers",
   "desc": "Vivaldi is a highly customizable web browser with a focus on user personalization and productivity features.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAFNElEQVR42u1aS2gTaxT+ZjIzeTRNuW0tIhhSBSkI6QOtjxpsN3VRXwuL+CgoQt3URUHpQi0FN6Ub8VGKCIpJ62PposUGSqILxYV9qLgoKKmYgpr2Stq8ZjIzd5HbJJOZScd2cjHl/rth/jnnfOfxnTP/DIE86+99+0T8AeuvN28ItXvEn2y4FiBEMRieDwhZbMbn2kqiyBdZbN7PjULRR4AoRu/LUqiYF7WmsFmtoF0uULW1IO12kBUVIGw2gGFAmM15nxVjMYDjIP76BSEUAh8IgJ+ZAff6NcRIpMApZDDAdP48jKdOrWro7y4xGkXC40Hc4wEEoQAADAaU9PeDbmoqaEpwfj8i165pBqG5Bkznzmk3PpkEHwggOTmJ5NQUhG/fNBtENzfD1NGhbwQIqxW258/zpw3Pg/X5wI2NITk1BTGRkMooKQG1dy+MR46AamxcNZ3Cx45pqglNRUwfOJDX+OT0NGIDA+ADAXWjIhFwExPgJiZAOZ0w9/TAUF2t7DCLBXRTE1ivV58UomprVe8lnjzBcldXXuNlgN+/x/KFC+B8PvWSczr1qwHSblc2fmQEsTt3fos10hGJxxG5fh2c368MwOHQEcCmTXIvvnuH2NDQ+ihHEBC9cQPC169ynZWV+gEgSktzuI5DtL8/7XmmrQ3mK1dANTSszsY1NTB3d4NpbU03tujAwOo619WJjUbJJTs+DiEYTBW4ywXL1atpIEunT0OYn1d2RFkZrHfvgrBYgPZ2iCwLzu9P0e30NKi6uizeNukYAZqWAhgdzQjYujWzj2Fg7upSV1ZVlTJ+5XrLFkWZAEBQlI6NjCQldJj88CGTTV5var7JakRqqcR//gzh+/c013Pj45maevtW1vkLMo3ygYCEdYRQCImREckec3e3BHR20QpzcykGc7shLCxI5IjhcFYICB0BZAkTFxfldPr4MYQfPzLO274dxuPHFSNJOhwQ5ueRePpUji8LkL4AJAQuKnJ6PIdSTRcvwrBtm8QgU2cnyKoqxAYHIbJsXkcp6Vk7C4liWjhRUaG4hfV6wZw4AWrnzjQNWh88AOfzQVxcBFVfD0NNDZJTU6odmCwvLxCA7Nqqrk7ld273FUXEbt5E6f37GbAMA+bQIUkNxG7dUm2WhM322wBIrR0ze9CiVOYU/tMnsC9eqIphR0fBz84qe3LPHlWd6wYgcpzkmjl8WHVvfGhIQqvZ9Bu7d0/1OaatTbo/mdQxAvG4VFlrq6SBSRwXCiHhdstFPHqkyGAAQO3eLZt4xWhUxwgsL+dopGDp6VHm+n9H7OxxQggGkXj2TJmhzWZYLl+W61xa0g+A8POn3GsNDTBfuqQMmGUR7esD/+UL+NlZRHp7gZw0XOkLlr4+xWiKoZB+LCTMzQH19fIZ7+RJgCQRu30b4HnpuP3xI5bOnlXvjWYzLL29oF0uZUJQGLHXHIHkzIz6oNreDuvgoLRprea1ujqUPnwI+uBB9ZElj87CvNQLAriXL8GOjSE5OSljIsJmA93YCOboUVC7duWvuUgk9VKvoZAprUWc8Hhg6uzMO7HSLS2gW1oAnocQDEIIh0EQBIjycpCbN2uebxIej2YW0tyJ4243DDt2gG5u1nQIRtrtazp45V69Qnx4uEBHiyQJ05kzMHZ0gLBa9T9aHB5G3O0u0NFiDoNQ+/eDcjphcDhAVFaCLCsDaBpESYlqf0j3FI6DEA5DXFj4jw938f/3Af0B5PuIjCL43LoxvlIWYxRWbN4YESi2KGTburF+9ijG323+AdAHONdq4KclAAAAAElFTkSuQmCC"
  },
  {
   "id": "Waterfox.Waterfox",
   "name": "Waterfox",
   "cat": "Browsers",
   "desc": "Waterfox is a fast, privacy-focused web browser based on Firefox, designed to preserve user choice and privacy.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACt0lEQVR42u2ay27TQBSGfzt3OUnjxG1zoW0Ca/Y8AFK3PAGLPgA7hARPwBaWvAA7kHgBhNQNuwqxQYKaQJxQY6du6tzjsIAknvFFponTOvKs4snIPt/5/zPjsc3Apb148naKG9AePX/AOP3H3OTAvYAwQQjcDYQNWvB0rCwC3tigZZ9WIfAKMEHMvsVCIUAIEAKEANfWol4Hctkkjp4eEn0nx9/w4d0ny9itAoeHj+8TfXJDw+uX723PffTsEFwmOT/++fU33rw6Xq0C+kUfmqoTfeVawXZsuZq39AmlLOKJqC2sOXgAkETFHws1RdVTUKWqFYxhGRT38zaw1rG+AUin5IkZhkHpwFtQTsrQKk6NKVrf2z4B2GSGDiDFxcEL6fnxaDhxVYaGlZsaRsOxPwBt+RI9feAaQKlaILZJnz+K89/FfR5sZHHJVDqBnMC52nTl06hEXWB3j0ckytra5ELt4stJYzHlxSLYKW+tzP9XA6DqIBJlsVPJ2dpEEhXIjXNHG1Vq1wDQdKkDOsOSqMAwpmjVVVuFaAU0RUe3M/AXQJY0IqNmANrjMz+bszpTIJ6IQihll8r+lQDojAJA+SD/d0o1ZbTfHUKVOxbbpbg4+O00igd5MCzjWl++3QvRmYonYygUM4Q9JFEF/u31WvU2jIlBWMeugJvrUMCukAGgclsgVlpzMOPRBGeSRtiIXtR6+gBt+XI9AK16G4ZBbqXv3qsRtxU0pPn41h0Bu3v8UvP/UgDj0QRy45zo47fTjhmnbZfJpRCNRZYu4KX2A24X/PWD9Pw8w1PvC+QaANT/qpF+dwj1rONZUd8BmqLimFEnOCfV7GrKd4CevpjnLbfDdXuAxqnieXVH+GQuBAgBQoAQIATwAuD2EhkBeN26GRYKogqzmDeniIOkgjnWzfrYI4if2/wB+bpAOkwuW28AAAAASUVORK5CYII="
  },
  {
   "id": "Zen-Team.Zen-Browser",
   "name": "Zen Browser",
   "cat": "Browsers",
   "desc": "The modern, privacy-focused, performance-driven browser built on Firefox.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAB7UlEQVR42mNkwAOSZif8ZxgEYF7qAkZccoyD2eHEeIRxKDgcn0eYhprj0d3KxDDEAdNQC330WBjyMcA4FEMfIwmNemDUA6MeGPXAgAEWSg0IMw9ncNf1IFv/wsPzGQ7dPDSahEZuElp1ciXDqpMr8aoR4RVhqA2oZ+Bh50ER//bzK8P1Z9cHdwywMrMyZDnnYDj+////DLMPzGJ4/fn14PZAnE08g7yIPIb4pnMbGS49vjS484CTljODlao1hvjFRxcYNp/fNLgzsbKYCkOERSSG+KtPrxhmH5jF8J/h/+D1AD8nP0OWSzYDMxMzivjPPz8ZpuyexPD91/fBW4wyMTExZDhnMQhwCWDILTg0j+Hp+6eDux6IMI9kUJNQwxDfdXknw6l7pwZ3RWahYsngrO2CIX7z+Q2G1adXDe6aWEZIliHeJgFD/P3X9wwz9k1n+Pfv3+D1ABc7N0OOay4DGwsbiviff38Ypu2dwvDp+6fB2xZiZGRkSHNIYxDlFcWQW3ZsKcO9V/cGd2POz8ifQVdWD0P8yK3DDAdvHBj8jTkTBROs4jZqtgw2arYE9Z9/eJ5hyu5Jo/0BhtGRudEYGPXAqAdGPTDqgSHpAXyTyAxDYLp1eCShoRgLMDcPn0w8lGIB2a3Da7HHUFxuAwCO9JnYP+lBgAAAAABJRU5ErkJggg=="
  },
  {
   "id": "Betterbird.Betterbird",
   "name": "Betterbird",
   "cat": "Communications",
   "desc": "Betterbird is a fork of Mozilla Thunderbird with additional features and bugfixes.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACE0lEQVR42u2az2sTQRTHPxvrdpO0QhGlRouxthdFBX8g7cEiVKrePNTiLyzixfYoHvwLPAjerD2JiqfiqXiyJy8iiL9qW5WYmEposW1Ik7jpZhNZT0qT2CgEdF6Yd5w37LzPfN/MLG/GoIqdH7rhoYA9HLlurOUzVA78b0AMCYFXA/FJC748Vh/CzSdt9stVEK+AIXH2K1JIA2gADaAB/ps11PqBy+dO0NO9b01/sfidFcclmUozm1jg1WSE1+8ieJ4iAH8coGEdzU1+mpv8hNta6enay6fPc9wafUT2W05mCnXsCHHp7HF1Fbh5e4zJmRgAwYBF96HdXOg/hrHq533/nk6CAQs756itgJ1zmHj6kkgsUTqwz2BjywbZu1Cts/9PFnHA30jXwV10tm8raY/G50mmMmoCXBs+XdW/mFzmzr1xmQeZk3d5MDbB18WUTACr0eTqlX7OnDoqYxu1LJOOcIiLA320bm751edk72HeR77wZiqqtgKO4zL1Ic7o/cqc7z1yQE4KxWbnybuFkra2rZtkrYHyslowYMkBaN++BdNcX9KWztjqH2SWZbIzHGJwoK/CN/0xLvMgA3ALRR4/ea6+Ar+zdNZm5O44C0vL6gN4HriFApmsTWJuibfTUZ69mGHFyevKnK5KaAANoAE0QO0A1S6REXDdWh8pJFGFnzHXzyKWpMLqWOvrsYfE5zY/AGYXtogIr1uTAAAAAElFTkSuQmCC"
  },
  {
   "id": "ChatterinoTeam.Chatterino",
   "name": "Chatterino",
   "cat": "Communications",
   "desc": "Chatterino is a chat client for Twitch chat that offers a clean and customizable interface for a better streaming experience.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACiUlEQVR42u2aTWgTQRTH/7v53qQfmGCMWNNIa22MrW0xYHWDpRDURjwoLb0IehQ/rtKD5uJFPHjQa1HBg96C9iCKSLFYCq2ixmhbaJvURE0sNcmmSTY1HkRpum2INLo7Yd/xv8zwfvNm5s3bGQpFrOeMNw8J2NCgl1rvGyVlx0sBoUhwvBgITZrzq32lQbjRpI3+6igQHwGKxNEXTCEZQAaQAWQA0UxZ7g61GjVczt1o2WVDg9WCmio9GEYDnl/G9wSHUDgK/1QQo68+IBSJSScP0DSFk0cO4sThTugZbUltbgz68HTktfgRYHQaXD7fD0eT9a+jJfoUUipoDJztFTifyfLwPRnF8Jgfka8LoCgKm401aG224WjXPtRZTNJYA55uJ/badxRoieQSBq7fwUzoS4EeDEcRDEfx6NkY3Gw7eD4nLoBKqUBvDyvQb959KHB+peXzwOPhCfG3UUdTPaoNTIE2H4lhZDxARh7Ys8aiHX83TU4i21RbJdDmP38jB8Cwxn6fzmTJAUim0v9kb/9vAAuLCYG2bYuRHIC3H+cEWoejgRwA/+Qc4slUYQQsJhzoaCYDIMvn8GDohUA/d+oYbHXm9U+QFOBm29C1v2XDAIqdbYe8G+lgejYMe6MVZlPtH02jVqG7sxUatQrxJIdUOgOVUoGtZiNcTgcunj4ON9uON4FZTM58EvcslFv+gau37uPKhX7YG7cXQPR5WPR5WOlXZFwqjUvXbuOe7zm4pUzJ7cqRM8r+Y0unVcPldPyqyOotqDYw0Ou04HM5LMY5hCIxvJ8K4uVEQFoVmVzUywAygAwgA5AJUOwSGQRct1bGFCIxCr99rpxFTFIUVvpaWY89SHxu8xNNGdVAk+JR4gAAAABJRU5ErkJggg=="
  },
  {
   "id": "Discord.Discord",
   "name": "Discord",
   "cat": "Communications",
   "desc": "Discord is a popular communication platform with voice, video, and text chat, designed for gamers but used by a wide range of communities.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADpElEQVR42u2aS2wVVRjHf+fMnLnltr2WPqClAhUoaVNoqRbsi1JEgwY1BlNj1MaNqBsX7l26NbpAxfhMTIghMTEqEREXpAaqJChBAj5iYhDiRlta2nvvzJ05Lq6g7cy0lzq3Yer9lud8c+b//873OmdGMIc8um9CcxPIB2+mRNicuJmBF0JExAH4XERk3MDPxiqJuci4WX/2LsR+B0Qcre9zoRKBEoESgf+4iISmNZLuLnNe3d6tJmtXS2REpjMX/KAJnZtNeroUHW0GyWS+uk9OTnPuBxdLgVL5McfR2A5sbjV4bt8yAKamNWfOuZw85fDt2Ryuu4hpdHu34omhBKlKfy84Na2REpaVzZxLZzSeB+VJ/zPjE5r3D2U58Y1TfBdaUSd5argsEDzkAc4GD3lCQeABqlKCp4cT1NbI4hMYHkpgqeiDMZEQDA8likugeZ1B1xazaBlla6fJhtuM4hHYu8cqbl8jYO/9VnEIrKqXdGwyKbZs2WTSsFJGT2BHr0KIReguBezoU9ETKKRIRSXdd5jRFrLGBsmK2nCuJ07l+PhIFq1hzz0WAz3BFhwZdTh81AYBD+626N0WrLeyTrKqXnL5dy8aAi3N4Znhwk8u+99Ko/8uhwfey1CVErS3zVz67HmX19/NXNfb/3aG5VWS1o3Ba7duNAoiUJALrW8KJzAy6lwHBaA1jIzm/Hong/TCK++6tUZ0MdDYEK5m2/6xrK0LHAt/Z0O9jI5AbXW4Wnub31IdbWaBY+FWrqsW0REoLw+f679TsWsgn2KFgIEexc5+f3AO9ikG+/7R29mv2N6t5niniK4bPfhG5bw1YGJSozXckhLz6gGhzeA18Tx4/NnJ4p0HZst8gG5UL9JCZjuLf/MSFPQLJnDxUnA+dnLw0mtpDn9hM36lcJJj45pPPrd5+UCaXC5Y57fLXnQxkLAEjzxkce9dlu8sm85ojh13+PSoTU21pGWDwepGSc1yQUVF3l2uXtX8Maa5eMnjws8uf455PLDbYteAoiwx06VcD458aXPooyy2E/GRcs2tksceTvhS4pUJzfMvTJHOFLZUMil45cVyKitmgv/u+xwHP8yG7nhkZ+L1TQb33a3Y1qlQCl59J8NXozd2nh3sUzzzZBmOA1+fdvjsmMMvv7qLezeaTApamg1On8ktqG2+vd3k/I8u02ldutwtESgR+N8SmOsjMjH43Lo0XCiOu3AN89IJ4jjtwr+xLq2fPeL4u81fsJw2ZhQDJwIAAAAASUVORK5CYII="
  },
  {
   "id": "SpikeHD.Dorion",
   "name": "Dorion",
   "cat": "Communications",
   "desc": "Tiny alternative Discord client with a smaller footprint, snappier startup, themes, plugins and more!",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACTElEQVR42mNkwAMqPZL/MwwC0L5jLiMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALJZqDCuIZTNxtMcT//vnL8PfPH4YfX78zfP34meHdi9cMz24/ZLh85CzDmycvBo8HcAFmFmYGZhZmBjYOdgY+YQEGSSVZBm0rIwaXuACGu+evM2yZsZzh1ePnQy8JMTIyMqgYaTFkTaph0LM3G5wxsKB2AsOtM1cYWNnYGHiF+RkUddUYrANcGSQUZeBq2DjYGcJKUxi+ffrCcOf8tcEZA79//WJ49/w1w9ldRxmm5DQxnNp2ENViZiaGsNIUBjYO9sGfhP79+8ewaepShsc37qGI8wjyMZh7OwyNPPDv3z+GAyu3YYjr2poMnUx898J1hn9//6GISaspUJSM6OqBXz9+Mnx6+wGjZOIR5Bs6NfHP7z8wxDi4uYaOB9g5OTDEfnz5NjQ8wMbBzsAnIoAi9v//f4YvHz4NDQ+oGGoxMDGhWvnk1n2GXz9+Dn4PMDExMTiEe2GIXzl8dvA15jAcz8zE4J8TwyCjrogi/uXDZ4aTWw8MTg+wsLEy8AkJMCjqqTNYB7igtIVgFduq7tkUJR+aeCChuYCo+mDdhIUMd85dG5z9AXzgzvlrDFumU68/wEKrdg+8R/bhM8O7F28Ynt15wHD58BmG149fjI7MjY5KjHpg1AOjHhj1APU8gG8SmWEITLcOjyQ0FGMB5ubhk4mHUiwgu3V4LfYYisttABxsz5YY4+vHAAAAAElFTkSuQmCC"
  },
  {
   "id": "Element.Element",
   "name": "Element",
   "cat": "Communications",
   "desc": "Element is a client for Matrix; an open network for secure, decentralized communication.",
   "icon": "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"
  },
  {
   "id": "Proton.ProtonMail",
   "name": "Proton Mail",
   "cat": "Communications",
   "desc": "Proton Mail is an end-to-end encrypted email service by Proton, protecting your privacy with zero-access encryption.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACuklEQVR42u2ay2sTURTGf1MzCX0kTVKrWGyjVCvFx6JFVBALBdEGK+JCrJU24GMhGElstQu1GwWjaam6UEGruOhGRXBh/wCt4MqKrqRurJRirY3GR33GxW0x05gwSWdiJ8zZXu6933fP+c53kzsSKeKwNxZjDsSlB5KUbEyay8DVEJGMADwVkTyjgZ+JNQ+DR57RTn9mFgyfAcmIp59QQiYBk4DOBBwuSG7mOghTArtTQwKdvbD/BNjy9Qdvyxd7dfZqSEC2wur1EDgP7gX6gS8uAf9ZsZds1UEDZUsh2AWeKu3BL66Eo91QvkxnETvc4A9BzSbtwDtcEAiDc75SB5oRuH8D4u1OtkLrMdjaNDtxSxJUVIFsU18yGREY6IfrZ+D7pHJz715oac9sc9kq5m70ZqGNtvXA6DB0t8HEmHKstk4Iz+FSv2mhAw6dFnOThdoLjioCpWUQDENhEXQF4fVL5bhnBbRfgPJKFY1gCbT3QOXKLDtxgV2cWnUNXOyAwUf/aIEhWLUu+RrVtUKs7oXq9KF5F5pngeYANPrgZgj6+5SptuXDgZPQ0Jw4d209HDyl3gzVlpAlk7TVbQdXKdwKw7sRaDoCFvnvyTXsEV5x+zKMj8LmXbCtJb2OpUsG4mPNBqGLoReipKIR5fjYCEy8hR37oLE1/XarqYhTOnM3/P4lxP3mFfz8AXeuCO/wdUD9Tn3vTpbZLlA85cx9PXDOL3RSUCQEr1Wn0ZUAgNUGvuOwZTd8+gAVy7Nzc9WMwHQs8pi/yEwCJgGTgB4Evn3NPrDJLxoSGBzIPoGnDzUkcPcqPH+SHeCxGDx7DPeu6fDnrt0JzpJkD1OZxecofHw/ZYIxiIwnXgw1c+JoJL3F04nhIbMLmQT+D4FUj8gY4Lk1N0rIiFmYxpw7IjZSFuKx5tbHHkb83OYPzg6ys8RsYoIAAAAASUVORK5CYII="
  },
  {
   "id": "Tox.qTox",
   "name": "QTox",
   "cat": "Communications",
   "desc": "QTox is a free and open-source messaging app that prioritizes user privacy and security in its design.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADT0lEQVR42u1aS0wTURQ9My20tFBb0PIpEEB+EmuUtCZqQoMbA5qoKwhxoXEDUcGFmmAwulBZqAtKTHTFgiiYYAwxsiBRCVE0IBDlY6BAAQX6sfxKGVqQcWVk+qRtgLQM6VueuXdyz7v3vnvfh4KHkV+sZ7ENRtOTUmq9b9R2NtwXIhQfDPdEhOab8e620uD5oPk2++5e4L0HKD7OPhFCQQJBAkECQQIBG8Kt/JkqWo4cTTrUaSrEKeWQScWgKAp2BwOzzY6+oUl86BrC0Lhle9WBCKkYJQU65GjSQFGUV/mu/nHon72Dddoe+BCKU8pRVV4AnTbdJ+MBIDsrEdU3C5GZHBPYEJKIQ3G75BSio2QcfHDUjNrXnzFgNGF1lUVqohKF+VoczEzgeK2i+CTKKl/ANrsQGA8U5GkRH6PgYD2GCVx/9BJd/eNwMC4wzmX0GCZQoW9EW/cwR1Yhk+DC2aOBCSGJOBSndGoOxrIs9LVvsbLym5BnWRaP695jybnMwXWadCgjI/xPQJ2uglgUQsz+pHVuXZ1ZO4P2HiPXAJpCdlai/wlk7Y0jsP7hKa96/SMmAtuXEut/AgpZGIFZbN6XRYttnsDkMkkAciBMRGCu5RWvek4XKRMuEfmfwCLjIrDQEO+rsihUuCHiW05g1r5IYHsU4V71lG41AwCs0wGoA9//k4wZPlTWrBRSxjBm9j+BbwM/CdcfyIj36IVd4WE4rE4m6sOnryP+J+BgnGhq7eX2JQIal4pyQdNkT0RRFC4X5RK1o6VjEL9mNh5CgjRN3p2NKhvGLDh2KBURUvG/llophzpNBeuMHfOOJQgFNDJTYlF27ji06iSO/twCg3tPm8C4VWe/ttMJMZG4W3oau31IYK4HXbhV3YgBoymw7fQP0zSu3K9H6xcDWJb1cQGYwtXK+k0bv+kQWlucPnYPoaVjEPMLDFZZFgKBAAKaglAo4MgOGE249rABdoeTHydz0VEyVJUXcPKk5lUbGpo7+bGpN9vm8aCmmRNe588cgXZ/En9OJTr7xvD8TTtnSb1x8QSxGdrWxyp1Te3o6B0ltqPSMFHwdBpBAkECmyDg6RIZPLhu3RkhxEcv/LV55yQxn7yw1tad9diDj89t/gBx6TGknglZTwAAAABJRU5ErkJggg=="
  },
  {
   "id": "OpenWhisperSystems.Signal",
   "name": "Signal",
   "cat": "Communications",
   "desc": "Signal is a privacy-focused messaging app that offers end-to-end encryption for secure and private communication.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAE90lEQVR42u2aa2xUVRDHf7Ntt0W7u32QqEDAUkMUELUWC7RAjSVACy0+MKJGNJoSQgkCMQSUKBEVo4C1LdD6ATUkaCAVWkolYFCw5VFLVNCAiIIiECN073aBZQs7fjggr0C25m7tEufT3Zy95/znzJz5z8y5wnUke8Q5pRNIw8YYudaYdGbg4Sgi0QD8eoo4og38lVgdRLk4om33r7RC1FtAonH3r3KhaJZYuyZyOmHQQOHUafD5lMULHHjcZsyyYPrsEG630CUBdnyjBIOdRAG3CyaMF4oKBLcL1n2uVFTBqs+UFq/5T3ISHDkGjxTCmFGC5RPW1imfrFZ8rf/hGXA4YEqxUJQv1KxXauqVg4fMWGqKAQ7gteCv4+Y5rRcU5gtj840SFZVKSDtYgdhYmDlVCAbhg4+UeCdYPhiWLTw0HO67x1jjUmn1w65vlU2bYUujkpwEgTPwwjOC0wkLy5Rz5zrAhWJjYf5cIWugsKhM8fshI1soKRa63Xbt91yJMDxHGJ4Dh48IFVXK1kbll4Mwo0RIToK585WzZ9uHJ6Zn+quvteeFl6YJuUOFl+cpWxqUWdOFyc8LLlf7zk1ertA1FT5eqezbDxOfNL8btkfQAg4HBIOw8H2lqVlZMM9Y4t9KYb4BPWeesqgc0tPMGqFQBM6A2wUTnxKWrzBuM3umUDBSbAmFa+uUd0oVVyI8+7Tw4Qql1W8zkU0Yb6JNvBOGDrEPPEBRgZA9SIiPN89PPCb2MrHTaSauWa9YPigptg/8BZk6SWjxwrp6ZdwYIS7ORgWyMk1YrKlXhg4RunezPyXo0R1yBgu19YrHDQ/cL/YpEAgYhj14CPJyI5fX5OXCgV+hboNyJmijBSyfUl6liBiSipRknJ+7rFLx+dQ+Bd5728GjhUJqClcxrJ3i8Zj04/GHhUVvOexTIDERfK1mgUhLkses5UqM4npA1eaCxu8Hjxu83siD91pm98MlsrBSiRdnhTh6DPwnjXkjdQ68FrR4YfVapXGHjYfY7RamFAuqJiWOlDSfn3vqJMHttpEHuiSYSiqtF3zxZeTcZ9NmSO8NBSNNymKbAtubTApRmC9saVQOH7Ef/G+HoWG7UjhasCzY2WyjC7W1mRxlbL4QFwu7f7DfjcqWKakpxtLVtUpbm91hVODUSVMG9r3TXjaurlG27VROB2BNnfJptdpf0Hy1Vdn/syGznj3sA7+1USldqhQVCL1vh9Kl2q6CJux0OjND+H6PMqCfIGLfzr/yujIkS5hRIsTEtK8aC9sCd/WB4ueEnc3K3f0uZ8xDv8PefUr/vkKP7uEf2LJlxm3GjRGmTxG+3qYsrtDIdCUG9BcCAdh/AEbmwcpVynd7YPePimVBQjwE25ScwcKIB01WeWXe5LUMh2zcbKJNaorJsdJ6QW29AR+xtsqtt5jGVCgE5ZVKnzvg+AnIvFeYNlm46WYTpWrrlbnzAUzfJzkJROBEC/906dJ7w7TJQsEo09gqXdIBja2sTOHdN4Q/jkLXFEhIgKrlStMuJTfHMPTY0WbX6zYoZZXK+HGC17qYYa5eo5RMMrW0ZUF1rYk2fj8d01ocmCEMy4Zjfxoe2PsTlzVo4+KMooEzprm78E0HSZ6L7jNzTgiXyzBs067w4/z/9wOdXoHrXSITBdetN8YtZTRa4QLmG8MC0WaFS7HeWB97ROPnNn8DFFQDlHSk0DEAAAAASUVORK5CYII="
  },
  {
   "id": "SlackTechnologies.Slack",
   "name": "Slack",
   "cat": "Communications",
   "desc": "Slack is a collaboration hub that connects teams and facilitates communication through channels, messaging, and file sharing.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEqUlEQVR42u1abUxbVRh+bj9uv+golFrayvhoip3TrDrCEsFlDB2Jul8umkxNnLgMxDDHMoXNbDAdaOY2Y1jmFAlbsmSDTaOJrmODObe4UQKic1tIKEWFdoysjUBLKberPwjV0t5yC3fCRd+f573nnud5P8773nMugSjyjOrZABaAfDf0LUGnIxYycCZECC4Aj0aExzXw07HywHHhcc36073AeQ8QXLR+WAj95wmQYhJvfFiM071NONN3Gts+eQtSuTSol8XLUFZbhi9/O4MmayOKaopAikhWCPANsszKub5k66FSFLxcACEphEAoQMYjGUg1puLSV5cAAO827ELu+hwIhAIIRUI89HgmEtUJaDvXNv8ekMjEWPP8mrDxVQXZUGqUUD2oQlZ+Vph+7QtrIZKI5kxAMNcXCEUk+AJ+RJ1CpaBfWCiAPEGO8bHx+fXAsHMY3Z3d3E7iAyUHYe+1zwsBARsvGbAOoCi3GJmPZUKZnAgQk73W4O+DUC9VLxwCEpkY8Un0ce2640J/Tz9GXCPBsVgIKJIU8Hq88Hq87BIgxSTe3F+CvA154PFnjrquH7pwoOQgnINORiBSMlOwvbYMBpMBfsqPlsZWHHnnCHzjPnZy4PWqQuS/mM8IPACYVptQXlfOzIKkAJUn9sBgMkwWJgEf6zY+jU27X2UvifM25MUcm8tXPQx1yszhsyzLiOTU5FmvyYgAU8tHmud1R47nQCCAsdExSJfIIrcINLVlVgSufHMlZvA9P/fA0eeAvdcO2w1bmL6jtQPuYTft/MtfX2aPwNFdn6HN3BYT+OrCmqCl922qhvW6Nai//uOvOFT6Me38q2ev4fPddex/Dyg1SiQ8kBD1Gc+Ih7aoaTO08E/4MfjHYEinqknThGzFdx13708d4PND49Jhc4SEgTZDCx6fB4IgEAiE2oUgCPD4PEjlUsgT5azlGyMCsngZ3v50R1hXufeVvWg7Z4FSo8TO+goYVxoBALYbNlS/Vg27zQEA0Ol12FlfgbRlaYxAWZot2F/8ETwjHnZyYMu+LRFb4inZXlsWBA8A6cvTUV5XDoIgQBBETOABIHtdNja/t5m9JM557glaXZwiDiueXBE2rn9UD01aMnR6XUzgpyR3fQ57BPyUP+L4iGsUYqmYvneSS2nnznbNWRFobboYNtbf08/oO8DR58BNy82YCbScamGPQH1lPZpPNIOaoAAAt9pvoeqlKsZWqin8AJ3f/xS2M0USykfBfNyMhvePsV8HSDEJkUQU0i4naZNwrKsh4vOlT22F9Ze/C5hsiQzyBHnUNZy3nYy60FnVAZ/XB5/XF1MoxCniYFptCilU3R3dQW8uiC+yaKJeqkbFtNbabnOgcmMlBqwD3DyZ06ZrUFa7jdtHi8aVxhnz4V8JIfefo/BT/oj9u+uOi7avp3zUnM+EWPHAmNsbsU5cPXsNzttODPUPof18e5j+wskLMW8I9+1stPNiJ6RyCXR6HagJCi2NrTi84zAo3+ROYznfDoVKAW26Fl63F+bjZtTt+QL3/Pfw//0AOC68aJfI4MB16+K4oeGiF6YwL547Mi554Z9YF9fPHlz83eYviQ+imztyJNUAAAAASUVORK5CYII="
  },
  {
   "id": "Microsoft.Teams",
   "name": "Teams",
   "cat": "Communications",
   "desc": "Microsoft Teams is a collaboration platform that integrates with Office 365 and offers chat, video conferencing, file sharing, and more.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAxklEQVR42mNkwAOil1b9ZxgEYGl0GyMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALJZon+JcyiHALUOSAfXdOMcw7tXE0CY3WxMgg3sSXwVXNAkWs/9BShrNPro3GwKgHRj0w6oFRD4x6YNQDox4Y9cCoB0Y9MDoyNxoDox4Y9cCoB0Y9MEg8gG8SmWEITLcOjyQ0FGMB5ubhk4mHUiwgu3V4LfYYisttAEjKOtSPmrxjAAAAAElFTkSuQmCC"
  },
  {
   "id": "TeamSpeakSystems.TeamSpeakClient",
   "name": "TeamSpeak 3",
   "cat": "Communications",
   "desc": "TEAMSPEAK. YOUR TEAM. YOUR RULES. Use crystal clear sound to communicate with your teammates cross-platform with military-grade security, lag-free performance &",
   "icon": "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"
  },
  {
   "id": "TeamSpeakSystems.TeamSpeakClient.Beta.6",
   "name": "TeamSpeak 6",
   "cat": "Communications",
   "desc": "TEAMSPEAK. YOUR TEAM. YOUR RULES. Use crystal clear sound to communicate with your teammates cross-platform with military-grade security, lag-free performance &",
   "icon": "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"
  },
  {
   "id": "Telegram.TelegramDesktop",
   "name": "Telegram",
   "cat": "Communications",
   "desc": "Telegram is a cloud-based instant messaging app known for its security features, speed, and simplicity.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAENklEQVR42u1az2/TVhz/PMeOEztN3NCOBbWjpU0HEkVCbbdJDbugMQ4gkMb4IbRJU2/bgV12yoTEL22HXbY/YBpIFDpt2qEHNgZCGhHSRIc2YBq0YasaoC1t0rSNm9hx7B1aIpI0jp06XV3te/R7eu/z+f563+97JtCRjouPNawBGT7eRMqNkbUM3AgRYgfgekQou4EvxkrB5kLZTfvFVrC9BYgdtV/iQnYW2qqFWAfBrgCLUMCFzg0MmngaAruonxlJxRNRwd14FpHxDG4+lSCr2tpwIZ+TQt82D44GeficxgyalFRcior4+q8U5mT1vyNwoJVDuMtnGHixzEgqzv02i8HRhdUlQFMEp3sEvNPGWeIGA1ERp24nkdNWIYhpiuCrkN8y8ABwpJ3HlyE/HGQVCJzuEbC7yWV5Nnmr2Y2TPUJtCRxo5SzVfLEcbeexb7O7NgR8TgrhLl/N83q4W4DXRFIwPLNvm6fqbGNG/CyFD7Z6rCXAOgiOtPMrBvfPnIIvfp/DnsFJHLzyrOy8Y0EeDEWsO4nf3OTKn6pmJacB12Jp9I+I+HVSwvNM2eAqv149SyEUYHHjScYaAr0vs6aBT2dyuDyygIGoiGfpXMn4Jl5/614rCWz3M4aB343LuPBQxI9jaWSX6h03TfBuG48LD1P5ea94HLrrdPqd1rlQs0d/mqJq+CmWwfkHKfwRlwvGXt/I4mS3gM/vzBZ8b/HSK9rTFIFyaS0pqfj2kYiLwyImFgrdhKMJPtnpw8FWDh/9EsetCamQQJ3+1kZjrupy+s9EFsevTSGtlBYwr73E4rM36uF1EvTdmMadKblkzhYvA6xWQ7Ncydsh0Pi0S8CugAvsUhHjYQjCXT6c390AN03w3vXlwVME2FLBhZKSap0FYikFAlsYVAxFcKiNw6E2DlJOw+i8gmYPDY4mmM+qeP/6FKKzSln/dtP6eX4spVhngfuJbMWD7lWBAbcEKp5R8TiVKzs/6Kust3tx2ToCN8czpvyypY7Gd3sb0blh+VTYIVT2/8i4ZCGBpxJmJHOtX9DHYGBPI07s8IIuKgsqEUhIaknWWhEBWdVwOSqazhAOAny4vQ7fv92IrfVMPoB3NugfUv3DYv4QtKyl9DopXN2/EfVV1kRZVcMPfy/ATRPsb+F0ShAVewcnMZ9VrS2n5+TFBrxaYSiCw+28LngAODuUNAzedEc2OLpYnNVKLo2IuDKWrm1PfOp2Ej/H0paDvxpL48xQsvZNfU4DTkQSVQW1nuY/jiSqulZZ0cXWvs1uhLsF+KsM7OmMirNDSdNuY+nVote52MMeC/KGM1RCUtE/LOKbBylTAVvT63WGIggFWPQGWHT6nWjy0HnLJCQVsZSCe3EZkXEJtyYkw3n+//eBNU9A7xEZNnhuXR+vlHa0wnPM68MCdrPCi1jX188edvzd5l9DrozuP5Sf+wAAAABJRU5ErkJggg=="
  },
  {
   "id": "Mozilla.Thunderbird",
   "name": "Thunderbird",
   "cat": "Communications",
   "desc": "Mozilla Thunderbird is a free and open-source email client, news client, and chat client with advanced features.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEcklEQVR42u2afUyVZRTAfy+XC+NDTCBEkFISFBUDLAIqkoKgbGIY1tjQpvOfymrqVm22arVpq9ZW6z8LC1ZIZTWdheGi1rDa2mgCJVcHBhlIfHi7gHzd2x9Hd/F+vL0X30v3ZZ1/nnfveZ7nnPOcj+ec874KKhD+isNBAMDIXkXxhlMCmXEtgihGYFxNkCCjMe/KaxAGhyCjnb6rFgyvAcWIp+9mQkaG4NkkFhkCK2IhYR4EXz66Xhu09sHQpQAVIDIEtmZA+UrISgCTh6vTATT/CbUtcLAZbOMB4gNlafBmCcSGa1/TNwy76+HTX/2sgZvj4fzfQtAT7FgrzCsa97M74K0fRQtnB2bBiZ/OgZ92QGqMOy4lGl67F/pH4L4a2HNcAyMKPJ4Nj2bIs98FuCUB4iLgwIarT3leKLxYAOYgiAiBB1Jhe6a2Pc1B4is1ZbK330woOxGSF8jz2gRYtxS+6YCkKPiqEpZcJ7iwYDlVX+B0PzxYK47tFw2YFNhXePW70uUy7i9yMj9TyEuCjWl+DKO78iBnsbs5ARTdJGPrBWjqgi4rOByQGCVrMuK10didC5/pGYVCTTDlELt85g53/A3zZaw/A280QXOP531WXg8v3w0ly9TpZS6C9IVwqlcnAZ7KgW6rMBrmYUWYWcbKw+r7tPXBpkOwJw9eKlCfuz5FRwHuvBEuTUKE2TP+o1O+meHrTXIY27O8z3E102ty4tQYKF4manWF0Ul4oRE2pUna8G+QGAUFS2XN6KT3ectjdRQgLkKiT3SYO67pdxgchfqz8Pb9sDrO+z6FyXIBNnbImpNd6jR1EyDE5B3XY5PRNg7PNUB1GWzLdA+9z98Fu3Jh7wlnjL+y1leaPvvA8IR3+59uNj02eOQTOLEF8pfAzmMQboaqUogJh6IPYGzKOX9xlErnYUJHAc5bISXGM87VL07/BQ/VwZEKKN4peX+PTZi3jjnnxUeqO2q3VUcT+kUlnCUvgDUuQvzQDRs+BEs/NHZCcbW7uewrVDeTlgs6CvBtpzr+WQ+X28luyK+C8jpJu11Tkc2r1Pf87pyOAhxphwm7d3zpCqhI13affL0VnrxNfd6kHY626+gDfcNwuA0eXu19zjvrJa5Pz2HK0iBrkcT+3CTJVrXA0XaplXXNRvd/LyejFvaqy+DVImdkOndRQurmVdqZn3IILd0LmvZ+KflUC2zgiWxoeUz8on8Ebn8XPv9NGNMCB37WlgPNqKgPMcHxSrg1UTuBMwOSXo/bYU2ceorQ1gfrquTe8VtXYmEkNGxxVmR6QY8N7nkfOof83JnrtUFJjZyWXtAxBCXVvjM/46L+DysUHIRDLdfO/DEL5L8HlgFmtzdqG4dtX8DGWu235nSwDEgBVF4HA6P8t91pBcnxK9KlLvbWiRschYYO+LgVvrRIM4tAa68rSGciORrmh8q7i2PQOSi2bncEeHfacdkpO4bg/+8DWgRQ+4iMAT63zo2vlEbUwhWe54YGjKaF6bzOrZ89jPi7zT+iyGUXmEy/OAAAAABJRU5ErkJggg=="
  },
  {
   "id": "Vencord.Vesktop",
   "name": "Vesktop",
   "cat": "Communications",
   "desc": "A cross-platform electron-based desktop app aiming to give you a snappier Discord experience with Vencord pre-installed.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADw0lEQVR42uVaTW/TWBQ9dmInsZ3EmbRNmgaSQrEQtCkgIRBCM4tZDQvYs2PBr2DNr+BvsGHBpkNHmhkxhdBKKJRCqrYhKY2TJk79kdgs2rpN07huWnfscqVIkf0U3/POee+em2cCFvHh+QsDLoipZ0+JfvcINyduBwjhhcStgJBeS/5griQ8HqTXZv8gC55ngPDi7PdIyMvhtzPIF6ARTMYBAB1ZhVzeONZ45bsIJp0AAGi1JtR642wBxO9Mwejo25ojAF8oAOnrmu3xLSYIGAYoPgK1unn2EuKyKazPzmF9dg7NYgnsheSxxjPpBAifD6pYh9ZsgebDGLqbM1lxnIETzxLlh58LmZLSFRUkTUFXNW8A0LU2xPeFLkCVmbcgCAIRIQOtIWGr9N29ALrYoClw42MIJYdgGAY2/pnH8L1p9wPwsyFwl9JgUsNYe/UX2tIW/GwIHVmB1mghImSwWSi6EwBBEuCyKdQ+fDKvtVbK5ndlo4bYtDAQAPKsZr/dkvfAjI+Bn7qyT05xtJtb8HOMuwAER35BKBGHn2PgZ7d3ofrCEsgADW2ziVhOABXhQNIUtIaE4HDMPRJisymw6QQMA2itrsPHBMFPXUFgiEdb2kIoEQcV5aBrbRAEQFIUSJpC88uqwwCMI7wfQcDQdbAXkmitlI+VUPbxA+cl1FopQ6s3EZsWeu7R0TAuP3mEyp//gebDgzGXGQWbGYUvGDg9BppLK2CzKdP/iPkC+MkJxG5chfjuIwCAinAYe/gb5EoVTDoJpbrZ5XtiOQF0LNLz22K+AFXcHlfLF8CkkztAUqjMvD0dABv/LiB++zp0RTULTm1+cRtETkBtfhEjv96CVmugvvD5UNlEJyewPjvXdS2WE0Dz4T0A84vHlpMtCXUUFZU3c4heu4xgIm5e331g9vEfWH05A7VmbZOlYqnrc9T4U1/E317/jZH7N7vstJgvQMwXBnq4VFwDmx0De3G0d60tl5zZhQ6T06AhLX9DR1bhC/UuWLlcdQbArpySv9+BoRtmd+YL0KD5cJdFsBNypfr/2OldOUWvju+UBwNUhHNnT2wlp/2975FFzm0AOooKqbi32CJCZiC/1G8NdGTFfQ1NP7/UW5FPsZA5BsDCL9ktZGcKgM107/eD7FqOAjhYmPr5HLMTs/BLjhUyu4XJyuf0i/1+ybFCZrcwHWYP7LFYckdHZuVz+vYayyX3tJRWPqcve+Wqu/5WOanP+SnOB0irQ2R44Lj1fJxSepGF3ZzPBwNeY2F/rufrZQ8vvm7zA+9sy1GF/dgbAAAAAElFTkSuQmCC"
  },
  {
   "id": "Rakuten.Viber",
   "name": "Viber",
   "cat": "Communications",
   "desc": "Viber is a free messaging and calling app with features like group chats, video calls, and more.",
   "icon": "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"
  },
  {
   "id": "msstore:9NKSQGP7F2NH",
   "name": "WhatsApp Desktop",
   "cat": "Communications",
   "desc": "WhatsApp Desktop is the official Windows desktop messaging app from Meta, distributed through the Microsoft Store.",
   "icon": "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"
  },
  {
   "id": "Zoom.Zoom",
   "name": "Zoom",
   "cat": "Communications",
   "desc": "Zoom is a popular video conferencing and web conferencing service for online meetings, webinars, and collaborative projects.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACoUlEQVR42u2aW0gUURjHf7N2MzfDDKp1LSLD0pfEMjDBgsDQAhO6WVlRbIHRCr1kQhFivSSSQSUkXTaKnoSKbkqU3awMzNAs25RKSCvI0kXNdXr4WHZzS3zYxNnOgWHnnG/O8P+d78KcndEYooVt0nVGQeu+oGl/s2mjWfhwQDQjCB8KxGQ08YO1mjB4Mxlt9Qd7wfAe0Iy4+n4hpAAUgAJQAApAASgABfCfAowZzkWZSf57z7pWaOmQ88VzId4KrZ/hbgMM+DweWiMhNQ5+uuH2C/jW7bXFWWVuwwd4+lbO50dBTTM0tQUQYFUirEv+fezle1h6EBx7ID0BOl0QHgrPnJB1VIRuWwbFOdA/ACEm6OmDjaUCmZ0Cp2zg6gXzBKh1wsI50NUDoePAVgaXHwUohLafBPNmOQ5XyAofvwH2DEiJheWFELUTFuWDJQKKNkDMdCjZAsVXwWKDmbugsh7O5ULYeChcD2WVMMMGe8+L+Lyz0i+/A4fW/oMc2J8F+zIh9zRcfAArE8FRDTVvxN7UBseui8dWLIAvP+BIBfS7obtXhEZOguRYmDYZ7r8CXYd7jTLft2+NDDCAr3hHtYzpOgz+o8PT1/mDDe+8Ea1C+atF/O5yr3iAa88hJxWWzJN+fDTkZcCVWrhZB1PMcGANjA2ROC/ZKl553DzCVcieDiYNTuyQA8D5CdKKIGE23CqA7y4InwhPmqHgkiS1/YyIzk2TJHb1Qnap/LoHwNku92rvlOT1tJYOsQdsTxxnhViL//jD19DRCUkxsvrv2iWOfcuoJULKaJ8bquoFzHPPxo/e62ZNha9dXpD4aCmvalOvABSAAlAACkABKAAFEMwAQ71ExgCvW4MjhIzoBY/m4EliI3nBV2twfexhxM9tfgEsDuyrvVbWcQAAAABJRU5ErkJggg=="
  },
  {
   "id": "Amazon.Corretto.21.JDK",
   "name": "Amazon Corretto 21 (LTS)",
   "cat": "Development",
   "desc": "Amazon Corretto is a no-cost, multiplatform, production-ready distribution of the Open Java Development Kit (OpenJDK).",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADfUlEQVR42u2aW0gUYRTHfzO7rrqumuXd1MpSUwtSwywKQlOEInwQgiAEC6noQvRST0K9dAFBgrDIXiyii0GkBV0oAkMjwm4a5UqarZplrJuX9bI9fMq2TorgiDPigX34zsws5z/nnP/3PzMjMYW5ynGhAZOKkSY9puXApwNE0kPgUwGR9Rb8xFhldG6y3u7+xCzoPgOSHu++ooQWAMyhGWflX02BEJ0HIWngFSB8g7+gqw7aHsLIgEYBGM2QVgLJB8Do9/9z+jqg9jBYb2msiY1m2P4UQjOmQ4LwqABa7mioB9JKlME77dD9Gvo7lQoms3QyKTYHAGQvWL3P09d8AyojoSodrsVA633P45ZoWJSgEQDmcDD4uNejQ/BiPwz/GVs74dNV5XV+SzXSxI42qPADvyiwxIJkAOdvz3MUZTSWOc2wkGtUAHG0ibV3EASnQUAcmCMgKFkH+4BshFV7IHGvaGhJ1tFG5hsKufcmp1GnHUwBGpUSkgFy7noG7xqBt+fhZhJcNkB1loYzsDwfwjZ6+upPQMM5T5CaFXMx25W+pisTqDZCwwDM4Z7r0SEY7PH0Recpr7NEawTAwC8lv0dsca9D1kNCofK6+MIZM5U6PdDzQenbdhsaL4GXBRKLQDYpzwnLhLXHoeHsHGfgc6VS4/sEw7qTkHJYSGvXKHS8mFBqTuht0UAJOb7C8yIR0P9sqBee7ILqHOiqHxtweqAmd8ZzgbpDfVASJB+E4FTRBwM/obNWlFKfbSwzSyD9NLwvg9+NC08ltDXUy0awxIA5UmUWSjkETRVufa+2LV4DGWcgcqt7rrBb4UacShn4+Rby62DtMUGLqptLSI/ry6AyAj5eBN8QFUvI9hwe5EHsTtj9DTaWCa2vlvXZIHQD5NVAYDwMdIvmV72JJRlWF0P6KcEmdiu0VoPtGfx45R5mpvMEIzhV7NZR2RC+WYB4eRRaqiC/HhrOg/XmLLGQKRBSjgjK9A11+wd7wP4F/rSLu+i0C11k8gcvfyHo/JeL37iEcLTCu1JoLIfhfkHFmy5AdbbY/GaVRg3eELsDVhRAZJbIyrRK5ju01oD1NrQ/FrPDvw3taFPO1LO+D0gyLEoUAQSsBN8wARAEe/XZwN4M3W9mLB8WNrIFAGoCmOolMjp43To/SkiPWRiPef40sZ6y8G+s8+tjDz1+bvMXxHIT48kpQWQAAAAASUVORK5CYII="
  },
  {
   "id": "Amazon.Corretto.25.JDK",
   "name": "Amazon Corretto 25 (LTS)",
   "cat": "Development",
   "desc": "Amazon Corretto is a no-cost, multiplatform, production-ready distribution of the Open Java Development Kit (OpenJDK).",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADfUlEQVR42u2aW0gUYRTHfzO7rrqumuXd1MpSUwtSwywKQlOEInwQgiAEC6noQvRST0K9dAFBgrDIXiyii0GkBV0oAkMjwm4a5UqarZplrJuX9bI9fMq2TorgiDPigX34zsws5z/nnP/3PzMjMYW5ynGhAZOKkSY9puXApwNE0kPgUwGR9Rb8xFhldG6y3u7+xCzoPgOSHu++ooQWAMyhGWflX02BEJ0HIWngFSB8g7+gqw7aHsLIgEYBGM2QVgLJB8Do9/9z+jqg9jBYb2msiY1m2P4UQjOmQ4LwqABa7mioB9JKlME77dD9Gvo7lQoms3QyKTYHAGQvWL3P09d8AyojoSodrsVA633P45ZoWJSgEQDmcDD4uNejQ/BiPwz/GVs74dNV5XV+SzXSxI42qPADvyiwxIJkAOdvz3MUZTSWOc2wkGtUAHG0ibV3EASnQUAcmCMgKFkH+4BshFV7IHGvaGhJ1tFG5hsKufcmp1GnHUwBGpUSkgFy7noG7xqBt+fhZhJcNkB1loYzsDwfwjZ6+upPQMM5T5CaFXMx25W+pisTqDZCwwDM4Z7r0SEY7PH0Recpr7NEawTAwC8lv0dsca9D1kNCofK6+MIZM5U6PdDzQenbdhsaL4GXBRKLQDYpzwnLhLXHoeHsHGfgc6VS4/sEw7qTkHJYSGvXKHS8mFBqTuht0UAJOb7C8yIR0P9sqBee7ILqHOiqHxtweqAmd8ZzgbpDfVASJB+E4FTRBwM/obNWlFKfbSwzSyD9NLwvg9+NC08ltDXUy0awxIA5UmUWSjkETRVufa+2LV4DGWcgcqt7rrBb4UacShn4+Rby62DtMUGLqptLSI/ry6AyAj5eBN8QFUvI9hwe5EHsTtj9DTaWCa2vlvXZIHQD5NVAYDwMdIvmV72JJRlWF0P6KcEmdiu0VoPtGfx45R5mpvMEIzhV7NZR2RC+WYB4eRRaqiC/HhrOg/XmLLGQKRBSjgjK9A11+wd7wP4F/rSLu+i0C11k8gcvfyHo/JeL37iEcLTCu1JoLIfhfkHFmy5AdbbY/GaVRg3eELsDVhRAZJbIyrRK5ju01oD1NrQ/FrPDvw3taFPO1LO+D0gyLEoUAQSsBN8wARAEe/XZwN4M3W9mLB8WNrIFAGoCmOolMjp43To/SkiPWRiPef40sZ6y8G+s8+tjDz1+bvMXxHIT48kpQWQAAAAASUVORK5CYII="
  },
  {
   "id": "Amazon.Corretto.8.JDK",
   "name": "Amazon Corretto 8 (LTS)",
   "cat": "Development",
   "desc": "Amazon Corretto is a no-cost, multiplatform, production-ready distribution of the Open Java Development Kit (OpenJDK).",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADfUlEQVR42u2aW0gUYRTHfzO7rrqumuXd1MpSUwtSwywKQlOEInwQgiAEC6noQvRST0K9dAFBgrDIXiyii0GkBV0oAkMjwm4a5UqarZplrJuX9bI9fMq2TorgiDPigX34zsws5z/nnP/3PzMjMYW5ynGhAZOKkSY9puXApwNE0kPgUwGR9Rb8xFhldG6y3u7+xCzoPgOSHu++ooQWAMyhGWflX02BEJ0HIWngFSB8g7+gqw7aHsLIgEYBGM2QVgLJB8Do9/9z+jqg9jBYb2msiY1m2P4UQjOmQ4LwqABa7mioB9JKlME77dD9Gvo7lQoms3QyKTYHAGQvWL3P09d8AyojoSodrsVA633P45ZoWJSgEQDmcDD4uNejQ/BiPwz/GVs74dNV5XV+SzXSxI42qPADvyiwxIJkAOdvz3MUZTSWOc2wkGtUAHG0ibV3EASnQUAcmCMgKFkH+4BshFV7IHGvaGhJ1tFG5hsKufcmp1GnHUwBGpUSkgFy7noG7xqBt+fhZhJcNkB1loYzsDwfwjZ6+upPQMM5T5CaFXMx25W+pisTqDZCwwDM4Z7r0SEY7PH0Recpr7NEawTAwC8lv0dsca9D1kNCofK6+MIZM5U6PdDzQenbdhsaL4GXBRKLQDYpzwnLhLXHoeHsHGfgc6VS4/sEw7qTkHJYSGvXKHS8mFBqTuht0UAJOb7C8yIR0P9sqBee7ILqHOiqHxtweqAmd8ZzgbpDfVASJB+E4FTRBwM/obNWlFKfbSwzSyD9NLwvg9+NC08ltDXUy0awxIA5UmUWSjkETRVufa+2LV4DGWcgcqt7rrBb4UacShn4+Rby62DtMUGLqptLSI/ry6AyAj5eBN8QFUvI9hwe5EHsTtj9DTaWCa2vlvXZIHQD5NVAYDwMdIvmV72JJRlWF0P6KcEmdiu0VoPtGfx45R5mpvMEIzhV7NZR2RC+WYB4eRRaqiC/HhrOg/XmLLGQKRBSjgjK9A11+wd7wP4F/rSLu+i0C11k8gcvfyHo/JeL37iEcLTCu1JoLIfhfkHFmy5AdbbY/GaVRg3eELsDVhRAZJbIyrRK5ju01oD1NrQ/FrPDvw3taFPO1LO+D0gyLEoUAQSsBN8wARAEe/XZwN4M3W9mLB8WNrIFAGoCmOolMjp43To/SkiPWRiPef40sZ6y8G+s8+tjDz1+bvMXxHIT48kpQWQAAAAASUVORK5CYII="
  },
  {
   "id": "Bruno.Bruno",
   "name": "Bruno",
   "cat": "Development",
   "desc": "Bruno is a local-first API client that stores collections as plain text files for version control and collaboration.",
   "icon": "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"
  },
  {
   "id": "msstore:9NT1R1C2HH7J",
   "name": "ChatGPT Desktop",
   "cat": "Development",
   "desc": "The official ChatGPT desktop app for Windows, distributed through the Microsoft Store.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAIKElEQVR42u2ae1TN6RrHP3u3u9uVYpPKEkq6jDSLIwwymamTGhIto1qTccj9rOU+WMbMNGMYM4wj4+TkILcad8lYTqaREiYiJZdQKUqXbdeudvty/tjZTUNi1janrPP++bs8v+f7fp/n+zzv+/4EvGD49N+ooR2MM3nzBa3dE7Rnx18GiKAjOP4iIMKO5vzvfRXSwYewo83+71no8AwIOuLsPxNCHXmI9GXI2ESE33hXRr7fF2dXCWadjHhSXU9u9kNOH7vBzz/dQq3StM8QcvHoxsr1/tjaW7T6TH5OGZ8vSKakSNq+AHh49WDttnEYm4jIzyljT+xFfs0oQl6jwLKzKd6jejFlxiDselpRVSEn5cRNukjMqa1RcOfGY9JO36H8Uc3/BoC52Ih/HwvHRmLOkb1X2fRl6jNhYmAgZEKEJ1GLhj/Xhkql5sSBXLZ+k4a8RvHn5kBIxEBsJOZczizm++hUNOqWznsNcWD2shE4OtkAkHW+iPSUAirK5ZiaifAcbM8oP2cCJ7nj4WXLgshDVFXIXz8DTq4SAkLc8PmrM2ILY+ZMTiA3+6Hufg8HS6IWD2f4u30AuJP/mM1rfuFKZvEztmwdLFn1rT/ObhKuXy5lfsSPr5TsoldVmnkrRuE33hVBUzslraoj76rWeVMzQ8KiBhMS4YmhkQHSqjriNmaQdOB6q06VFklZOPUQWxJDcRtoi3+wG0mJOfqvA4ZGBqzZ+gH+wa4oGpScOpIHQEVZLZom3yLnDmHytLcRCAUc2HmFcL+dHEvIQa3SIBDA6ABnNsaHMHaSOwJhcyNcI2tgy9dpAIz/8K3XkwMfz/dmwCA7yh7KWDr9KPJaBe990B+1pnlmTc2NeFQiY8n0wxQWVOmu93OXMHvpSNy9bHXKFRjqwT+iU7mWVQLA+V/u8qS6nt79umBlbUp1ZZ3+GOjWQ0xwuCdKpZoVs45z73bF8xNKAGWlMp3z1l3MWBztS8y+UIyMDZgXlsgnM49SfK8ap/5d2bArhBXr/OjarRNqlUb3Xnc7C/0yMCbIBZFISFJiDrdvlL9UuE0I9yQsahBm5kbkXillwdRDNNQrAbiUXkRw2ADCowYzOsCZoaMd2RN7CWMTAwDUao1+c8DNU0v9uZSCttmyExN3dAqRc4dwdN819sZewslVQtyRKTpVUjaqSNieRbj/DpISczA2FjF1njdOrhI0ag0PCqv1C8DK2gyAsodtV0xJdzH3blcyNWg3/1x/jtjv0vkoMJ7bNx7z2aYA1v1rPL36autCdWUd61elEDVxn07JGhqUdBIb6xdAnVxbIcUWbRu+llXCyjnHW8xiaZGUVfOTuJJZjNdf7Ik9NJm5y0fq7N3KK2d+2I+cSynAxNSQRV/46hdAwU1t0noOtm9uAZTqJlAmWFiZNCWx4Jlq3KJtUGs4fTyfzWvO4ju2HzuTIwiY6K4NK6War5aeoqK8Fq8hDjrF0guA1JO3AAgM9cCsk5FW/8tr+e7TFEzNDNmVHEFw2ABEorbNqVRqDu/OJtx/J3XyRhasHo19LysA5DUKju2/BsCIMX31B+BaVglZ54uw7mLG8q/fR2SoVYtjCTmE++/k9PF8Zi55B99AlxeCMDBoLl5PquuRPWkAwMi4WQyvXHgAgKNzF/1W4rXLT1Nf14i3jyPfx4fg5CoBQCatZ1N0KtPG7eHX9EJcPW2JjgnUzerT3uizTQEtQrC1USNr0LUleq3EdbUKjJtmysWjGz8khHLiYC5xGzOoqpBz/04li/92GG8fR2Yufoe4o2Ecis9GqVQTEuHJ40c1PHzwpG0ZthUDvHRX+tIM9OhpiUAo4FZeOTs2Z6JQqAgIcWNXcgSTIr10YZVx5i7Txu3mxtVHTPxoIOM+fIsdMZlEBsXzoLDt1diwd3sDcP1yqX4ZEAq1WOvrGtmxOZPkg7nMWDiMUX7ORC0azthJ7mxZexaZtJ45y0bi5Crhp8N5bNuQTkVZ7Ut9o7ezDe8FuaBsVJGSdFO/AJ7S39OxMwKhgLJSGZ8vOMnh3VeZvWwEzm4SojcHApB7pZRZofvJz3mke9/BsTM97C0ofyh7rn0Hx85ExwQhMjRgb+wlylp57g8DqKqQU3Czgt7ONniPdCT9TIFOoWaG7sd/vCtjglxISszhP0n5uha7k9iYiFmDGTdFK7PpZ+42q1JTSz3547cZ7tsHYxMRF9Lus33T+dezIguY6M6C1aMpKZIyc+I+nQw+N+QMBARMcCNynjdW1qYoG1UcjM9mZ8wF5LUKBAI4nD4dsaW2CGrUGg7tucoP69JQNqpez4os+eB1/Mb1x22gLd9sD2b13088d5vEc7A9s5eNoE8/rZZn/HyXLWvPUnyvub1wG2iL2NIEmbSe5IO5JB/I5X5B5evflehsY8b67dqGrFGhIvXUbbIvFFMjU9C1eyeG+jjq9P5+QSUxa85yMe1+y48KBXy7PZgBg+yI25hB/NaLf+62ipm5ETMWDsN/glurlXfbhnQS4rJQNvVMv91mmbdiJIGhHpQ/qiFybDzyWsUfBmDg2NX/01d9qbFRxfnUe5w4cJ2SQillpTU8KJSSlVFEdzsLTM0MkdiKqZE1UFFWS32dEnOxEUNHObLkqzEM9elNfV0jn0Qdo7RY2r52p3s4WLJyvT/93CW6axq1psUi/kFhNV8sPEl+Tln73F4XCAX4+DnhG+iCi0c3rKxNkUnruX3jMSknbnLqSB6NCtX/zwfejDOyFx0i0wGOW9+MU8qOyMJTn98MBjoaC7/19c362aMj/m7zX2MYVKUfZ0+3AAAAAElFTkSuQmCC"
  },
  {
   "id": "Anthropic.ClaudeCode",
   "name": "Claude Code",
   "cat": "Development",
   "desc": "Anthropic's agentic coding tool for terminal and IDE development workflows.",
   "icon": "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"
  },
  {
   "id": "Anthropic.Claude",
   "name": "Claude Desktop",
   "cat": "Development",
   "desc": "Anthropic's Claude desktop application for focused AI-assisted work and chat.",
   "icon": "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"
  },
  {
   "id": "Kitware.CMake",
   "name": "CMake",
   "cat": "Development",
   "desc": "CMake is an open-source, cross-platform family of tools designed to build, test and package software.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEcElEQVR42u2aa2xTZRjH/+f0Rk/tbW3XbmywrXN0V1znrswxmVuGm5IMSisDsilZ2JYQEkeQUQ1+kMSABuXiB3HgF41oCEYkZkLEqGExWLXywYFDgkJs52AX19L15gfoWHva2q1n0rPwfjvvc877Pr/n/7yXc95DIErhr9nvRwKUqU97iEg2IpEdjwWEYIPj0UBItjkf6isJlheSbdEPVYH1ChBsjD4thR4CRCg1BekQ8rnsBJCJBNjTugKG6mUgCYJ9ANvXPI6cxUlQSim0VOWwC0AhFqK7WQ+FeBFuTThhNlXOmwrk/ES/BBKKD5Ig4PH6kJuuwNoVOewAUIiF6Gwqnr7235ukzaaqeVGBcYAXW0ohFvJnANwl0KUlYV31ssQGUEqE6GhcTqv33YN45bkqcEgicQF2rC0Lij4AJEmEuDVxBwDwaKochmpdYgKo5aKw0VdJKNhHHdPXL5sqweWQiQewo6UUlIBHB5AKMTx2HyA7VQ4Dg2OBEQCNXIQXGorC2pKlFGyjk0F1ZiNzKjDSys515WGjDwAqWXAKBVQwPqFLDACNXIT2+sKI9mQpBduYg1a/myEV4m5hl6Ei6o5TJaVgD0khANCmyGCq0T1YgDSlOGr0AeDGyD8YHnOGtfWuj18FMt7cF/A4Ee1fWa9j70cXwOeG70abIsOGlbkPBiBdJUHbUwUR7cfO/oJTA1fQt301BLzIKbZrfUVcKpBzz/1y8Ln06Pv9wN4TAxgZd+Ktjrpp5/wR3ryzNDK01ub9vwBLVBJsWpVPq5+840b7gTMoXKpET0tZ0NvZuNMVsT2zqTJsMOYNYLeR3uFftyex6Y3Pse3ZEjxTnh08lYZZC0IDMlcVZg2QpZFh45PBnf101Y6anR+gu6kYeq2avhbIRLTVOLS8ZCgHbw5jYdZP9IYMun7LNew/+T3OvWbE7/YxbHn7Cxztt8Lhct9f7P5DAQDIUEvDpiWjH7a0KTJYD7VPAxw+bcE1+zheb18Z9LZlGbLh428HMeXxoq2uAA6XBz8O2bD16ceitv/H8DjyOvsw5fHGDDCrjzZmUxW4HBIerw89fedRuFSJfc/X0u7Ta9XQa9Wwjzrw/rlLGBi8CZlIgM2u/Ih7psDUvHlVPo72W5lXIDtVjp8PtsE55UHXkS/RWpuHxpLMmDrx+f04b72OE98MQsDnYEtDEQozVIyowOHoGvbEcuOBjjpIhHxsPdSPVzdWo0KXGnuUCAKZGhmay7TQZ6lx8sJlHPzMgtFJF3RpSeDNmNGkIgFujkzAMmRjToHcdAWOdNXjzVMX8U5XPVRSKu5NWECVT767DB6HRMfq5chfogQA/Pn3BPI634PL7WVGgcrcxbhy4zbe3dYICSVgZB8fUKWpVIuiTBU+/PpXHD97CW6vD/rsu+Pnh99szAzijGQpeo0VcLjcQdMjU4US8NDdXAyvz48zF69iw77TeGQR7+H5ADsAoh0igwXHrQvjhIaNKgR8XjhnZGxSYaavC+tnDzb+bvMvHpZh8nLNYM8AAAAASUVORK5CYII="
  },
  {
   "id": "OpenAI.Codex",
   "name": "Codex",
   "cat": "Development",
   "desc": "Codex CLI is an OpenAI coding agent that runs locally in your terminal.",
   "icon": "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"
  },
  {
   "id": "Anysphere.Cursor",
   "name": "Cursor",
   "cat": "Development",
   "desc": "AI-powered code editor (VS Code-based) with agentic coding features and integrated AI assistance for development workflows.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACgUlEQVR42u2az2sTQRTHv7tJ90dCNNjU/kBiYmpIbW0NhqamrSWSkz9yUshJ0Z4F9R9QT+LFgwfxIKg9iQgi9FJQUKqH+KtYlMZiWhtt6japaPNz043xpDbdNkQa2J2w7/hdZnifeTPz5u0MhQp28vKFElRgIxevURt9o9TseDUgFAmOVwKhSXN+ra80CDeatNFfGwXiI0CROPqyKaQBaAAagAagmOlr3SHHsPB27kOHrR221h0wGY3gWR5SUcJyJo14QsD0l1m8jbxHPCmoJw/QFI0j/X4c9vlh4Piq2tx6dA/j714pHwGe5XAudAaunY7/ascyrPJTSEfrcPbEKZnzhZUCxsLjCH+YgPB9CTRFoXGrGXvsu3HI40ObpVkdayDQ24/OXc4yLZ3L4OrITcSEeJk+nxAwnxDw+OULHHT3QipKygLodXocGwjI9NujD2TOr7YSSng2EVZ+G3XZHDAZjGXaQnIRr6cmycgD6y3ayWiEnERmNm2Rad+SCXIADKx8v88XRHIAsmJu3UxMDMCP1LJMa7E0kQMQmYvKtG6HixyAj3NRpLKZMq3Vsh2ejm4yAFYkCaPPn8j000ePw9rctvEJEhSG3F749u7fNICux3/g0mY6mI1/hdNqR5N521+NaWAw0OMB08Aglc0gL4rQ6/RoabSgr8uN4WAIQ24vpj5/wkw8puxZqPiriOv37+B8aBhOq70MIjgYQHAwoP6KLJvP4crdG3j4dAw5MV91O7EGOaPmP7Y4hkVfl/tfRWYwguc4SJKEn5k0FpKLmI7N4I3aKjKtqNcANAANQAMgE6DSJTIIuG6tjylEYhT++Fw/i5ikKKz2tb4ee5D43OY38SjVOWVcySMAAAAASUVORK5CYII="
  },
  {
   "id": "Docker.DockerDesktop",
   "name": "Docker Desktop",
   "cat": "Development",
   "desc": "Docker Desktop provides a local environment for building, running, and testing containerized applications on Windows.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADFUlEQVR42u2aW0gUURjHf2d29qKbdrWHNMgywiR6kswggqB66vISQW/11AXsoYgeCiq6YO8+Br6EPUWUqURFJroGPWRgZSqhtqK5Srazl5nZmR62dr0usszYjux5mmFmzvz/3/c/5/u+c44gQ6toCJnkQOs/v14s9kzkMvClEBFOAJ6JiOQ08HOxSji8SU6z/lwvON4DwonWnyehPIE8gTwB5zbZro4PbfVwusoLQHdQp+FD1FkEyookasvcAPyKm86TkLnIdU554OAWDyWFycSwY0RjX5kbAWgGdI1oPAhEAPgSSuQmgbrqAio3uAC40a5wa78/9ex+Z4QrNYUAtAyotA9pC/ZxstLLiwGVsGo6bxaq3iRz54CfR8eK8bvF8nvg4ccYG/3JH78P6tQHIgggYUAgqKck1De5sISObk/OUpUbXNRVF3C3M2IvgTO7fVyrTcriydc4Fetc7CpJdjERVbhSU5gicK8rLaHn31TO7PaxtzQ5K116Gaa5X6V8TVoAx3d4aRtU8cqC4ekEw9OG9QRcMwQnSwJZpN3udaXrU5cEspj9nWvGu/Lffqaiad2v9QmaThSn7tuHNM42/7aWwFTUTFlmTDEokGGVJwksFDUZmjYQgG6YTMVmv6smSN3/iwttgypHtnkW/NfQdMK6euDUTi9VJdbGvNVewZ5NbtYVzB+8z76pXHujEE+Y1njg5n4/krB3RmruV+kZ1+n6ofF5ImHtINYN8LjsAz8ZNbn6emkWzyoOjCmGrdZv/BTLCvySCXwN6baB/xkxaOyJ2ZvMvR+1j8DtjgiKZtpLoHVAJWFDStnUG6dlQLU/nR4NG7T0q5aCf/Vd5eY7ZfnqgfpAxLLCpKk3zsW2MLqxjAXNaNjgXOvvrNNegGDY4EJrmOtvFUvAZ7Uyt7lY4nJNIYfLPbNyo0yV2ccxnce9cZ72xdGMHFlaXOMT1Ja6qSqRKS2SWOtLh+pQ1GQ0bPAlpNMd1Bm3MY7k10bzBPIE8gT+M4FMm8g4YLt1ZUjIiV74h3nlDGIneWEm1pV12MOJx23+AGmiRqGkRzCoAAAAAElFTkSuQmCC"
  },
  {
   "id": "Schniz.fnm",
   "name": "Fast Node Manager",
   "cat": "Development",
   "desc": "Fast Node Manager (fnm) is a fast, cross-platform tool for installing and switching between Node.js versions.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAzUlEQVR42mNkwAOm1qz4zzAIQHZLBCMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALNQxxDDBl0DRWIknPlZO3GQ5tOTcaA6NJCBfYsugQw6Pbz0djYNQDIzYP+MTZ4ZWf176B4ce3n6MxMJqERovRUQ+MemDUA6MeGPUAw+jI3GgSGvXAqAdGPTDqgYHyAL5JZIYhMN06PJLQUIwFmJuHTyYeSrGA7NbhtdhjKC63AQDTLEF+OAg8ZAAAAABJRU5ErkJggg=="
  },
  {
   "id": "Git.Git",
   "name": "Git",
   "cat": "Development",
   "desc": "Git is a distributed version control system widely used for tracking changes in source code during software development.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADgklEQVR42u2aW0gUURjH/3PmorubXaSyjOohoTCCtAhdjKi0ixRlUdHlpahQ6qEsN82uVOalKOqlQl96jKAgCHspQrGIbCnIkkzKaE1D8zar7c7O9LCs67q3WfdM7UjncXZn+P3O953vnDlnGIRoPZvTFcRAm/zwDRPsNyaWwdWIMHoADyVC9AY/mpVA543orfdHR0H3EWD02Pt+KfRfIEDjM1YhoaYWCbcfgVucoS8B3pwN4/FykMRpINOTYSq9Dn7ZCn0I8OZsGAvLAJb1XuR4GIsqNJGgK0AI4rbu9YUfKXG8HNySrNgUIDNnA7IM8fwhuL58ChIeAaYTVVQlCK20Sbh5H0LuDih9PRBPH4Tr84fgEsVXqKUTW7xg5rmo4LPWwnj0EsBy4NPNUPp+wdVkhfPlU5ApUyF32MAmJfumFWHBZ6yEq7UZcnvbv5vI+Ky1MB654AunKBi8Uw5H7X1vL6WkYkJZDcALvg9wOiBWFEFqrP/7KRQQHgAYBsL67T6XXC1NkN690mRMkLGnzcXA1QYAExfvd00ZtGsysMmY4UnwW0nSLHc5ZbzvS4PVVXC1faYuEZEAv3xdWHhPi99zGOzcFPd9mauh9HZDPJNPXYJEBH/kgir40c2QXwIhJ88r0doMuauDigRRuzAbK7x7UBAYCkohrNkCpbcbA8d2oX9/LgZK9kEZsgeWSMukJxB/wDJ2+BHVyZB/EsykRG91+vgWjsf3AkbCUFBKMYUkJ6XXJwZQZN/q1N8bhIylJzB4q4yaRNyGnV4fgxFC9ib/P8kyhqorVT2PUxUA6wuIFUUwWSr9Z9NIBbbtB5uaDtn2FVyaGWRqkh+8/dopOF8+o1uFpNd1EC8fA5yOqKPALUyHkJMXGP7GWTjrn2gzD0jWBoiVFlUS0vtGyD9/DEcwbPP0/PPH2s7E0uu6sBKK2A97WSEUsR8AYL95DnKnLTx8BD0f1VoonITc/g2KfcCnirm+tlCHj2o1GkqCzJkHMm2Gt9pMmAhu/iLq8FQ2trilywNWJ7njO34/uAtIDggbdw+vi2jCU9uZ49LMMJVcVV9iPdUmwgGr2TuxZG1QX2IpwlPdlVAlQRme+r5QSAkN4DXZmQsooRG8ZnujbolCyJ02yF0dsFdZNIH/fz4QEwKhDpGhg+PW8XFCo8coeJjHzxmZnqIwknV8feyhx89t/gDOvZ+fPY68bAAAAABJRU5ErkJggg=="
  },
  {
   "id": "GitExtensionsTeam.GitExtensions",
   "name": "Git Extensions",
   "cat": "Development",
   "desc": "Git Extensions is a graphical Git client for Windows with repository, history, and commit management tools.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEOElEQVR42u1aXSizbxj/zeydb4ZJWkriYLU4wo5IlJ3IwfLVkibfaSVT1OoltSKrWTb5PECkJB8HlKJ87wy1yWekkK8pljDP/+DfXy/Pvf0neXj03kdP13X/7q7ffd339dH9cOBiREVFUfgG4+DggONMx/nOhrtDhMMGw10R8WCb8W9t9QDLhwfbdv+tF1jvAQ4bd592hP4SeK/bORw0NjYiOzv7w2t5fgWB2tpaKBQKOBwO2O12TE1NsccDKpUKpaWlAAAulwudTofU1FR2ECgsLIRKpXp9BDw9YTKZkJyc/L0JyOVyaDQaoo7H48FoNCIhIeF7EpDJZNBqteBwnBaV8Pb2Rnd3NyQSyeflgdbWVtp5nZ2dhVqtdonz8/MDl8sFAPT19SE+Pp627sDAAADg8fERdrv9c6KQw+FAYGDg25T+v7jb29uX75CQEJr+7OwMNzc3n38H9vf3aTKxWIyAgAC38OHh4RCJRDT54eEhM1FofX2dJvPy8oJcLncLn5OTQ7sHT09PsFgszBAwm824vr6myZVKJfz9/V1iAwMDkZ+fT5OvrKzg7u6OGQIOhwNDQ0M0eUREBBoaGlxitVothEIhTT4yMsJsLdTT0wObzUaTZ2Vloaqqioiprq5GRkYGTb6zs4Pp6ekPEeAKBILf7wHc39/j6uoK6enpNJ1UKgVFUTCbzf/ujocHNBoNSkpKaHOfn59RWVmJ4+NjZgkAgMVigUgkglgspumSkpLg6+uLjY0NGI1GZGVlEdfQ6/UYGxv7umq0rq4OAQEBNE8sLy9jbm4O4+PjiIyMJGL7+/thMBi+viP79esXOjo6kJKSAoqi0NXVha2tLTQ1NcHHx4eI6ejoQHNz8/dpKblcLmpqamC1WiGRSFBUVOQ0gmm1WvT29n6/njg4OBgGgwFSqZSot9lsUKvVWF1d/VDM/5RqVCKRYHJy0qnx29vbKC8vh0qlwtjYmFu1E2MeSEtLg8FgAJ/PJ+pnZmYwPDyMlpYWhIaGAgDOz8+Rl5dHrKsY9UBmZiZMJhPReIqioNfrsbCwgM7OzhfjAUAoFGJgYMBphGKEQEpKCnQ63UuN/+ew2+2oqKiAXq/H5eUlHh4eiFVpe3s7eDzehwm8O5EFBQVhcHCQGCaPjo6gUCheMvHe3h4WFxchk8ng5eX1am5YWBh4PB6WlpaY9UBZWRkEAgFNvru7C7lcju3t7Vfyzc1NKBQKYpdVXFyM6Oho5gjw+Xzk5uYSO66CggJcXFw4LT3q6+uJOUSpVDJHIDExkdh9tbW14fT01CV2YmIC8/PzxIafdJc+hUBcXBwxw46OjrqF7+zsJN6p2NhYZgiQQp/VaiV2aaSxtrZGnBsTE8MMAVLbeHJy4jaeoihiA08KCn/fB1hDwNUjMljw3PozXmjY6IX/bP45b2Rs8sKftv6snz3Y+LvNP4SujR1PstFwAAAAAElFTkSuQmCC"
  },
  {
   "id": "GitHub.cli",
   "name": "GitHub CLI",
   "cat": "Development",
   "desc": "GitHub CLI brings pull requests, issues, releases, and other GitHub workflows to the terminal.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAE6klEQVR42u1aXyxjWRj/3VIZaQkh/rfdrbRJMS/srBBJ/ekqGmsms8lgZ9FEMrsTCU9rXsZq2Hnx5GUn8WeYWemadBFrolOpbmZGEPbFtlv/pi0hphbRQT2osC8zVt2Li8uq7PfUfufec36/853v+853ziVwhISFhu7iEoh9cZE4rI24zMDpECE8AfhRRFieBv4gVhY8XFieNvsHreDxFiA8cfZJS8iTxZvpDmNiYvDZjRv4RCCAn58fAGB9fR0zs7P4Y3QUZrP58hHg8XgoLS1FVnY2+Hz+kc/Ozs7ipVaLpqYmzM/P/7c+EBgYiIqKCpQolfDx8TnRu1tbW3jS3Iz6+no4HI6LJxAbG4vWp08RFRV1tqz67h1KSkowNjZ2cU6co1Cg58WLM4MHgLDwcHR2dSE7J+diLPB5YiI0Gs2Jl8xx4nK5kH/nDgYHB8/PAnw+Hy0tLW7g1Wo1RkdHsbtLfx52dnYwNDSEXzWaPR2bzUZDYyN4PN75WaD9+XNIpdK9/zabDclJSQAAkUiEapUK6enpmJubg9VigeP9+z1nj46ORmRkJF5qtVCpVJiZmQGLxcKfRiOCgoL2+vzdYEBhYSHzYVQqlbqBB4Dp6Wm3318XFsLf3x9ra2uUfRxs29nZgeXtWzcCaenpSElJwcDAALNL6PvKSpLOh80m6Q4Df1jbNV9fkq7ywQNmfYDP5yM+Pp6cwI5JWnQkPDycpEtISKAd4WgRkMvllPofqqrOTKDq4UOyYxLEoWOeikBqWhpJZzIa0d/ff2YC3d3dsFqttMY8NQGRSETSvX7zhpH4v7u7iwGKvqjGPDWB/VHioywtLTGWxP6m6Cs4OJg5AmyKaMPlcBgj4MflkiMczUxPiwDVbjEsLIy5+pYiEq2urjJHYGVlhaRLSk5mpqYlCCR9yOb7ZXl5mTkCJqORpBMKhUhMTDwzAZlMhpCQEPKYJhNzBIaGhij1Pz56BC7F+qUrAQEBqFapqMekuSulRUCv18PlclEWNb+0t0MgEJwYvFgshkajgVAopKzW9Ho9rX68uFxu9XEPOZ1OiMRiSCQSAEBZWRmMRiMSEhIgEAhQVFyMaKEQHC4XW1tbcDgcpO21t7c3JBIJZDIZyisqUFNTQ+m8ANDV2YmOjg5mt9OxcXHQ6XTw8vKC1WpFQX4+PhUKoVarwWL9a0irxYLMzEw4nU73sMvlot9gOLbo397exhcyGSYmJpjdjf5lMuFJc/OeA//0+DFev3qF2tpat9lWq9Uk8ACwsbEBtVp97DiNDQ20wZ+4oOFwOPitpwcxMTEAgOKiIvT19UEsFiPu+nUs2u0YGRmh9BcAyM3NRUNj45HRLi8vD5ubm+dXE0dERKBXq0VoaCiWlpbw1e3bmJqaovVuVlYWWlpbKdsWFhagyMmB3W4/34OthYUF3Lp5E21tbRBGR0Pf3w+DwQCrxYJrvr74+dkzjI+PU88Wi3rFTk5O4pu7d08M/tTHKjabDQqFAjqdDmw2G3K5HN/dvw+lUkmZlPZnXart9Je5uZibm7vYw12Hw4GS4mIolUpYLZb9KGm9bzabUVBQgG/v3TuyDL2Q43WCICBNTUVGRgbq6uqw9uE0gmpbXl5ejt7eXgwPD/9/P3A17siOukSGB1y3Xo1bSk+0wkfMV8MCnmaF/Viv1scenvi5zT8HhcxLAso+cgAAAABJRU5ErkJggg=="
  },
  {
   "id": "GitHub.GitHubDesktop",
   "name": "GitHub Desktop",
   "cat": "Development",
   "desc": "GitHub Desktop is a visual Git client that simplifies collaboration on GitHub repositories with an easy-to-use interface.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAE6klEQVR42u1aXyxjWRj/3VIZaQkh/rfdrbRJMS/srBBJ/ekqGmsms8lgZ9FEMrsTCU9rXsZq2Hnx5GUn8WeYWemadBFrolOpbmZGEPbFtlv/pi0hphbRQT2osC8zVt2Li8uq7PfUfufec36/853v+853ziVwhISFhu7iEoh9cZE4rI24zMDpECE8AfhRRFieBv4gVhY8XFieNvsHreDxFiA8cfZJS8iTxZvpDmNiYvDZjRv4RCCAn58fAGB9fR0zs7P4Y3QUZrP58hHg8XgoLS1FVnY2+Hz+kc/Ozs7ipVaLpqYmzM/P/7c+EBgYiIqKCpQolfDx8TnRu1tbW3jS3Iz6+no4HI6LJxAbG4vWp08RFRV1tqz67h1KSkowNjZ2cU6co1Cg58WLM4MHgLDwcHR2dSE7J+diLPB5YiI0Gs2Jl8xx4nK5kH/nDgYHB8/PAnw+Hy0tLW7g1Wo1RkdHsbtLfx52dnYwNDSEXzWaPR2bzUZDYyN4PN75WaD9+XNIpdK9/zabDclJSQAAkUiEapUK6enpmJubg9VigeP9+z1nj46ORmRkJF5qtVCpVJiZmQGLxcKfRiOCgoL2+vzdYEBhYSHzYVQqlbqBB4Dp6Wm3318XFsLf3x9ra2uUfRxs29nZgeXtWzcCaenpSElJwcDAALNL6PvKSpLOh80m6Q4Df1jbNV9fkq7ywQNmfYDP5yM+Pp6cwI5JWnQkPDycpEtISKAd4WgRkMvllPofqqrOTKDq4UOyYxLEoWOeikBqWhpJZzIa0d/ff2YC3d3dsFqttMY8NQGRSETSvX7zhpH4v7u7iwGKvqjGPDWB/VHioywtLTGWxP6m6Cs4OJg5AmyKaMPlcBgj4MflkiMczUxPiwDVbjEsLIy5+pYiEq2urjJHYGVlhaRLSk5mpqYlCCR9yOb7ZXl5mTkCJqORpBMKhUhMTDwzAZlMhpCQEPKYJhNzBIaGhij1Pz56BC7F+qUrAQEBqFapqMekuSulRUCv18PlclEWNb+0t0MgEJwYvFgshkajgVAopKzW9Ho9rX68uFxu9XEPOZ1OiMRiSCQSAEBZWRmMRiMSEhIgEAhQVFyMaKEQHC4XW1tbcDgcpO21t7c3JBIJZDIZyisqUFNTQ+m8ANDV2YmOjg5mt9OxcXHQ6XTw8vKC1WpFQX4+PhUKoVarwWL9a0irxYLMzEw4nU73sMvlot9gOLbo397exhcyGSYmJpjdjf5lMuFJc/OeA//0+DFev3qF2tpat9lWq9Uk8ACwsbEBtVp97DiNDQ20wZ+4oOFwOPitpwcxMTEAgOKiIvT19UEsFiPu+nUs2u0YGRmh9BcAyM3NRUNj45HRLi8vD5ubm+dXE0dERKBXq0VoaCiWlpbw1e3bmJqaovVuVlYWWlpbKdsWFhagyMmB3W4/34OthYUF3Lp5E21tbRBGR0Pf3w+DwQCrxYJrvr74+dkzjI+PU88Wi3rFTk5O4pu7d08M/tTHKjabDQqFAjqdDmw2G3K5HN/dvw+lUkmZlPZnXart9Je5uZibm7vYw12Hw4GS4mIolUpYLZb9KGm9bzabUVBQgG/v3TuyDL2Q43WCICBNTUVGRgbq6uqw9uE0gmpbXl5ejt7eXgwPD/9/P3A17siOukSGB1y3Xo1bSk+0wkfMV8MCnmaF/Viv1scenvi5zT8HhcxLAso+cgAAAABJRU5ErkJggg=="
  },
  {
   "id": "GoLang.Go",
   "name": "Go",
   "cat": "Development",
   "desc": "Go (or Golang) is a statically typed, compiled programming language designed for simplicity, reliability, and efficiency.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADS0lEQVR42u2aS2gTaxTHf/NIJk3SGm2a1FitrwtaFWwtIvi4XB9IF4oiunChIILg5rrwtdWFgg8EQeTi5iK6kHt1I4IoqEVqUQr3YUWN9dmnpqltkiaddDLjInU0xhQXsTplzm6+73D4/853vvPNS2A0u/zE4GewTXOEQlPCTy38G0AESwgfBUS0nPgvtIpY3ETLZf+LVbD8CgiWzH5eCdkANoANYAPYADaADfBjTC56QEFgTcDN0vISKhSJziGNy50JHsXUPF+fQ2SF381srwPDgH8HVBp7k+jGD7oX+q3Czbm6SmZ5HDnjugGn2vrY9zCCAZTKIkfnV7Bz+gQUMfeZ6mFMZeuDblq/AvxdATaGvFxaHMIhFnx85WBrhLMv+7mzfBq1PqWgXzSdof7Wa14lh4tbQluqSqnzuXLGulIaV3sSnK+fbIq/8XaQk23vSesGv8+ayIaQl3Aijc8h8UdtpSk+omY4Fu6jKZpibpmTI/P8BBWZcqfEoRo/21u6iwOwIeQloGRdXwzmZuWvjjgnFlTglbP94EpXnM33u8w6vtubZLJLpiOlscjnomVlNQAJTWdZ4xvCiTQAzX0pnieGubNiKgBrg+7ibeL/BlQEsjUpCQJlI2J1DAa0DOtDXtP38OMougFnFgbZPdNXMOaF9pgp/qM19iYZ1HQ8sojfKRcP4OVnWZ9XprA6kM1OXNN5Ek/jd0rmfHtKI6BI7KieMGrMcDydNxZQJNwjyYmo2vdpo49iak5LFIBkRsctiWYnuv52kHXNHSOl4GHvL5Py4qwJejjV9j5n7HCN33zPc/NdcmwOMgO4HUmZ1+fqgmybVsZQxqB+oiunjE4//yS4Iejhz0WVLCsvYVXAzZUlU9g1I+ur6gZHn0bHro3W+hTu/VqNSyrcQo+H+zjQGuHa0ioagp6CfhkDtrd0c7E9Nna3Ev/0q6xr7qBnKL9u45rOnv/fsb81e4htud/F353xr8Z5lkiztqn9m8UX/ST2yCIbQ15qSp0API6nudqdoH9Yz/Ot87loqPRQVSLTM6TRFE1xO5IkY9ivVWwAG8AGsAFsABvABhhDgFE+ImOBz63jpISsuAojmsfRJrbSKnymdZz97GHB320+AOkhNYeObTinAAAAAElFTkSuQmCC"
  },
  {
   "id": "JetBrains.Toolbox",
   "name": "Jetbrains Toolbox",
   "cat": "Development",
   "desc": "Jetbrains Toolbox is a platform for easy installation and management of JetBrains developer tools.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADdUlEQVR42u2azUtqWxjGf+qR/NhoWUIUKRqRSpIglFQzsUkJDpKCGvUHBI2CM3BWEQRSQaLVsJEY4bCiQUWDiiiIcGBR4MBBEYgJkbDu6Mo1OOcm5557tesLe7D3Xi88z/u9WEvGz0VQHSKr9Ee1AP9bvLIaAf5D3PIaBF+GVU6Ni7wGrV/mhZr3gKxGrc+XyYFvnwo28d84SSaTfX0P/D9C6KNks1lubm5oaWnh6emp9P3juyRJeDyef6We/vT5KNvb2wIQfr9fSJIkrFarsFqtYmpqSjQ1NQlAaLVaMTg4KH5FPoPt268wVygUuFwuZmZmAAgGg6Xki0ajTE5OVmcI/ZVAOp0mFouVEajaHLi6uiIUCvH29obZbEahUGAwGHC73QCkUilsNlv1EmhtbcVisZDP51lYWODk5AQhBPf39wAUCoWSJ8xmc/WMEn82skwmQyqVAqC5uZne3l7Ozs7I5/OoVCq6u7sxGo0AXF5e0tHRgdFoJJPJkE6naWxspKGhAbvdzsPDA5lMhqGhIa6vr3l+fsblcmEwGCpqZBVVofX1dSGXy4XVahVKpVJMT08Lp9MpVCqV0Gq1Qq1Wi/Pzc3F4eCgAMTExUdLT6/VidHRU6HQ6kUqlxOLiojCZTCIcDgutVitMJpNoa2sThUKhoipUcSPTaDREo1H6+/tRKBQAzM7O8vLyglKp5Pj4mLW1NRwOBzs7O2Sz2TL9XC7H2NhYKdxOT08xGo3Mzc2RSCRQq9W/txMXi0WWlpbIZDKoVCoAIpEIJpOJxsZG3G43yWSS8fFxdDodGxsbZfo+n49cLkc4HAZgfn4ej8dDKBTC6/WSTqd/LwGNRkMwGMRut7O7uwtAIBBgYGAAvV5PIpFAp9ORTCaRJIlYLEaxWCzpG41G4vE47+/vAKysrGCxWPj+/TuFQqGsk//jBDo7O/F6vRwcHNDe3k48Hmd4eBifz0c0GsXhcHB7e8vq6ioXFxfs7+9js9l4fX0lEAjgcrno6emhr6+Pra0tRkZG8Pv9PD4+cnR0RCQSqXj0qKgK1cfp+jhdJ1AnUCdQJ1DTm/q9vT02Nzc/tdZkMrG8vFxdBO7u7ojH459a63Q6q88Dfr+frq6uT62VJKn6dmT1WahehernA9VJQFbLEfRlklhWo/n7tcqorNas/yUve9TcdZs/ANiguD7dZ267AAAAAElFTkSuQmCC"
  },
  {
   "id": "JesseDuffield.lazygit",
   "name": "Lazygit",
   "cat": "Development",
   "desc": "Simple terminal UI for git commands.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAxElEQVR42mNkwAM2eqf/ZxgEwH/rTEZccoyD2eHEeIRxKDgcn0eYhprj0d3KxDDEAdNQC330WBjyMcA4FEMfIwmNemDUA6MeGPXAgAEWahlkkBfLIOdmjSJ2on4yw6uzV0djYNQDox4Y9cCoB0Y9MOqBUQ+MemDUA6MeGOb9AWzAojEXr/zX568Z9qbWjiYhhtGRudEYGPXAqAdGPTDqgSHrAXyTyAxDYLp1eCShoRgLMDcPn0w8lGIB2a3Da7HHUFxuAwAVgDfq016HfgAAAABJRU5ErkJggg=="
  },
  {
   "id": "rjpcomputing.luaforwindows",
   "name": "Lua",
   "cat": "Development",
   "desc": "A 'batteries included environment' for the Lua scripting language on Windows.",
   "icon": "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"
  },
  {
   "id": "Neovim.Neovim",
   "name": "Neovim",
   "cat": "Development",
   "desc": "Neovim is a highly extensible text editor and an improvement over the original Vim editor.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAD9UlEQVR42u1aS0wTURQ9b6altBW/0OKHqGjAChIRu5CqiQILNWpQgxpUMMaA4saIijsTEzGGrdFGN1VECf6QmKhojEExaFEpogEFIhX8AaWg/dDPuIIoztSplDKDvlWTe1/nnHfenXfvfUPgY2w2pDAQwCjNuk+4bETIwPkQIWIA7osIJTbwQ7FSEPmgxLb6Q1UQvQJEjKv/2xb65wnMU8UjW5vH218dNg3L56QFhIBkuH8Qq4rD4ZTjkEsVeNFeg7oO459XjVDITT4IhgGqWipHT4GYiDgUpBRCLlUAAHYv2T/4mw+JPbqDWBadNjoEYiLm40hq4S+Aw5VqbF20i//DB0mkBpdAuFKFI6knWFc7LWYdNOoEn/MZMENIHIJu9srgEMhYuBOrNRtR//E5+3uZEOQsOYAQWuaXEnlLC5A8a8XIEpgbroHF1glzTytqzdX45uxj9YscPx0Zidn+ASEU8pYVIDJs+sgRkFA0rA4LHry7jVhVPK6YznP6rtFsQqwqjiOHZ0/vaUIjVCoPThCX1RkQoVTDaK72sZXyIaVD/EsNQIJDwGLrQpulFaYOI773s2+laROikL4gU7gn8cPmO5gxcRbK6y9z+qxfsAXRU2L4K0BIcFOJa6ZiTFaEc57ANKGRk3wANCURZi7UY+9Gc1cjXrTXwOG2s/rMnDQHa+MyhKkAAFS13INKGYmS2nOcPhsTtmPGhJnCCWK207Wy6SZefzax2qW0FLm6fFCEEm49wDAMzjw+CafbwXkQrtJsEHZB8+XbJ5S9NPhMReRSBfqcvcKJgaHj1psraPzSwGqTSWTYtjgXhmenOFQUQEnJMAz0T4rg8vSz2uerEyCXKlDzvopFAYHUxB1WM66aijnt25JyUNFQil6HVRhvIbZR8aoULV1NHFspFFsSd+GC8bRwuxIexoMz1UVwe92s9vipiaAIjadtj/7Ubx69tkqbpQXlry5x2rO0e3GjvmSwthjRGGi3mpEUlQxFiNKvh1w3XUSbpZXVpghRIj0hE4Znp9Da/ZbTLyAE+pxWXHp+DlnaPL9IuL1u6J8UwcN4WO3aKB3sLhuO3c2H3WUb2S3UY+9GSe1ZZGv3YZwsjPe85s5G3GooY7U1fX2Nhk8vYev/HpwgtjosKK7VI0u71y8SZXUGfLC+/w184b0Cv1d+2EHc6+jBBaMeOxbzJ+HyuKCvLoKX8QYEPADQ8enRR/92stPtwNvON8hMyoHL28+rrdht68Q4WRgYMMMGH7D2+kT5ZGijdKhsquDlL5OEgiLUsMEHpLk7ENh8wQ8o9/9+YICAr0tkiOC6dWzc0IhRhQHMY+eOTEwq/Ix1bH3sIcbPbX4A/TJ0X1fpwxcAAAAASUVORK5CYII="
  },
  {
   "id": "OpenJS.NodeJS",
   "name": "NodeJS",
   "cat": "Development",
   "desc": "NodeJS is a JavaScript runtime built on Chrome's V8 JavaScript engine for building server-side and networking applications.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABoklEQVR42mNkwAOaNpb/ZxgEoM6/kxGXHONgdjgxHmEcCg7H5xGmoeZ4dLcyMQxxwDTUQh89FoZ8DDAOxdDHSEKjHhj1wKgHRj0wYICFEs0+BsEMhnKmKGJ///1lmLavl+HDt3cY6hVFVRhiLFNQxDadX81w8fHZwRMDzEzMDPYaLkM7CelKGzKI8YoPXQ8wMjIyOGq6D+1MrCahxSAjKDe0SyEnTY+h54G7r27B2fIiSgzKYmpDywP7r+9kYGBANHAheYFx6Hjg5afnDFeeXITzJfmlGbSkdIdWHjhwYxfDv39/4XwHDTcGJkamoeOB99/eMZx/dBrOF+YRYTCQMxlapdChm3sZfv/9DefbqjkzsDCxDh0PfPn5meHUvSNwPh8nP4OpouXQqgeO3TnE8OP3dzifFkUqTT3w4/d3hqO3Dwzt/sCp+8cYPv/4NHQ98Ofvb4bDt/YO7R7Z+YenGd59fTt0PfDv/z+GAzd2MYyOzI2OSox6YNQDox4Y9QDVPYBvEplhCEy3Do8kNBRjAebm4ZOJh1IsILt1eC32GIrLbQBmJIRY/VuQvwAAAABJRU5ErkJggg=="
  },
  {
   "id": "OpenJS.NodeJS.LTS",
   "name": "NodeJS LTS",
   "cat": "Development",
   "desc": "NodeJS LTS provides Long-Term Support releases for stable and reliable server-side JavaScript development.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABpklEQVR42mNkwANmxJX+ZxgEIGNRNyMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALJZrtk0IYNOzNUMT+/fnLsKKim+Hz63cY6qW1VRl8ylJRxA7MWcVw8/CZwRMDTCzMDCaBbkM7CalaGTIIyUgMXQ8wMjIymIZ4DO1MrGCoxSCuIj+0SyGzUI+h54HHl2/B2VIaygyyumpDywOn1mxnYPiPaOCahXgyMDAyDh0PvHv8nOHOiQtwvoiCNIOyqd7QygOn1+5k+Pf3L5xvGuzGwMTMNHQ88On1O4YbB0/B+fwSogzqtqZDqxQ6u2EPw59fv+F8Y38XBhZWlqHjgW8fPzNc3nUEzucW4mfQdrEaWvXAha0HGH5+/Q7ny+qqDy0P/Pr2neHC1v1Duz9wZfdRhq8fPg1dD/z59Zvh3MY9Q7tHduPgKYaPL98OXQ/8+/uP4cy6nQyjI3OjoxKjHhj1wKgHRj1AdQ/gm0RmGALTrcMjCQ3FWIC5efhk4qEUC8huHV6LPYbichsA07GFWRoPJP8AAAAASUVORK5CYII="
  },
  {
   "id": "JanDeDobbeleer.OhMyPosh",
   "name": "Oh My Posh (Prompt)",
   "cat": "Development",
   "desc": "Oh My Posh is a cross-platform prompt theme engine for any shell.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAC70lEQVR42u1aS0wTURQ9r5a2tJ1ALaWttKgxkPKxfEQDJP4A2eKOjbIwiitjYjS4QGMiGwO6cGOCBjdsWJjoVohpJFH5GKBUaARMsCjFtlAo/UHtuNHE6RRasTAMmbc8vffmnHfv7bvzZgg2WWd6LtDYBcvS2E02+o3sZuLJCCF8IL6ZEBHfyMdyFYHnS8S33Y/NAu8zQPi4+6wSEgQIAgQBggDOljiVwQyUDjXGKpRmm5Cj1CJDSgEAVtZW4fS7YXXZYXEMYto7u7vOAUqixPXyJtQYK0EISWj/YX4UD4e74A4ucV9CBqUOnefuoza3KinyAFCpL8XT+jbkqw5zmwFFmhxP6u7BSOkZuH1xBl22F5jwzCBKR5GvOoSmwvMo1xYx7DzBJVztvQtPyMtNBi4WNrDIj7nsuPamDUPOcfjXAwhGQhhz2XHz7QP0zw0zbNXpKjSbG7kpIXlaOhqO1DIwmqbRPvQMkWiEZU/TNB59fI5QJMzA6w5WI1uu3nkBZdkFkImlDGzUNYlvqwsb+njDK3j3fYRJgIhwQmfeeQHF6nwWZnNPJfT75GHbFGfl7byA/bIMFrYQcCf0c/pdcWJlctMDsSv8cy2hXyiOjSJOrG0XEFgPsjDpPklCP1kcG3+cWNsuYDG0zMK08qyEfjqFJk4sDs4Bm+fzlpqxSJ23peZPuYCRH5Osmi/VFCBHqd3QJ1NKofpAGQOL0lEMOce56YGX033MuYQQ3Dp+GWIRe8glhODGsUuss6Pv6/uk/r22ZZTonniFuVUnAyvRmPD4bCsqdEchF8sgE0th1pjQfqoFJw0VzFko5EWntYfbcdpI6dFxuuWfx4HlsA+3+ztgX/zC7Tjt8M3jyutWWBwDoOnk9mLQaUVz753/Jp/yiy0jpUdtbhVKNCYYKB0oiQIEBL7fT2RjbjssjgFMLc0KN3PCrYQgQBAgCBAEpEbAZi+RwYPXrXujhPiYhT+c904T8ykLf3PdWx978PFzm1/DRA14YyIOpgAAAABJRU5ErkJggg=="
  },
  {
   "id": "pnpm.pnpm",
   "name": "pnpm",
   "cat": "Development",
   "desc": "pnpm is a fast and disk space efficient package manager for JavaScript and Node.js applications.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABPElEQVR42u2aMY7CMBBFv2OEBBeg3Y1EsR2HWGhoucbScQo6uAYnAG5AQbrtAg1R2C0jWAkpMQ1ICIQ9RYBMdqbNlz3PY2fGGitYbD96MyiA1ftrde+bKrLjFBDFwXEbiMfN+WtfPTA3j9vqX0eBfQQUx9W/2UKcrUIR1b5WTs1hPoD2O9B+26pLwynScIbq59A55t/4vfwREAABEAABEIDHJ7LDfODUZNECJomQhlOrziQbmCQijZkbQPo9IQ2mm114jZYdNF4ig4L2O7nMW8l1PzZazlICMDD7X4JODrEACIAACEBRMjHVsm3g1sTBKWPPngegP3qkUiKLA5jdD6mUcJUcuQJQLuAPudQTSgk5xAIgAAIgAP8bQPoDLwewNZHBoN1ajkPMMQpnn8vzG+UUhUtfy/XYg+NzmyNeioGRSbIUwwAAAABJRU5ErkJggg=="
  },
  {
   "id": "Postman.Postman",
   "name": "Postman",
   "cat": "Development",
   "desc": "Postman is an API platform and desktop client for designing, testing, documenting, and collaborating on APIs.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAD7UlEQVR42u2abWxTZRTHf91W5rp2FNgicQ74oNhO4oLEFbYFphAkYQGZsKDGEORNCckCESUYvxgDJDARY0RCICEIEtgW/WQcbKAbcRAY4lsbCSSUl8g22aB7gXZt/XBYyjaZ97ZPt97F86m5z729//9z/uc8zznPNTGIhde5wiSAmT4/Y3rkWCID10LEZATggxFJMhr4/liTMLglGW32+3vB8B4wGXH2B0jIyJai7J/MoyC3ABz5MDEXxowHq13GOtrh75vgdYPnLLh/goA/QSRkyYDZr0NRqfzWYl13ob4aag9Bt28YCbwwD15dD+mjo3u+ox2qdsK574eYQHIKlL0HBQvUyO/0N3B0O4SCQxADySmwchtMKVIXiYWvSLzs/0A3Cf1ZaOmm2MGHgvBrPTSdAP89uZZXDGXvxtkDrvkwvST2Gd/7PvzWAKkWmf2SNWBOhcJFcOkCnK+JgwcsGVBaHjv4Zm8EfF4x/H4a3Gci44s3QJotDgTmvKk9TQ5mqRYwJcEEp6wLj6VDmjUybrXDS68pJmBOFVfHYn80wo634OQRmLUELv8MozPhmXx4amrfe4tKIdmsMAZyZ4DFFh3wcAi+/QLqDsFzs6DpOGTlwNbvINgDtrEDn7HawekSqSnxgCM/OvABP+zbDLVfCXivG3oCDyYk49/B95rTpdADOQ794P3dsGcj/HlOgtXrFinmOLSt3BOcCglkZusDf68Tdq+HK79EwNvGSsD23Jd0/F82LlthEOvR//0uOH4Qbl6OgM/KgXAY7rbCso/AZNLwTusw1AP+bji8BZqvwoqt0HJNpNB2CzrbYe0uNalYt4S6O7S9eFQaLP8YggGo+hReXAo1ByAUgvLdMOZx7ci6OhQSaLkuRYoWa70BX26AW1dFKjOXwOw39IEHaL2uUEJeD5qJ7npHwAM8WwjzV+kHr+Od2gh4GrWB/2wttDfLdqFsI6zermtf08fcjQol5G6EzjuPzt+94O+0wPNzYFE52LOij0xfm9TOyggE/NBQDS8vHzh2+y8Bn5kNK7bApCmxp5b6KkkEStNo3WGpYfsHbGWFaLzkbTXgfbfh1JE4bKe7fFD5Sd9rNy7Bk5OhYCHY7GoS+7EKSdtxqcjO18DTU6Vy6i0D84rVrUo/HIMLtXGuiY/ugIun1LfYmmqheucQtBZDQekeNFSrA/9jJRz4UFbsIW1sTZsrNazVHn3AVlbI7A9bazHNJjVsUal2Ir42aKiCuq9l600itNeTzVJFOVww0QnjnoB0OxB+qLnrkUXRc1Zznv//fCDhCQx2iIwBjltHximlEb3Qi3lkeMBoXngY68j62MOIn9v8A8GYUBBrk4FLAAAAAElFTkSuQmCC"
  },
  {
   "id": "Python.Python.3.14",
   "name": "Python3",
   "cat": "Development",
   "desc": "Python is a versatile programming language used for web development, data analysis, artificial intelligence, and more.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAD6ElEQVR42u1aSUwTURj+ZqAsbaUU2kJbkB1RBEU0xA0jiRr1okZN8GCiV5eDisaDJupFTdSLxhuJxhiNiSYeNGpcEFQMcUGghgAKganQ0kJb2kqXGQ8IcelMB321HeJ/67z3pt/3v//92xsKAlJ1+BaHGJDXZ7dRfGNULAMXQ4SSAnAhIrTUwP+KlYbEhZaa9n/dBcnvACVF7f9mQlKWeFIvqsjXoqbMiBKjGpmpciiTZUhOiEeQ5eDy+mBxeNFlHkXjxy9oNJkRZLnYMCGKAk7WVmHNgmzRa3otThy91ozPQ87om1B5jgZrFmTDMx7AubvvcaOpK+yaXF0Kzu9aDlk8HX0TkidOvOJRaz9uvegGAKwqNUCvVgiu06sVmJ+dhnefh6NLYNL+Kgu0yNWlwJAmh04lF7U2URYXA4eYm6CQla7EjYNr/4h8VAmMun1o6bLwji8u1IGippEKR5qAIkmGrHQFqB/+/tL9Nt759XtrQPEw4ACsmKuHJiUZAGBzfUVz5yD8QZY8AVk8jX0byrG5Kp+I95iU2pXFqCzQTv3us7pwoL4JjN1N1o0e374E25cXEgUfSnK0s3B65zLQNEWOwKJ87bQClVhhOQ5ciKNcpFehpiyLHIGNlTkR0bbdNY44OjSE1fON5AiU52qIg++zutBrcSJPNyvk+LxsNTkChjQFUfAWhxfHrr/GqlIjUhWJIedkiAyGorxQXJgDxXFAW58NXV9G4RkPCNp8z6ADzzvMKDKk4siWRfyaFXmI/zqQOT0+1F15iU5mBNWlBuRnqHgJ0xSFhXkabF1aiLKcdN4ARzyQsSzHq5Ezd97CPe7HzUPrkJEqJ+ehRNYLos7AkMPDq/2GDjNO1VYRBQ8A5hGCgezjwAhPYeLCbI0SeRkpxL1Ua6+NHIGnbUzI5wGWRZoyKSIx4t6bXnIEnrQNoGfQETqjjEBm8fjDAN70WMkRCLIcDl99hf7hsYjmQYEgi9vNn3DiZgv5bJSxjWHHhYdYNicT6u9mM+z0hvUkuy8+EQ2GsY/B5fVHrh7wB1g0dJh/erakSCfQsaCwZ30Z7/jlB+0w9dtjoy/E13IRIni9MUE6nbkgy6HuykvUnn8IxjY2FZmjXhP7/OLKP6vDi0bThPm1dFtgTFf+u1RCSEz9djB2N4xhMtZMtRz7N5aDsbuniiO3QOL3z0zIH2RxoL4JfVZX2Lk7qotRt6kCiiQZnrUzaP3LphbR9nocTaG61IAVJXoUG9XQqZKhkidMkXR4fLCMemAaGEFDO4OWbsv/+4GZcUcmdIkMCVy3zoxbSinuwiTmmbEDUtuFH7HOrI89pPi5zTf6JWGJIKmoSwAAAABJRU5ErkJggg=="
  },
  {
   "id": "RubyInstallerTeam.Ruby.4.0",
   "name": "Ruby",
   "cat": "Development",
   "desc": "A Ruby language execution environment with a MSYS2 installation.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAE40lEQVR42u1abWxTZRR+7r297bq1ZV0/WCcf2RY+kgkTGSHTOIYiICK4TSZjCS7CNqeoCBKQ/RhoJERD1B9oIkYTE2MyjAsmmEXcRNQwtrpoho5t7IsN1q5la29LWW9vb/3hVtq13W7j7UYXz597e9/zts/znnPec07fS2AKMeas8OE+kBxjGxFpjLifgQshQsQD8KmIkPEGfjJWEnEuZLyt/mQrxL0FiHhc/RAXimeRxNa+BGQLFoLWasGaTGCHboWoUIlJSC3bA1Xuo2Cam2Cp/Rqs2TS7LiRNNUC/sxTqJzdBqp/vfz5Sfx69NdUAz4OgKGi3F8JQ+TLoFI1fh3e50FtzFLaLjTNPgFIokFb1KnQFz4Gg6bA6fceqwVxpwpLTn0KekRlWh2fdaC8txlhf78zFgCr3EWTVnoO+uCQieABQZK+Cx2qB6YvPwLvd4UFJZZhf+sIMBTFJIq3yFSz58GPQOt206hOgR+rPo6O8DOywOQLR7NgTICQSpB8/AcPeSoAU9lV3u7v89672v3BtdwnutP0ZurtotLElQEgkyHzvA6Rs3iJ4jo/nYf/lUtAzz20rOl7aA+t3dcHAZAkxJEAQWFx9DPMeWxfVtNEf6uG5bQ0lxrLof6cG/Sfeho/jAADc6EjsCKRVVEGzdVtUc3wch6HPz0ypY637Bl2vVYFj7OAYe2wIqNbmwvBiRdSkzV99ibHe7shGpWnQKRp4hs0YeP8kWJNJ/ExMyuVYXF0jOGD9gdvViaEzn0C7rQCK1TmQKFWglCpQKhUkSiUopQpkQrDPj16oF59AatleSA1pUYH3Op3oPnwAvNsNSqWCZsszguZxNpu4LkQlKaAvLonO7z0e9Bw5CPfADQCAw9gseC5nGxWXQMpTT4NSKKIDf/QQmCuX7+37nR3wMowwAgL1BBNIzssXDJ53uXD9jX2hBRnPw9FqnB0LJEQovCaL++YgOsrLglY+UBy/twgjYBc5BkhaOn2iariA9t074eq8FlFHaByIHsTOMPXKhLBDt9B9aD96jhyc1sfvdl8HNzIy8wQGPzoF983BgCj14c7VNvS/exxXC7eCNZuh3rARZGLiNNHtg6O1RTQXEpwH3AM38HdxAeTLloOUyTDW1wuP1eIf1xXtgHZ7IXjWDabpMmw/NcB+6WLYksDR0gz1hk2RObIseJdLXAKyhYtAyRPDlr4gSX9hR0plSM7LR3JePnxeL5ytRow2/gjbz43wWCyC4kDo6kflQg/s2w99SWn45uPBlUF9rb++oSgo16zFosPVWPl9A7Jq65BWUQWQZMRGJpotVDCBpBXZUK9/AuqNmyFRq0PGhZbVCemZMJRXIevsOdBTNCyczS4ugQWvHwAIAqRUBu2zRaFJbt366FsKipo5F0pIz/Df63eUgJBIgmIjcFwMEd2F2IDtk9bpkJz/+H9a/em3UJFdyP7br0Gf9cW7AmqkGBAQ2wKWb88GZVjFqoeRuGw5JMnJSMp+aFYtICgPeCzD6HnrTWScPAVKqfzXCs/vgqPVCCLK7szH8/AyDDjGHvHq/KM1Nv+N0ikaaAuKoFy9BpRqHu52dUK+dOn4DzP3gDgYcHY7vIx9/Pn41cHA63Ti//OBuXQ+QE51iIw4OG6dG6eU8WiFCcxzwwLxZoVArHPrZY94fN3mH6pyCrMg40+tAAAAAElFTkSuQmCC"
  },
  {
   "id": "Rustlang.Rust.MSVC",
   "name": "Rust",
   "cat": "Development",
   "desc": "Rust is a programming language designed for safety and performance, particularly focused on systems programming.",
   "icon": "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"
  },
  {
   "id": "Starship.Starship",
   "name": "Starship (Shell Prompt)",
   "cat": "Development",
   "desc": "Starship is a fast, customizable, cross-platform prompt for PowerShell and other shells.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEuUlEQVR42u1abUxbZRR+7u13u1JKKTjBbTq7uRmzCUT/wKJDSAzDZMQPIpmJM/4yOqJDmcZo9IcYXZZN5iROWVy2zK8lW9FkQ0nmNgIqm25xCnVCB92goy39vi33wx/oEEpv39Zb5BLfXzf3vve+z3Oec849576Xgsi4bGgWsADGynALlewatZCBkxCh5ABcjAgtN/CzsdKQ+aDlZv3ZKsheAUqO1k9wITkPpWRSapXQV6+GbqMNmtJiqFaYQZv1AADOGwHr9CHWN4zotw5EOgcgMOzCcCHarEduYwVynroXdK6O6B7eF0Fgfy8mdp8GPxH97wgYG0pgaam5Yel0B+eNwNNkR+jTn+Y3Bii1AtZ9D8Pa9kjG4AFAkadHwUePIX/PZlAqxfwQoFQKFB5sgHFLqWSBmLP1HhR88nhGJNImkL9nM/Q1a2b5Av+vSRhq18Ky86HsEjA2lCRYXoixCH1xQTIlljy6PjsEaLMelpaameDjHDwvfQXPK18j/uuYeObxMxirP4hg+w+i8yzvbAJt0kpPILexYkbACiyPwMe9CB7uAzcaxMTOU2Bd/jnvZYd8cN3/PsIdlzDe3AHW6Use2BYDTM9VkCeCbery11MGrk6FwvZ6UFrV9DmagrbsFmjWF0GRp4e1tQ50TqLl2KsBXK36AOygd+rEJAc+yMCwaW3S9dRrChDY100UW0QK6KtWJX1J6atWIfeF++a+URDgfvII2BE/VLfnQ33XUgBA6OhFCHFOVAVdpU06F0r1MMVNxjnPR7t+B3N2EMrlZhT3bkNx97PQVdwGIRwH6/SKG+0BCQlo7i7KKKtEv/vjhruBpgCKAhR/dYMKOsWaxdIVc6pb89IGP+m4juipy1PHg164NuwFbVCD6XGCNmqgXGYWB0a4JhEB2qQjBi7EWHjfOInA3rMQ2OkgjF+8Nu0e1atBKcUVIC0MJSunAYAPxTBadwBM95DovMjJfrAuP5RFpvlpaHg/WcnLXQtAWWQCpRG3Cx+Mwd96JmXJLRmByUEv0cNUNisK2uuxbKAZea9Vi6vQcUn0Oku4JhGB2DlXemWyxQD1uptTGoUPxZKved4lHYFolyNt31TZrDDvqISmpHgqfQIwv1qFpce3wvxyJXQbbeD9THKFOgek68gorRLLHTsy77zGgoic6If+wTugsC5JPd8TxhXbW6Jv67QUEBgWgf29mXdehUYYnygjAg8AgbYeIvBpVaMTu0+D85JlBqZ7CL63uzDZ705freuhlBkqIwL8RBSeFzuIGnX305/B92Ynhkt3YaRsF/zvkQPybLeDDzDZ6chCR86LNiScJ4zRugMz6v34b24w318hc50PexD68kJ2e+Lx548hbE/M4ZET/XCVtyL243Bivzu7h55jhI//Ak+TPftf5oRJDu4th2B5txaadUVgepwIff4zYudGktRRWhhq70xpeU+TfUbtlNVPiwLLY7zxGNFc0zPloAzqpAHr2W5P222yVswlvMxW5iO3ccOcsRJo64G/9UxaATuvBCiDGoWHGkBpleDcIbBOH5i+YUS/cSDa5SDO8//vDyx4AmKbyJDBduvi2KWUowp/Y14cCshNhX9iXVw/e8jxd5s/AfV52jdLywlrAAAAAElFTkSuQmCC"
  },
  {
   "id": "SublimeHQ.SublimeText.4",
   "name": "Sublime Text",
   "cat": "Development",
   "desc": "Sublime Text is a sophisticated text editor for code, markup, and prose.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACfElEQVR42u2azWsTQRjGf7umpTStpdhqi8k2jeJBQ1FaQa03IX61FYUIfvwBHlSwJz35cfdQPei5J7Wg1RZRDyJUEUERWiOiNslGSyPVVlsJ0W4TD0O1VBs02d3sxL6wp2Fmn2fed+Z9Zt5RyGKZy2RwgClHUBZsczLwvyGiyAA8GxFVNvDzsapIbqpssz/fC9J7QJFx9n8LoUUC+VjNBth4DkKD0HL2n7u77A9aVYBuaIfVB6Bqza+2d3cdSkB1wfJNsCoE/hCU15s2tHUEXOWwcpsA7OuA0iprfmPqaGXLQNsNDW2g7QKX23Ln5k+gQgPvDhHT3u2glti6pHIjsNQvAPtDULdlIVHrUAKBY9B6wSJ9YNhAoEIzH/hUDKI34MVFCfLArE1GIN4Pwz2QeAQ5Khp7CUy8hEgPvL0Cn185PA/MtfQ0DJ6H8CX4GpdQC6klsP4kHNJhfxhazkBts6RirnotNJ+GfU/hYARau6Bua85bcWHVaGUjBI7DngE4HAdP0AYC+i2YCJtPxu0Bb9CGRTw6ANcCYvZ8HSIbr9gsZLIUmfhn8onCUJf4ympB2ynIeIOglkp2IkuNwetuuNMO3fXw5BQYSYd74E8LsgAhlR+B6nXilKW1mbavW0/A7YGmTmjcC5W+gt8J5CCnj0LTCesEnuUElCXWCDy9D8aeSSCnM2n48FgAjl6HL28kUKMzKUg8BL0fhq9CMiHBtYqRhJH7IjxivfB9UoJrldQniN8WoN/fg5lvEiSyKR30mxDrg9EHkDZw9jZqJGF8SBzCY73w8TmL9YH/uj6QrYiMBOXW4qjQyOiFWczFUyOTyQtzsRbXYw8Zn9v8AJpfrvKZCp7LAAAAAElFTkSuQmCC"
  },
  {
   "id": "WinsiderSS.SystemInformer",
   "name": "System Informer",
   "cat": "Development",
   "desc": "A free, powerful, multi-purpose tool that helps you monitor system resources, debug software and detect malware.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADBklEQVR42u2au09TURjAf/dRGgoXyjuUR2N4WAUxApoQFQZIkAmjxsUN4+Bq4uLkpP4FLsaNhMWFGBMHokIMKgQxgrzFFihQLBQKrW0prYNiKA1IYg33kvtt954vJ9/ve+U7OUdgH7l172kUFciTBzeFvdYENRt+EBBBC4bvByJqzfjdtopoXESteX93FDQfAUGL3o9LIR1AB9ABdIBDEzmRm6WYjJyvKaeyrABLbgam5CSigP9HEH8gxJrXj9PlwenyMPFtkaVlr3oATh0vou1aPSkmY9xaumIiXTGRn2PGVmIB4PX7UTqev1MHgLUgm9s3GpElUZspdLmpOsb4YCjMs5d9DI3N4vUFMCbJWHLNVJYXUnemDHOaST0AsiRy/HdabMuLN5/o/jD25zsc3mLS7mLS7qKza5ALNWUoqcnqAFBSk+NSZ2XVt6d+JBKhp39cPW00HN6K+9dYd5K0BHn4v0dg3Rdg1euPyetjRTk8vHud0al5Jh2LzDiXcTjd+AMhdRbxq3cjXGmujflnkCWqbEVU2YoAiEajzC6sMDBsp6dvDN+PYEIApJqLrff/dZOvM0vkZCgU5mfuffAQBNIVEydKLNSfs7GwtIrLvaYOAIDBEQcz88uY00xkmlMRhL11DbJEdYWVjyMONnwBdQAAuNxr9H6cpPvDKPa573jWfnUjs5KMsItIFEUEAYbG59QzC+0s7IFhOwPD9j8z0tXms1yoLY/RK87P0sY06vMHae/sZXMztuVKCRg9EgJwp+0SFWUF++Z9kkFCkmIVPF6/OtpoqTUPW4kFt2ed/s/TTNhdOBdX2PAFSDLIFOZn0tpUgyjG+mt0yqmu80B2hkJLw2laGv6u6/as83ZgQh0AwVAYWZYOrO90eXjc3hVXE4cGcPdRByXWPEqteRRbssjJVMhIS8FoNCAKAsHQJqteP7OLKwx+cTA44iASiahnlAhvRRifXmB8ekE/1OsAOoAOoANoDGC/S2Q0cN16NFJIi1HYtvnoFLGWorDT1qP12EOLz21+AstSFlUL3/pIAAAAAElFTkSuQmCC"
  },
  {
   "id": "Unity.UnityHub",
   "name": "Unity Game Engine",
   "cat": "Development",
   "desc": "Unity is a powerful game development platform for creating 2D, 3D, augmented reality, and virtual reality games.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEbUlEQVR42u1aS0hqXRT+fDVIiIoaRNCJHhiBAyc1CR2cGmQUUWGTQJJIiIgeVhakWYFG9JikNaioWYMsJISgBz0mNYkGRTTIoMQgIbBMe539j2781dWbj7wad4GDs9fenvXttb+91l77sOBHCCEEUSAsFovlUxfNhn8FCCsWDPcHhB1rxn+0lY0YF3aszf5HL8S8B1ixOPufltA/AB/k6OgIXV1db8+tra04ODj4PjKESxwOB2lrayOZmZmEpum3dpqmCUVRRKFQkMvLy3C+koTFA16vFyaTCTRNw2w2wxetNjY2UFJSguHhYbjd7uhYQuvr6yguLv6yUR6P5w3s0tISQt1DggZwfHwMmUyGhoYGXF1dBTz++voaHR0dqKysxOHhYeQAOJ1OqNVqlJeX+yQml8uFVCp9ey4tLQWXy/VJ+OrqaqjVajidzu+LAy8vL1hYWMD4+Dju7u589isqKkJfXx8EAsG7dpvNhqGhIWxsbPgcGx8fj8bGRjQ1NSEuLi68ALa3tyGXy33qMzMz0dnZibKyMr//s7e3h4GBAZydnfnsMz8/D4lEErk4wGazMTo6+kfjf3lIr9eDzWZHTyBjGAY1NTVob2/Hzc2Nz363t7fQ6XSQyWRgGCa6IjEhBGazGRKJBBMTE3h8fHzHn9nZWYjFYszNzeH19TVsgZgb7sj+8PCAiYkJrKysoKenBwCg1+txcXHxLZlESAAKCgpwenoKl8v1SXdxcQGlUul3fEJCAvLy8kLKk0JaQrW1tdjZ2UF9fT04HE5ApK+qqsLm5iZqa2v/LgcSExOh1WqxtrYGsVj8x/6FhYVYXV3F2NgYUlJSoofEOTk5WFhYgNFoRHp6+id9eno6jEYjFhcXkZ+fH70klkqlYBgGzc3N79p7e3vfpRdRfaD5HR/CFbjCBkAoFEIkEoVsgEgkglAojByApKQkaDQarKysICsrK2QAWVlZsFgsGB0dRWpq6vcBiIuLg1KpxO7uLhQKBTgcDux2OwwGA2w2W8AvttlsMBgMsNvtYLFYqK6uxtbWFpRK5Zcz0aDPxA8PD8RoNJL8/HxCURTJzs4m/f39xOVyEUIIsVqthKKodz+r1UoIIcTtdpPx8XGSm5tLKIoiAoGAGAwGcn9/H9SZOKC6ECEEFosFBoMBDofjkz4lJQWdnZ3g8/mfdqHJyUnc399jZGTktweXtLQ0qNVqVFRUwE81PfRtlGEYn+dYp9OJ7u5u8Hi8T7rW1lY8Pz/7nZxgMtSgKnMejwfT09OYmpqC1+sNicQ8Hg91dXVQqVTg8/mRLS06HA6MjIxgeXk5qOoCTdPQarXIyMj4u7XR/f196HQ6nJycfDnt0Gg0X8qdIlbcZRgGy8vL0Ov1PqsLiYmJaGlpgVwuDyh7jWh12uVywWQyYWZmBk9PT29lFplMBpVKheTkZMREef38/ByDg4MAgL6+vrBE7X/3A1EJgBVI2EP0Xbf+jBuaWPTCL5t/zh1ZLHnh/7b+rI89YvFzm/8AFg4BI8NRqloAAAAASUVORK5CYII="
  },
  {
   "id": "astral-sh.uv",
   "name": "uv",
   "cat": "Development",
   "desc": "uv is a fast Python package and project manager written in Rust.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABoUlEQVR42u1aO07DQBB9s3aCLBSEghFCiIaTIC4Cd+AENDRUHIGSgivQcQEkGgoaChRFISEKxApZDwWKiGJsOV7/xva267Xe2/dmZn+EiPZy2mOUoB3d7FFYH5UZeBwiJAF4FBElDfwqVgXhTUmb/VUVxCtAEmc/YCHJzY7z0eHVTninBaiN4Dx4zzP0rj8AAAcXXdiu9b8F2gC1guVoPtB4PR+kQ8B2rZCSFyGt8zeAHILaJGkWWgLMZsPNCWQIwPQHsQiwKYEE44mKthChTBZiQwIsrw5QmhYsPIjrmYWaIDYEYFrI0lQgWRJh4XXAz6UQZ2ghLtFSIgkYzim9ZKeAD5QojXIdY4DLs6VMgqW1b8M96/zuOrsqszRqZzUz1rZC59gRbCHU/VhFvAKNhQq3UJqnEjlVVT3yocd++grokc6FwNvlEO+3k/SX05MHL3Pw06cZvvt67SCOVcjG91NQm7B14sDetcKXP1+8dsDrTx/TxxmGdxOAAd9jzPu6uR+QQyDqEhkCrlurcUspUYUF5mooIE2FZazVeuwh8bnND488jvQ00pbbAAAAAElFTkSuQmCC"
  },
  {
   "id": "Hashicorp.Vagrant",
   "name": "Vagrant",
   "cat": "Development",
   "desc": "Vagrant builds and manages reproducible virtual machine development environments from declarative configuration.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADX0lEQVR42u1aS0hUURj+zp25d0Y0SzdpRUEYBUG6kJygRIegjBYmObSIAh9Ri4KgVQ+lrFWLtkYEPpK0KYwEIRNq1HxSpIaCoZEplqmRD8a5r9NC1FJn7p07dx7X+pdz5pzzf//j/K9L4IMSzk9TRAB9K40l3tZIJDOuBggxAuO+gDBGY34lrwwMTozRpL9SC4bXADGi9FeZ0D8DgDUBhXYO7SXRKLRzMOkAnxAg18ai7VY0rhy3gDMHyYQO7TGhxGHF7sRlrnuHJVyr8aBrSNLEfPIOE247LEjdaVr6bWhcRrHTg8aPon4ACjI5lDgsa65RCjg7BNyp9WBcpTtt3khwNduC3DQWxEuScP2JBw9f84pnqVJYfAzxaQIOG4usFDPu1fMobeRBqff/XjjM4fIxDjFW4vPOuGgSWifeYCUoyrEgivN+cRRHcCPHosi87k48+F0O+evSNyrpB6DuvYCpWapSE9rW/krWflE0dIv6AeBF4HGroOpAh431unbqAKvqjKoWAaKscxyobBYgq1BCXgYH1rTGa8EAZ9I5xf2SDFSrFJZfAL5MyHjTp6zWhE0ER5JXP25ZKWZsiVN23le9Ikam5OBE4vImdZLJz1gt6fxMTtc7NAFo7BXxdVJZOrZdJuzbvmxHe7cxSEsyqdJyU78YPAAyXXAwNXQ2fdlhC+ycrn4WUCB71CKAVyGknP0s4qIJ4mMITqQqvz6CCNS0Cf6yA7O/GyZnKeo/iMhO9b3VygKnD7JgGMDCqos1EzM0+AAWHI1XBLBoRgxRlzZUNAsIWUHT/klC/6iyM2+NZ5Co4ukcGJPROSiFtiKrbOahF5W5vGewQQPg7BAxMx94OT3noXjWKSLkNfHsPMXzLjFgALVdIqbdNDxFfZkrcDOq1Oi8ugDoG5U118MA8P6zhJ5hKbxtlXKXdglWBCh9XQBoDUDTbooX78TwA+A1pgDVrQLcPI2MzlyZS4DkZ9lc9VZAxLQWR6ZkvOxWbw4NPSIGxuTI6o0WPnDjUvk8fvhobv2coyhyepB3342I7U7HRhFcPMrhnJ1b6nMK0kICeLeODyhohbS9npTA4OZJCygFip96gtZb+j8fCDsAX0NkGGDcuj4mNEbUwiLP62dGZiQt/Mnr+vrYw4if2/wGZZ5UpaKDoYoAAAAASUVORK5CYII="
  },
  {
   "id": "Microsoft.VisualStudio.2022.Community",
   "name": "Visual Studio 2022",
   "cat": "Development",
   "desc": "Visual Studio 2022 is an integrated development environment (IDE) for building, debugging, and deploying applications.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACVElEQVR42u2av2/TQBTHv+ekadNQUiIU0qSJTdIBqCgindlYWZEYEX8CK/8CLMzMrAwMDPwHbSEqAgnh/DJtg5wW0oak1Dg+JtSe7ThRMY4vuhufffb73Pvee3dnE3i0F49fUoSgPXr6gAy7RsLs+DgghAfHvUAk3py3+yqB8ybxNvr2KHAfAcLj6DskJAAEgAAQABNr0fN2vPvwDgqrOcb2+vlb6M19z36J5DzuP7kHQk6XYd/3Onj17E2wEVA36w5baV0e2a9YlhnnAeCLy7P+O4D2aQ8nfYOxXb1VgCQRz36lMgtpWRS1983gAayBhVqFffFcYha5a0tD+1zKJJFaWmRsu59bOO7+mswkVjcbLiOsDB/9dWUsKQYG0NYOcKgfMTZ5NYeZ2ajr3q94m5WPcWxA+7g72TSqbrFRiMxEIN9cdtyXKaZxYXGesdUqGgamNXkASulIGa2U5bEkGDhAr9PHt6rO2LIrVxBfmDt9SUSCspZn7jna746sGYFVYnseJxJh9F64kUUsHvMt9/sO0NjegWmYQ/N90S4pClR9kI9vAKZhorG9w9guL6eQTF9ELB5D/nqWudaq6vjZ6YdrMadu1V2rrrKWRyQq+Zr7fVnM2VtL1dHr9JE4kypLZQW9Hz1ntD58Dd9ymlIK9R2r64VUAplS2jFffp+Y4dwPqBv1c0ktNACH7S7a2oFnzWiperh3ZF7V1a1qhw6gVmnCGlhjb4IgTubEqYQAEAACQAD8C4DXR2Rw8Ll1OiTEYxT++jw9k5inKJz1dbp+9uDxd5s/5PziRsCBZsQAAAAASUVORK5CYII="
  },
  {
   "id": "Microsoft.VisualStudio.Community",
   "name": "Visual Studio 2026",
   "cat": "Development",
   "desc": "Visual Studio 2026 is an integrated development environment (IDE) for building, debugging, and deploying applications.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACaklEQVR42u2az08TQRTHv7O0iHUNuqkGAlqtrfGgFQOBkohRGuP/4NlEDx78F/Ckf4IJV44evFqMTTC0pkoqMaaF/ggBK5ZYUau0snQ8Kczudotm3d1p5t3mzc7mfea9mfdmdglM5Naj6xQukOnbcdKqj7jZ8P2AEB4MNwOReDNea6sEzkXibfa1XuDeA4TH2deFkAAQAAJAADgmnn8dePfGFC4Gxhndgyf3UPj4znTc0UN+PLw5A0J2y7DVT0Xcf3zHXg/ML8V1umg41nbcWGiSMR4AkktP7Q+hxZUUvje+MbqR4BVIUpc5QHiSaTebO3iZf24/gNpUkS4kGJ3c04vzgyMtxwwopzCoBBnd27VX+Lr12ZlF/LdhFA3p+5IG77ANoFTJYn1zldENBcbR4z1ocPQjGA1dY3Q/ftaQWUk6u40ml2eZttdzAJdOX9Y9F+6/AEU+zujS+QTUnW1nAVLLs6CUtg0Vo9DSwjsCUK1tIPfhDaM7NzCEXp+ym2wkD4aDE8wzlS/v2+YM2zKxdjFLRMLomat/2pFAFL5uue0G4BjAQnEODbWu2e9jTPLaKxTUkvCxDKCh1rFQnGN0AX8YfUdOwNctI3JyjOnLlRdRrVXcVcwZzWg0FMNwcAKeLq9lpYNlxZxWsuUMqrUNKPIxpmzQznRDreN16YX7ymlKKVL5Z4zOf7gPZ/sj+vWyveXO88B+QsOqxftfANY311Cq5ExzRraccfeJbN7EC0ZZ23UA6UICalNtET5xiJs5cSshAASAABAAlgKYfUQGB59bOyOEePTCb5s7ZxHz5IW9tnbWzx48/m7zCxG84XIu+56WAAAAAElFTkSuQmCC"
  },
  {
   "id": "Microsoft.VisualStudioCode",
   "name": "VS Code",
   "cat": "Development",
   "desc": "Visual Studio Code is a free, open-source code editor with support for multiple programming languages.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACXklEQVR42u2aT08TQRjGn9mtWLEWolLlUoTUVlrExIPxXwIJ+A08+AG86cGzJy7yGbxw8eY3EDDENDEePNDSlhYV0yIlsbEYV0k3LMt6MCrv/iuxuLvTzNz67Ezy/maemfed7jK4tNmZSQMBaI9nXjGnZyzIgR8GhPEQuBuIxFvw5lglcN4k3mbfvArcrwDjcfYtFhIAAkAACADfWuhfB9699wQXUzeJ9mzuIeqbJddxp6IDePDoORj7W4Y1Pq9j7ul9b1egkH9h0cbG77Qdl7k8RYIHgEJu3nsLfXj3Bq3Wd6KNZiYhSXIbAAq5v6+jVHjpPYCu76FcXCLaid4+jCSuOY4ZiA0jdm6EaB/X32Jn56s/m7iQn7eZ4WnH/nYW68Q+HQNs1ctoftkgWvLSLfT09Npe/tJjU0RR1R94v/ba32O0uLJAj7XQcaRGb1v6xYfGEe2LEa1cXIKuaz4D5BdhGLSgzdhYxdY++QX/E5miNLBRzRHtwvBVnIyc/vNblkNIpSdIn+3tzbY5w7NMbM4JjEnIHPB7InkD4XDkSDfvkQJUVrPQNNVko2nHsx8wLHvHVwBNU1FZzRLt/GASZ87GEQ5HkEheJ89q1RyUb41gFXNFh5yQSk9Alo/9F/t0VMyZW626DEVpIBqNERuZZ1rTVKyVs8Erpw3DQGllkWj9/YOID12x7Jfd3VYw7wOHsYad1QID0Gx+wla94pozatXlYN/I7O4Jblk7cAC/6ps9T+wj/pkTAAJAAAgAASC5vUQGB69bu8NCPK7C75i7ZxPztAoHY+2ujz14/NzmJ6YL4IHAuF33AAAAAElFTkSuQmCC"
  },
  {
   "id": "VSCodium.VSCodium",
   "name": "VS Codium",
   "cat": "Development",
   "desc": "VSCodium is a community-driven, freely-licensed binary distribution of Microsoft's VS Code.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAFEUlEQVR42u1aa0xcRRT+7t374O6yLIQCLdIWkLaRhwsUJK2koha1WNZUEm1MbRONmhitMbHakCbgD6P+8ZEYlTQ+YtJEg1KpkrSKfUl91LbSBpHQ0ioEbHl24bK7d+/LH9Ddnb27FMLyWNJJ9sfcmcycb875zjlzZilM0ey1QzoWQTtfm0iFG6MWs+DTAUJFg+BTAaGjTfhgWWlEeaOj7fSDtRD1GqCi8fQNJnQLQJhWto7Dvq0W3J3FztkezFwtnL2CwbvbY0EBeLSQx85PRtHWq0QPgNR42hclaQqoftiMHftHoU0yrjidxWPFPOwrGVhjKDS3e1HTOO4bn1MT4kxApZ1HeTYHOkyW8vNFGT3DKqGRijweDA3UOizYv8uK8mwOyVYaAkuh0s6jOIOdHw3s22qBI58HAJzslPHa1yLcMnl0kqLj7cMufPCE1fftuTIBJZkMKu28YU0dwMi4Nj8kLlztP6lNa1l8uMMKnjGqouWijN+vyL7+ygSaEF5SdJzvUXCiU0b1NyI6r6nzo4GGcx7svt/s6xesYlDjsKC6QTTM/eiYGyUhTOPUJRnVDSKcbn3+3einLR680UQSriKPQ+kao6CtPQra+0jvo+nA64fGZy38rOJA/RkJ7/zgIr7t2hgTcu63rRLRv+rU0D+mYcED2YHfPITdrl/NQmCNXDjeIRP9YMIvGAAdwK9dfuFoClhuMy7ZP6ahZ8R/4tYYEmRpFoufXonHkZfjUbiKmd9UgjGRfSWMZXT1+3mwLJYGE7Dz7s1mJFpopMTReP5eIfJeiKaAuzJYDIoaLvWTri7vNnKJbQU8itIZZCaZILAUmi5IqD00jiFRJ9azCTSGJv2+EMB9awwdeQBvVsXiwRwOOoBX60X82O4FACRaaOQGAXiqlCSyI5/HwT8lqEGaMQXKSflNyjNDfkwLbnk256sAPJDD+b7fdwcbNpUIdJlDog6rQIUlspkj+RJxDSjaRP4zsZlfkM3ZXMj5qga0/6egd0TD4TYvuodVwtTcsg7Ro0+aD4UEs/8cZxqNpwVgSNSwYtK7pMTRPk9StJo15D+ftXjw5R8eXHf5TzgzyYS0BL+QlwdU3BgtySS1eOYfOfIAuvpVH4CMZSbYBAp5aQxpxwD21Is42WkUwBGUvLV2Kz4eBHJmaFzDoKgjwUxhxKVHjgOnAxIyEz1xQUlPJP3n2X+VkMLbBApV60kALZdkxPIU3qqKxZ1p/jNMtND47kUbju5JwDObhMgBOPKXl/Aiz94joCidCQIQWvV7KyxE4NIBPJTLoemleJ9zCFUufLo0JnIAro1qaAzIZwSWQtk6cvNAcgMAawL2bjFjSy5nEO6RfB42YWr3NV0yTztuv9/swsYsFsvjQmPeVsDj8oCK6y4da1JMqLTzBHHDNbes48qAij6nBqdLhyhN/BrOSpGvC2Ulm1C304pEy+wykEFRw8FzEo51yOi4qsz4HjyrwlZqPI0ahyXkJeVmTVaBuhNufPGLG14VWNDK3NoUEzZnc9hwO4ucVOamEdmrAi8cGCM82qIpLdqECVI/uSEGWcmmkHPea3bh81OexVmZc7p1NLZK2F7nxNEOr2FcUnR8dVoCFntpUdGAj4+7jZF8QI3oLWxOa6Pdw5rhsv53nwpES23UI+t4vM4Jh51HkpVGW6+C7y9IuPU+sGTfB6Z6REYUPLcujReaaNTCDZmXzhtZNGkhUNal9WePaPy7zf/2rdlISsxkIwAAAABJRU5ErkJggg=="
  },
  {
   "id": "Yarn.Yarn",
   "name": "Yarn",
   "cat": "Development",
   "desc": "Yarn is a fast, reliable, and secure dependency management tool for JavaScript projects.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAFLklEQVR42u1ae2xTZRT/3dvb19b1xR7dutFtbIO5ropjkwGGzUkCTEJAHoaISJTEaIwJGsEYSPyDIAYXg0YT/yAEQlgmMUrCXBRlyShTxsDSgStsbu0etoO2W7s+dvu4/uFrY7T3dmthXTx/3u/k+36/c75zvu+c7xKIItqGHxjMAenau4aINEbMZeBciBDJADwaETLZwN+PlUSSC5ls1r/fC0nvASIZrT9tCyWzUPGaSEiRWJWfjhUaJbRZUuTIxJCL+ACAUX8Aw2M+GK0uXDbboTfbMREMz40tJBPx8XKFBtt0akj/BswmY/4Amm4M4kSnBS5/4NER2FCajX01JZBxBH6/OH0BfNhqQnO39eFuIYokcKCuFJu1ObOynkLMx5F1WixTK3DoYjdCYSbxQUyRBBqe080a/GTZqlPj4/pyUCSReAIH6kpRuyiDk67dS+OVs51465wBQRbr1hVl4v1nliSWwIbS7Jgs/1HrbaxfokKuXIzPLvdicMwXVX9LuRrrF6sSQ0Am4mNfTQmrnocOoaHtDtYe12PY7cOmshy8WlkA0103Xvv6OgKh6Olzf20J0oRU/AnsXqZhzTZGqwu7v7qKNCGFb15ajlPbK0ESBBRiPr7YtBRalRQ3bW6WwBZgV4UmvgSEFIkt5eqoOn0OD95r6cLep4uxp6oAIoo3TSdPnoIhl491vW26XAh4ZPwIrMpPZ7V+y20bXly6EMsXKiPq8AhwSpUKMR/VGmX8CKzgMBlJEGDLgrbxCaSnCjgBW6lZED8CZVlSVp26ogyc+XUAdIQgZQB0Do1Cp5JxAlamksaPQK5MHHWcAXC8w4wncuTgEQ92Q2vvXSzJkEDCMcPksawZEwG2tHbu1h8Yp4M4+GwpeA/YR95ACJ9c6sEbKxZxzi5SIf/h1QOnr1vw7uoSRAqBMMMgTUihz+F5NAWNeyIYcWycDmIiGI66zSQCCkfry9HQ1sN6kE2+cseNQLQrgN1DIyNVyDqHKk2ECrUcl/rtmO2aMRO4aXNFHDum78HqwnROi1XmKWC0usAA+P7OCN781oDNp37GMX1vTGvGTEAfwWrmUS+GXX7sfHIhp8UkAgpG6xh2Nnbgx54R7HkqH8e3VuDqoBO99qnxwdVTnHKa3mzHmD8w7TS2e2jkK1M5B5yXDkFE8fB6dSGW5sjR5/DgZKcFDh+NLIlwSqXWbnHEzwMTwTCabgxO+16gTMEtmwthhpm0OB1xnrWLs/DpxsdRnC7B4Ysm7PuuC2qZCKe2V045HxoNA5yDnXMaPdFpgdMXmHZz1KqkaLox9O+35m5b1ALny1/68MLpK1DLxGjcUYXntWooxP951uGlcfKaJf41scv/VwF+ZJ12yvc1xZn4vP13BMNhmJ1eiPk80KEw6FAYLn8QDh8Nq9uPFpMNd+6NY+Nj2Tizoyri4Xi41YTxKGl71l2Jg3Wl2KqberXuvuvGFYsTUhGFq0OjMAyPgiJJSEUUlGIBsqUiVOUpUFMYvRRtNAzi0E/diW2rUCSBo/XlqCvKjOuJeqFnBO+cN8bcmYj5KhEMM3j7vBFnjUNxA99oGJwR+Bn3hUJhBh9c+A0dA07sry2BQiyYEXCHl8bhVhNaTLZH0xttNlnR1n8Puyo02KbLnZJN2DpyjYYBnLxmiSlgE9peF/BIVGuUWKlZgDKVFLlSMRQpAjAMA6cvgCGXD11WF/T9drRbHJzz/P/vA3OeQLRHZCTBc+v8eKVMRi/8g3l+eCDZvDAZ6/z62SMZf7f5E+K2AwBSzNfWAAAAAElFTkSuQmCC"
  },
  {
   "id": "ZedIndustries.Zed",
   "name": "Zed",
   "cat": "Development",
   "desc": "Zed is a modern, high-performance code editor designed from the ground up for speed and collaboration.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADM0lEQVR42u1aX0gTcRz/3N02z53bdJqO2tRmMbWEfDEfLCKfIqkHe7CnQAh7EAR9iOjPrKcgLAxEeijoKYVEC6HHfFPpIRJik9TQtpUyMac3N91uPejWtV3jcnfbnfR9vfvB5/P5fj6/+/74HYE0Rbd8jEEBFRqvJ/72jFAycDFECDUAT0eEVBv4ZKwkVF6k2tRP7oLqO0CoUf0UC6m5NGJeMjEUBjptaDltQp6WkB3UrCeE5ptzWA1EpCEw0GlDa1Mh1jai8K1GZQOeryNgMWvhsNJocOjx7kNAGgIXG4z4uRnF8fbPYEOcLOCNegpveu2wmLWYdLF4/2lTugzQOhLrwahs4BmaxMjdo2isYTDlYnHZOY/QNqeOEDM0iVGnHU0nCzDlYnHJOY+NLU7aEAtVbTmNJzessB3SZUTAkE+ixKTB5J7y/wI+IwKPO6w4W1cgSReSwV+/UAIjQ6Lv9Yp8BCzm3aVFrTOi/cq3zRjPNsnK91wpRUWpThQBMheeH8vA8zklIDX4jCwkVMcO5+FWWxlorbAu1eU0asvpfQdWdgK3r1rQdq5IdGB1GgKjTjs8/h109C/lngBD7yp/7dEivvjCiW3yeXcFrCXalMCSJIHzpwyY9YSU0YF4uT0hzCxsJT5SCfC9C3/YhsjWNCq22vsWodEQ2AhyMOSTeHu/KjEeCAU2pjQCm3uzkhD4YDiGwgIKkUgs8Z4iDzQMTWLknv33YLZnmxOVNL6/qsOLngrlWoiv/JwvjK5BD4qNFIqNFI4Ua3N3IhOqaXcQXv8OOC6WAj7+TZh+6khZFwxzyiDA37eTlV9a2RZcw4Y5PBxeVgaBdJ4PBOU7dkoa4vg+fyY+VWYZfEYElABetIXuvPQhwHKCngeAxhoGy8N1+wbh9e/IS4B/sOCD969HMp4ov/4Io/uZNzshznVgM8oA3/PTbmWAF90BfR6J8QdVWVHeqKdQyFCiP3iiCDTXGxKBrSzTYarfIZuiZgMFE0NhaGJNOgKTLhbubyFU22hYzFpZLbG1zWFoYg1dgx78vx9QBYF0l8hQwXXrwbilVGMX4pgPRgfU1gU+1oP1s4caf7f5Bf6HiqQbGqE1AAAAAElFTkSuQmCC"
  },
  {
   "id": "Adobe.Acrobat.Reader.64-bit",
   "name": "Adobe Acrobat Reader",
   "cat": "Document",
   "desc": "Adobe Acrobat Reader is a free PDF viewer with essential features for viewing, printing, and annotating PDF documents.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEGElEQVR42u2afUxVZRzHP+eNey9wQQsUjK0SdCyaCILZe7NljUlFQpBIs8wsJV/KP/qjrdqsTVbYRo0cveAqK2U0Q4VgMVrlVAhzaEDc/ikNU8bLvbd7L4dz7umPky+TxXAL5GE+/5zXPft+nu/vPM85v9+RGKP1JaVYTIEWd8oj/dc1aSoLHw+IJILwsUBk0cRfrlVG8CaLNvqXuyC8A5KIoz8qhERu6kR0GpGbQ8TS+zBO/kKo+lMwDHEc0O69G9fap9GbW3Ctf5bo7dvECqGInAcJVlSi1x1Er6vHkZ+HnJggDoCSmIB56jQAlt8PsoyakS4OgGUYSKpidx4fZ29nzhQHIHzmL+SE2XbnyXNtqGBQHACzsxslNRVUBTXtFhvqz15xAEYOH0Vbko16axpSVCQAxq89AjnQ40GePYuInIfs49//wOofEGslHt5fj+uZ1fboH2kV71VCrzsAmmaH1HffiwegLsq0dwwDvUVAAEfew//2LqPcdKNYAPKcRLQ7ltih1NBE1BuvgqKIA+AozAdZxvJ68W/aijUwiOv5tYIAKArOogJ7Jtp3ACsUwv/SyzhLVqJmZ019gIgH7keek2gDfL7HXoXPnsO3YTPuireRk26Y2h80zvNzf+tPGB0nLpw32toJlJUT89nHeAuKsQIB5KQk5Pg4pNgY+6ZgEPN0L6bHA4Y5+QDqwgVot2XbWiqrLn50u91o2YtQ5t6MFBvLjB+bsbw+jOMdWH19hAeHwLKQYmJwzk9BTZ3P8L79BMrKsQaHJg/AtXG9/erQ1U24r4/IrZvR7rkLKdLFSGs7xrGf8a16CjUzA9eWUoa/rEH/pmm0iyUriXrzdZR5KXgLiicnK6GmLyC2rgYkCSsUwjh8FL2hCb25hXDvmdH3Z6QTXV6G6fEQKK/A7Oy65DlaivujnVi6Tn9y2sQ6IEW6cKzIw7luDUgSIz8cwvfcRqyhsa03jh1ncNlynKueIObDSsL9/YwcOmI7UJhvryH1jROXF5Kio3CuWY2zqAArFEJJSQbDYHBZLmaP5wrnQRk1cyHa4izkpCTAwjzZyfDeWixd/58dkCQcBY/h2rQB/auv8RY9SUztF/aD+/4HVy4eIBzGaGvHaGuf2GlUmhFL9DtvQSiEN6+Q8NlzRL+7A3lWPGZXN8EdFVM3sSVffx3u3bsIVX9yYYFyPL4CxyPLsQJBfKUvjsturlZu1F31HnrjtwzvrbWTV4uzcO+uRtI0fKVb0OsOMqVzo2p21kXxd96Oe1cVkqbx9yuvXVXx4w4hs+MEUdu3ITkcOB7NxfL78a17Ab2hEURIr0uRLpwlxSjzkjF7fiO0pwZrYBCu1Qeu1QeQxyoiI0C5dXpUKUV04bzm6eGAaC5cqnV6/ewh4u82/wCi8JGuBXT2iQAAAABJRU5ErkJggg=="
  },
  {
   "id": "Foxit.FoxitReader",
   "name": "Foxit PDF Reader",
   "cat": "Document",
   "desc": "Foxit PDF Reader is a free PDF viewer with a familiar ribbon-style interface.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAzUlEQVR42mNkwANKV637zzAIQHdYECMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALNQwJMTFiMFOUJ0nPsTv3GDacvzgaA6NJCBeYe/gYw80XL0djYNQDIzYPJNta4ZVv3LSV4evPX6MxMJqERovRUQ+MemDUA6MeGPUAw+jI3GgSGvXAqAdGPTDqgYHyAL5JZIYhMN06PJLQUIwFmJuHTyYeSrGA7NbhtdhjKC63AQCiy0GsVX0nBwAAAABJRU5ErkJggg=="
  },
  {
   "id": "Joplin.Joplin",
   "name": "Joplin",
   "cat": "Document",
   "desc": "Joplin is an open-source note-taking and to-do application with synchronization capabilities.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACxklEQVR42u1aTWgTURD+NrtJY5LGVJsfFa1oS0X0UFEvpZFiD1HoRXtQ8OhBECstKFQUSg4eFPHmQURBUUlF8KReVPTQ1lZEqIbUpmqLScTWZhOzyW42u+upaJtNTJPa7IuZ47wfvu/N7OzMvEchj9h6xhRoQNirO6lcY5SWgRdChCIBeD4iOtLAL8aqA+GiI+30F1uBeAtQJJ5+lguRLMy/3NxRyyDQvw0UVdj8bl8Id15HtWMBhqYKBj8/v+pCyyliRkE0KUFPU7DU5D4rIaMgJcrgBFm7UehUez28na4s/fPxBI7cmIIoKdqOQq8mOFX90CeuaPCVk0pUCfzPBBSlmkosjzitDFq3mLGhTg+rkUYkJsIf4TH8OaltAi0bV+Gcx4H2Zgto3cJUIMSK2OEd1y6Bnv129Hkc0BeRw5SdQG+HHRcOOkv/iMsRhfZuNuH8ASeIDaN9HkfONDmVljE9l4YkK9p0oToTDXeTJUuflhSceRjG/VEWoqTAXKNDW6NZewR2N5igUzn9ay9ncXv4dzXFCTKefvipPReqNaovGQvxZPyJc/m21UiT8RH7I4Kq/uge25Lq37IRCM4ICLOiamg9ua8+b4dCTXhRXlkCigLcHJxTHfN2unDp0DqYDAu31dMUejvsqmsmZtJY8c6c1Uhj6Gwj1tv0quPf4hk8ehfD5KyAejODrl02bLUbsuZxgozm/kBRxXxJqUScl9A9EILveENWAgcALiuDE+61f93n3mi0JPAl1QPPAgmcHggXHQYjMREXn3wvb0V2dySKY7emEeelJa37wUnouj4FNiWVv6R8/D6O1stB+N6wKCT9efExAfeVIPwRHtBae33TGgMOt6xGW5MZ211GOK0M4ryEr1ERg5NJPHjLYuRLsno/UFltlXyXyCDgurUyGlskWmEec+W0Fkmywp9YK+uxB4nPbX4Bns0E+JQFufoAAAAASUVORK5CYII="
  },
  {
   "id": "Microsoft.Office",
   "name": "Microsoft Office (365 Apps)",
   "cat": "Document",
   "desc": "Microsoft 365 Apps (Word, Excel, PowerPoint, Outlook...). Installs through the Office Deployment Tool; a Microsoft 365 licence/sign-in is needed to activate.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADQUlEQVR42u1aW0hTcRj/nbP71eZoOs11MzQjk8QYFRKh2c18MOihy1MF1YMkgZT0Zg9CD4XQReipfAhKUiqJQiIyA+mmGMtQ8mC4SR7bjtvZ3HZODxJU5yyPbpy5sf/jt//38f2++3f+AzInuYeQculLvZ1PhnJFDyeJuAAkS/HFACGWs+JSgJCponws3chUT2IyVawfS8f08UAqWF9M1/TKgQyAJBxlIoWpC4pgrKiBrsQJtX0tFCYLCI0O3KwXUYZGcPQT2OF+MP1PwLFMYmeheJJYnV+IlScuw7C1CiAWHq+4gA8zT++AfnANfCQcV1eOO4SMzgNwtPbAUF4tSXkAIPVmWA+fR0FLF5RWe/JyQL+lEnmNt0BqDUvi1xaWIb+5A6TOKH8OKEwW2BtvA6RC8Fvw63vQnW1gXQPgWAZKax6MFTXIrm+AwmT5667GUQzbyStwtzXI6wFL3VkoDFkCOvOmG1RzHWYHniHK0OAjYYQ945h53A6qaR8itFvAY66sh3rVBhkBECSyqo8JyJGfU/DcvABwUVG28BQFT3tTDHnH5QOgXV8qan1f731w7Ox/ef3vXiDsGRfm0+ad8gHQrCsVpQeG+xZm5nmwn98KZTqKQajU8gBQmq3iIeIel8Q/5/4WozBkywOA1IuXPS4UkMTPx7hH6s3yAOAC4nFOavTSakCMe1zAJw+AiG9alK7KXS1t9MhdI0qPMrQ8AEJjg+KdedMOCeYnoCtxCmVSLvDhOXkABEcHEfV7hQ1p95EFxwJDeRVUOUJPBYZey9jIeA7e5x3C6rTChpwzV0XHCwBQ2QqQc7o1hrx78o4SM103wPmFSWfafgiOlkcwVuyZ3weUKqhsDlgOnoKjtQfK7FxhA3zVibmJEfn3AUPZLuRfuhvT4pJ6wsQIqIu1i15wErIP+D++xOT1c5Lrv7AYDGGi5Whc21ncCw3T1w2qaT/8H3ql9xGWAd3ZBqq5FpEf35O/Uv45zxi27YV+oxOq3zuxWgsu4EPUO43g2CDY4TfzO/ESmpZYCCV0qQ9RLoQoF2gg81klAyADQG4AUh7UsAyfmtIrhFLBC//qmH5JvJy9IKZbej50p9JfDTIn2ecXvxksQb1FnkwAAAAASUVORK5CYII="
  },
  {
   "id": "TheDocumentFoundation.LibreOffice",
   "name": "LibreOffice",
   "cat": "Document",
   "desc": "LibreOffice is a powerful and free office suite, compatible with other major office suites.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACK0lEQVR42u2aO0xTURjHf+daBlhMHLARStw0MWFwMLY1oiYYeYiFQUJixUGMLiyGlcFdaYmLloeKC4smRgQD9NYbxMBi4uAjxkVtgehAGLC0ufc63YRQbFrkmp56/us9N/l+53udnO8I8sg7tsemBLQcNsWfvolSNrwQECGD4flANNmM32qrhuTSZNv9rV6Q3gNCxt3PCSGZ5SlmcWNNCw9OPUUTxXFnrSx9C9cZ//KQ+n1HeX7uNRVaRc46y7a4nLjAbHLSHQBvVQ2a0Lj97hZpM13wfye8Z7hzPIZlW0x8fcLbn4scqw7mhoPQOFDlc88Dju5/HGQts1rw+nsfIsROjhPxDwPQFW9m7PQzAvsb5MiBrJWhx+hkOjnBgH+IlroOwnob8yuv5EliB2Im+YIB/xDNde27AvFPq5ADMZucJOIfpskXIqy38WbFkKeMZq0MV42LxFNTRAMjNPlCXNLP7xhiRwACsSueMJZmiAZGOFvbSncixOPPMRZ/zLkPYPP3zXvDTNOdaCeemuJu8BGNta30Ldzg0+p7eTqxE0566iWDgVE6DnbJEUKblTE36DE6mVvWiQZHt21wJX8WSpu/6J2/gkd4OLT3iBw5sN156b88jSoABaAAFIACUAAKQAEoAAWAHHejjq4d7i3qarEQVXoq3QdYWv+OZVvcrO93ZTdN2yS1/k3NB+QCyDdERoJxa3mUURm94NhcPo1MJi9strW8HnvI+NzmN3fu2JuXFGyDAAAAAElFTkSuQmCC"
  },
  {
   "id": "Cyanfish.NAPS2",
   "name": "NAPS2 (Scanner)",
   "cat": "Document",
   "desc": "NAPS2 is a document scanning application that simplifies the process of creating electronic documents.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABpklEQVR42mNkwAPWxAT/ZxgEIGTJWkZccoyD2eHEeIRxKDgcn0eYhprj0d3KxDDEAdNQC330WBjyMcA4FEMfIwmNemDUA6MeGPXAgAEWSjQbp2QyKNg7o4j9+/OHYVdZHsPX168w1Itp6zHYVtShiJ2ZNZXh4eH9gycGmFhYGLSCw4d2EpK1smPgk5Ebuh5gZGRk0AmNHNqZWNLIlEFYRW1ol0LaYdFDzwMvL1+As0U1tRnEdQ2GlgeurFrGwPAf0cDVCYtiYGBkHDoe+Pj4IcPj40fgfAEFJQYZM8uhlQeurl3B8O/vX0ReCIlgYGRmHjoe+PrqJcODA3vgfB4JKQYFO8ehVQpdX7+a4e+vn3C+ZkAoAzMb69DxwI+PHxju7NwK53MKCTMou3gMrXrg5paNDL++foXzxfUMh5YHfn/7ynBry/qh3R+4s2sbw4/374auB/7++sVwfcOaod0ju39wL8OXly+Grgf+//3LcG3NcobRkbnRUYlRD4x6YNQDox6gugfwTSIzDIHp1uGRhIZiLMDcPHwy8VCKBWS3Dq/FHkNxuQ0Awo+FWH5KwXYAAAAASUVORK5CYII="
  },
  {
   "id": "Obsidian.Obsidian",
   "name": "Obsidian",
   "cat": "Document",
   "desc": "Obsidian is a powerful note-taking and knowledge management application.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEbElEQVR42u1aW0wcVRj+ztzZCyyFQmG73ETKtRZLC0EssZq0pVFia0NNU16sNdGUNvHNEBuN+qBtjMaoKUlFEy8kPrVEmzTEaBQvESMqaWkbCJTFghbosvedmePDWnTY3emmZS9Deh7nnPnm/85//u/85/xDoNO6m69TpEF7ZTCHxOoj6Wx4PESIEQzXI8IYzfjltjIweGOMNvvLvWB4DxAjzn7EErpLIEZr7pDQfT4bB09aQYiBCBAG2NVlwq4uE0QTQUUTj/U1nDEIsDyw77gFzR2S5jknENgrOXB8GhMQzQSdJ6yoe0TQPPe7KaZGZDS0i2g7Zl5RAivmV0sOg84TVhRUsBF9Q/0BEALUbhcgWQimLsj4pT+QPh7IcbA4/H5mVONDAYrvPvGjoV2EZAlH8qPPm2Cv5NKDgCmL4NC7VmQXRocaOhuA303RckDSxMP+Vy0wZZHUEyjbzMOyJjoMVYHBPj/qdwuw5mjH2NYx2NNtST2B3CI2Zt/EsIz5aRVbH5ei9m9o5peWVVoSuPR9EGuLWeSXxR7DiykmkF0QG8I5qsBRx91SelNKoP9ND/zu6Pmga1aFLV//E9ZcJnUErLkMPAsUn77ghqpE9isyBcvrz/Da4hQSaHpCxME3rLg6ImOgxxdFYhl45lVdjJJ6PjUEBIlgS7uEdeUs2rpM+PZjH6ZHZe3slrC4dkXRxals4WG2keQTqN8tIiMz/OHNj4lw1HH44i2vZkzpJg6Tv8sI+qiuCm3rzEguAYaBJtskBNjxrAkTwzImhsNeoBQorOSgyBQ/nwlADsXGa9wj6Urtih8pq1sFPPla5C566rALlIalcWpERsD7HzTLAcX38WjcK6JqmxBxwHFelNHzjAuKnIRs9IH90XfW2ocFfPm2FzUPCdjxnAl5ZSws2QQBL8XsuIKRr0L4rNuNe7bw2HdcmwvZKzm0HMjA1x/6EkvAUcOhaGP010rvDyvK9kMZyCvRLonCDRw27RRx9Q8ZfS+6cfqIC0+9k7kURzdzp4THQH2bqJNWhOHmnLEtcdRyePq9TPgWKT5/2Q367yqbm1Iw2OdPPAG/R19RWA4IevXDKiufQcdLFlz+MYTfzgcBAGdPeiEHaeJPZN985EP5Vh4F90aqhhwCVAXgpVvjFG3kUN8mYuBU2PArP4WSI6N+N0XvURdmxiI3qOuTCigFsgvik8TWzgwszKg487onufuA9wZF79FF/D2pJTE2FIJkIciLU9PX2Bmsr+ai5lEJ34ndcyo+6FrUBOyv54KoelAAEydqwEPx56U7sP5OkznXXypOH3Fh4ZqKyz+EMD0qo3GvGPf7Y0Oh2wrcFb1WuTETJsGwBNWtAuxV8UM6LypIi3uh+Wl1KV3oPbYIs43AmsMgt5iFo4ZDXikLsszXlOK2lSchF1sAMDuuYHY8clbNNoKyBh4VTTzKG3kwLMFAjxfOCzLu1gdg8MboFZFhgHLr6qjQGNELN21ePTUyI3nh/7aurp89jPi7zT9Ar3X0EFLr5QAAAABJRU5ErkJggg=="
  },
  {
   "id": "KDE.Okular",
   "name": "Okular",
   "cat": "Document",
   "desc": "Okular is a versatile document viewer with advanced features.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAE6klEQVR42u2aW2xUVRSGv30uc+tFlGvB0oKISAWqiS2CARQQooBAiKIRiT4gEnkwPEAAExETFDHBxJCYoFFeSClEIIZwkUBCsWIV8YJpS4GCQqENpfQ2Z+Zctg8DtNPTlk5lhk7jfps5l/2vvf61/rX2PoJORuYXDZIeMP5+K010dE30ZOBdMUQkA/DODFGSDXxbrApJPpRkW/22Xkh6D4hkXH0XhZJ5aPF46dwRGpMf1OgfEAwMCPr5Be8Xh9hTYbnufX6YxoxhGiev2pRcsSmrdbDlPTZgSqbG/IejX+20AyorXeGTyV7SPIJ5IyL3N4YlRZdtlh82CNk9iEKyjQEeFbZM85HmiRbXVI/gYKXVJfAJNcBp83vteC9j+rmn//q0yc5yqwcGcSsPTMvSWJyju275tdpmfXEoMVloVZ6Hwtl+stOVmPBnpilsfsbrqiKvGZKlhwxMJwFpdFWeh2W5HvIzVA4uCLBkrI4qWrjdLoUk6EqE9+lteG9LeOewQVWTjH8aTdUFrz7a4n6fFuHzrOEaDrCj1OrQA6vzvYzr716zTSVhjl+ySYiQNZqSj38Ku/7PHaDyxAC1wxw+PUvlzTFu3h+6YLHlVDixSry91OS3mmiyNoQlK46GKCw3233m5Ud0F+8r6x3ePRJCJrqUcCSsKTJur3ZNs+TF3UEKy812BaujceSiTX1Y3pta6FKDxLAktoQlhwwq6jpPH7WGG+jiHJ0Jg9V7Y8Ci0TopuqCg1OSXq3cOwI0lYepC0UYoAj571kdfn0iMARkpgpnZGivzPLx+U4i+/NPs0rNXmyTvHXeL1MCAYNMULyKe1Wh2usLOOX4GBKKnqWqSnLnedeXZU2ExM9viheHR004dqvHGYzpfdXExYvZAigcXeIDzN5yYJ1xTFKKm2R0Pq/O95PRVEtvQxCL7QrQE88pjbip5VPh8qo+AJu6+AVWNkm1/mZRfd6JydkZK95j7/QWLgjI3XR7qo7Buoufux0CtIVlbFFm1B3yCvEEqGyZ5GdFHoa9fcC0Yey5fVxzm6SEaQ1KFS/CO/WOz96wVHwrVGpL9lRb7z1soAl4aqXfLC7YjWXHUcAmfBBaO0tGUOLeU206bvDJK5+1cnZ1nzKjAtBzJuRsO5+oczt6QnK9zOFVtR+X/rc/52XwyzDenTRaN1jlRZXOg0uJApRVTVdrtbZX8DJWCWX4UASVXbBbtM2i2ZEzl+MV6hzm7gzgSl8jFNQv5NNg4yYtyk75PDlIpmO0n6w7NTUATfDTJy7LcSKAOTVdYP9HL4FSR2I2tteO9LBnr5n7Ihh1lJt9WWPxeYxO2I9vfw/sozMiOiNXAdvTkzHWHGbuasZwEGDDyfoUDCwK3O7Bbo6LOITNNwau2VKwNYYlfE1Fd2slqm3H9VdfzHxSH2PqHGX8Kna1z+K5ViqsPR1Ls9MJmJmxvYsOJMEErEqj3eVvAby81mbmrmbm7g8zbE6S8VQlyzZAc62ZH1i0KqQI+neJDSvjwRMilAwWz/DzVqkw2Hcj5uhHDilbe5Y97WDhK57V9QcpqnZ6zubs638PScS2K+vMVm/l7g+3ncYVucT+u+0Jt280fqzqmx38BHzcDTlXbUTXTD5dt+P98oJeeDyidHSKTBMetveOUMhm9cAtz7/BAsnmhNdbe9bFHMn5u8y8h2PmjQwAzcwAAAABJRU5ErkJggg=="
  },
  {
   "id": "ONLYOFFICE.DesktopEditors",
   "name": "ONLYOFFICE Desktop",
   "cat": "Document",
   "desc": "ONLYOFFICE Desktop is a comprehensive office suite for document editing and collaboration.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEQklEQVR42u1azUs6XRg9mn1bUYJUJqWGpbQtq00FlSmmFaZUBO3ctGoZBAX9A9Eqyq2Y6RhWFmFBRKDuWkQfWBATpQWGSB+SOu/KeN8+zF9oZe/vbGfunXPmPs+5z3NnaIiD9vZ2Cj8ADoeD9t412k8mnogQWjoQjyeEnm7kX3KlI81BT7e3/3IV0n4FaOn49l+F0F8B3whGKibl8/no7u5GTU0NAOD4+BgrKys4Ozv72TlQV1cHrVYLiUQCGu31Jn9wcACj0Qin0/lzBNBoNEgkEgwODkIkEiU05vT0FBaLBdvb24hEIt8jIDMzE62trRgYGACXy/3Uw71eLwiCgN1uRygU+hoBeXl5kEql0Gq1YLFYSQmDQCAAm80Gq9WKYDCYGgElJSVQKBTo6+tDfn5+Shzl4eEBGxsbMJvNuL6+Tp4AnU6Hnp4eMBgpMa1XCIfDMJvN0Ov1ydkHuFzul5EHAAaDAT6fn9wQillkY2NjSsnHrNblcoGiqOQnsUAggFqtRltbGzIyMpJCmqIouFwuGAwGHB4efo2NlpaWoq+vD3K5HNnZ2Z8i/vT0hJ2dHRgMBpAk+TU2KhAIoNVqEY1GYTKZ4Pf70dvbC6VSCSaTmdAcwWAQNpsNy8vLYLFY0Gg0AACTyYTT09PUCHivTIjF7P7+Prq6uqBWq8Fms9+cw+/3Y21tDRaLBTweL+58iZYbCQmYnp6GRCKJe8/JyQkWFxfhdDrR0tICmUyG6upqUBQFj8cDu92O3d1dNDU1QaPRQCgUxp1vb28Pk5OTyalGSZJEfX096PT3XVcoFGJiYgKXl5dYWlrC+Pg4Hh8fAQA5OTno6OjA/Pw8ysvLP3xeJBLB1dVVckOorKwMarUaUqk0oaQNhUI4Pz8HAFRWViY8JrYTe73e1CRxUVERVCoVVCoVCgsLk2Kjd3d32NzchNFohN/v/9pqdGhoCBwO51PEfT4fLBYL1tfXn8PtT5HB5/Mn/2QAj8eDTqeDVCqF2+3GwsICSJIEh8NBcXFxwv3A3NwcZmZmwGQyMTo6CrFYDJIkU1eNvmejHo8HBEFga2sLYrE4brkRs0i3242GhgYMDw//x40+syMnJGBqagrNzc1x77m4uIDJZILD4QCPx4NCoUBtbS0oinruiUmShEwmi7tXxGCz2TA7O5scG/X5fKAo6s0+N4aKigqMjY1hZGQEBEFAr9cjEAgAAFgsFhQKBZRKZUKJHw6HcXt7m9wQKi8vR39/Pzo7O5GVlfXh/dFoFD6fD3Q6HWw2O674GO7v72G320EQBG5ublJroz09PSgoKEiflvIlcnNzP6x9PsLV1RWsVuvXNvVvdU9tbW3QaDSoqqpKaEzMub71WOUzXduPPNh6CyKRCHK5/LkaPTo6wurq6s8/WsTf0+n/o4B4H5GRBp9bf0cIpeMqxDj/niROp1X4N9ff9bNHOv5u8w+DuAfGa3b4jwAAAABJRU5ErkJggg=="
  },
  {
   "id": "TrackerSoftware.PDF-XChangeEditor",
   "name": "PDF-XChange Editor",
   "cat": "Document",
   "desc": "A comprehensive Windows-based software suite and editor for creating, viewing, editing, annotating, and signing PDF files.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABkklEQVR42u2azUsCQRjGn1lktwWlk4IVHaxTZlARVNSpj38gguhQEXSOgv6O6FQYBJ2jW16iDnWoQ2Zl2c3UyC5rImyRS8F0MsRNDYKa2d73OO+wPL953vlgZxhqxML8NocAsbk1y6rlmMjCvwPCZBBeC0SRTXylVgWShyLb6Fe6IL0DTMbRt5UQARAAARDAn4Xrpx+YmRvE0HB71TznHMXiGwqFV2TST4iepXEdz4JzLgZA3Y2GMei6Cl1X4fc3on8ggLukgfDGMfL5FzlLKNDmxfLKODTNJaYDa6uHSNxkAQAeTwM6Q82Ymu6DrquffXw+D0bHOhDZi4vtgGkWcXqSxO5OzJbr7m2Vp4QSiUdbm9frpmX01wCCwSZbm2E8i7+Mut0aQl0tmJjsseUuYvdiAiwujdTtYxgmDvZvxXfgq0ilcgivH8Gy3sUH4BywrNJRIofzaAZXlw9iHyXKNzI6jRIAARCAswHozxwBEAABEMA/B6h1iQwJrludUUIyulDS7JxJLJML5Vqd9dhDxuc2H1wcixOvS7yyAAAAAElFTkSuQmCC"
  },
  {
   "id": "geeksoftwareGmbH.PDF24Creator",
   "name": "PDF24 Creator",
   "cat": "Document",
   "desc": "Free and easy-to-use online/desktop PDF tools that make you more productive",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABkElEQVR42u2azUsCQRjGnzF3kxYtOlgY5qEIioIgSiJvQdKt/gYvXbt3rKA/wnPHulYHoYiiDLpUpISEmrnaF+JHKEyXCnFzDYKa2d73OO+wPL953vlgZxhMYjsY5hAgFnZCrFmOiSz8OyBMBuFmIDbZxDdqtUHysMk2+o0uSO8Ak3H0DSVEAARAAATwZ2H/6QfGlwPwBYea5jnnqJWqqDyU8BzP424/gexJCpxzMQBabjSMQdFUKJoKZ38XvLODeLzSEV2PoJwryllC3cNuzGzMo81hF9OBo5Vd6NEUAKC90wH3lBdjS34omvrZR/O4MLA4itjmudgOvL5UkNyL4zJ8ash5Aj55Skg/SxvaOnqdtIz+GoB7os/QVroviL+Mqi4HevxejIQmDbnM4a2YANOrcy37FDMF3GxdiO/AV/F0nUN0LYJauSoBAAdqlfejRCyP9EEC2eOk2EeJ+o2MTqMEQAAEYG0A+jNHAARAAATwzwHMLpEhwXWrNUpIRhc+NFtnEsvkQr1Waz32kPG5zRtrjop2UI/8DQAAAABJRU5ErkJggg=="
  },
  {
   "id": "PDFgear.PDFgear",
   "name": "PDFgear",
   "cat": "Document",
   "desc": "PDFgear is a piece of full-featured PDF management software for Windows, macOS, and mobile, and it's completely free to use.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABmElEQVR42mNkwAMmpUX/ZxgEIG/WUkZccoyD2eHEeIRxKDgcn0eYhprj0d3KxDDEAdNQC330WBjyMcA4FEMfIwmNemDUA6MeGPXAgAEWSg1wjkth0LJ2wCn///9/ht8/vjN8+fCB4dXDewy3z55keHj5AsP///8HhwcIVjSMjAxsnFwMQpxcDEKSUgwaFjYML+7dZtg+awrDl/dvh2YSklBSZQgqqmJgZWcfnDGwaVIXw8OrlxgYGBgYOHn5GBR09BnswmMZ2Di54Gr4xcQZDJw9GU5v2zC4Y+D7508M148fZji6dgWGnLKRydBJQo+uXcYQ4xcRGy1G6eYBOS1dDLGPb14N/mKUk4eXQUHXgME6OAJD7u75M4PTA355ZQTVfHzziuHCnh2DPwawgZcP7jJsnzWZ4ffPH0PAA///M/z6+ZPh68f3DK8e3GO4c/YUw/1L5wZ3UwK5IhttjY56YNQDox4Y3h4YHZkb9cCoB0Y9MOqBEe4BfJPIDENgunV4JKGhGAswNw+fTDyUYgHZrcNrscdQXG4DAF+5ivfktegLAAAAAElFTkSuQmCC"
  },
  {
   "id": "PDFsam.PDFsam",
   "name": "PDFsam Basic",
   "cat": "Document",
   "desc": "PDFsam Basic is a free and open-source tool for splitting, merging, and rotating PDF files.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABj0lEQVR42u2av0tCURTHv1cahDu8Vg1srsZEgwqCJKqx6D8oqKDBwILaIoMimoPaopaoPWtQKTOzsVLbe5A9yMXXdpsK8aEGQd3zOme85/L4fu733B+8ewWaxEhkSEGDSFwkRaOc0Fn4d0AEBeHNQDzUxNdr9YB4eKiNfr0L5B0QFEffUUIMwAAMwAB/Fm0//UB0MYbRsfGGeaUUqtUqLOsVT6UiUqkkcjdZKKX0AGi50QgBKSWklAgEOjEcGcHjwz3i62sol19ollBXdw+2tnfg9Xr1dGB1ZRn52xwAwDDaEQqHMTe/ACnlVx+/vwMTk1M4OjzQ24FK5Q3niTPs7+06cv0Dg3RK6C6fd7T5fH5eRn8NoDcYdLSZ5rP+y6hhGAiF+zA9M+vIZa4u9QSIb2y27GOaJk5PjmnOgWKhgKVYFLZt619CSim82zYsy0KpVEQ6nUT2OqP3UaJ2I+PTKAMwAAO4G4D/zDEAAzAAA/xzgGaXyCBw3eqOEqLowqdm90xiSi7UanXXYw+Kz20+ANsViptFXIOIAAAAAElFTkSuQmCC"
  },
  {
   "id": "pbek.QOwnNotes",
   "name": "QOwnNotes",
   "cat": "Document",
   "desc": "QOwnNotes is a free open-source note-taking app with Nextcloud/ownCloud integration.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADQElEQVR42u1aS09TQRT+pvRdSmsRyptCeQiYqCW6kJDgQsRHSIjE18IEjSZq4o6NP8CFYYMLjSYGoyYSTRQx4ZGoJIJGjYJEAyhQKC2t5d2W0tIC15WRy0DbKOntJT3L786ZnG/OmXNmzlyCAHL97lUGESDXLt4kG30jkWx4KEQIHwwPRETAN+PX2ioAz0XAt9Vf6wXee4DwcfWpEIoSiBKIEogS4EyEmzmZRpWIQr0BGcl6bFMlQiaRgxACj3cBjvlpmG1GDIx8xa8pc2TVAZlEjvKSahRkG0AICTreaBlAa2cjnPOz3IeQRpWAmqpaFOqLQzIeALLTduBcVS1SE3XchpBELEV1+QWolBoWbp00ofNzC8YnTGCYFSRtT0fJnkPQpeb99ZpUgeMHz6OhqQ4ut4MbD+zfXY54tZaFjdmG8Ki5HkbLABZ9Hvj8ixizDaGx9RZ+jPayxirkcSjbV8lNCEnEUhQXlbIwhmHQ8vYxlleWqfEMw6Ct6yn8Sz4WXqQ3QBWrCT+BjOQciIRiavVnnVMb6ix4XBg0fWdnESJAVlp++AmkabMpzGI3BtUbt49QWKo2K/wEFDIlhTlCSIsO10xIc4VhD8gobGnJH1TPv+yjMKlEHn4Ci34vnZOFoqB6ohjxPxHfdAJuj5PC4hTqoHprawYAON1z4Scwbh+lsJQQKut6G9Y2aQo/gTHrIOV6XUpuQC/IpbHIzdxJ1Yefo9/CT8Dr86C7/x17MkEMKkpPghB6WkIIKkpPULWjb/gLXFyEEAC872mnCpc+vRBnjl5BZkoexCIJREIx0pP1OHX4EvJ1u9iFzTuPNx9fcHucjldrcfrIZShD2MCsLObzoLH1NqwTJnB6nJ6es+PesxvoN/aAYUJbC4t9BA3P6/7b+E27kXm8bjS9vg+NKgEFegMykvTQqLWQSeRUzFsnTHjYXA+A4UdnTqXUoKaqFrJV1bbj00t86H3Fj0u9wzWD5o4HrPAq23sMORlF/OlKGM396OpuY6XUygNnqctQRLdVurrbMWzuo66j0nUOhZy1VQILgydtd6KNrSiBiCMQ6BEZPHhu3RohxEcv/LF562xiPnlhta1b62cPPv5u8xvY5CKwKyBD8gAAAABJRU5ErkJggg=="
  },
  {
   "id": "Automattic.Simplenote",
   "name": "Simplenote",
   "cat": "Document",
   "desc": "Simplenote is an easy way to keep notes, lists, ideas and more.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEWUlEQVR42u1aa0xTZxh+zjktLS2ctkjLQEQQJLEOcKKIN5zNvCSLmSzBZDo3NhcvicE447JNjQbx1+ZtWaLzh0ZjQmeyxMyRuYGG6GRsBTNDuGRO6VZUKBRouZTeztkPwiZweji0p66H7P15vi/nvM/3PN97+b5DgMfy32tgEQXWeGkJEWyMiGbHhQAhpOA4HxBSas5P9JWExI2U2upPZEHyDBBSXP1JEpKyySLx0lgFibfWJWHDMh3mvqQESQA9Th8e2txoaBtAtaUPnQ5vdEooKSEGXx6Yj4xkZdA5DMPidmM/zl9/CuuzkeiREEkS+GxvJq/zY/NeW6qDudyIDzYlgySJ6ABgytfCmK4Srl+KwO7iFJzZlwmVgnwxAEgCSKC5t86qXE1ITqzI0eDs/vlQxJCRB7BvSyqyUrlXOVErD5m9V7LjcPT99MgCWLtYi20bkiCXcWvW4fSFJcH1BTpsLkqMDACVksLH29P+iTRcVmPpC3sflZWkQhsnEx/AtvUGzNKMSiQ3U8055+4DJ243hgeCVlPYvjFJXAByGYESk+HfzZqnQUwQGR3+qh3f1/eGBaJ4jR4xclI8AIUL6XGRRxsnw+srZ3HO9fpZHLnQjv1n/0Bz+1DILKzIocUrJZbnTA6Puzan4FZDH1xDgaByuvvAifRkJYryNDAt0eHleWrBIAoX0qi93y8OA1zJKVEjx7Ed6ZgqiVqfjeDKzS6UVrRh69EW3KzvBSOgeFkgMCEKApBqUHA+L1qkxaHSuRBaCfxuc+PwhXaUHm/FQ5ubd+5svUI8ALSKCjr2xupEnCzLAq0WHvparMN4t6INN+45Qvrm9MMowb/Eq/M0+Pq4ERsLEwSz4fUxKL9ohbnGzl2xsiKG0cFh/5Rz9Fo5KnZmwFxuxJuv6kGrp15BlgVOVdpw5zfnpDHXkF88AB3dwpuPebNj8ek7afjxTB7OHczGFpMe8TxyYFig/KIVzsHxDtu6POIBaLVOP57LKAJLF8Tjo7fTUPV5DnZsSoaM4tZX/6Afl6o6xz0TmkMEAahrcoWVWVVKCnuKU3DuYDbiYrnZuH6nBx4vM+1vCgLwc5NzEsWhlswVuzK495k7AEvbAADA3ueDpXVAPABeP4tvartF6dpW5WpQYIznHGt6NCobc40dAYFhSHA1evWHLvSLwMJYAuSyp90edPV6ce2WXfxy2jUUwGlzhygADDrufmLYw+DE5b8w8txeELUjq6pz4Due7CnUhke4C8BfW1yoa3JGtic+cflP1DeHF5XGtD7R3B4GEW/qfX4WH37xKOT2cdAdQLWlF/gvz0a9PgafnH+Mk5W2aekVGC0dgvUQL/Rgi2WBymo7Sg4148Y9B3x+/rAXYFicMnfg258cQDQeryfQMpjydSgw0sieEwuDTg6KItDp8OKXlgGYa+x4/MQN/H8/MMPuB0i+S2RI4Lp1ZtxSSpGFMZ9nBgNSY+F5X2fWzx5S/N3mb0/LgIMaoAdLAAAAAElFTkSuQmCC"
  },
  {
   "id": "SumatraPDF.SumatraPDF",
   "name": "Sumatra PDF",
   "cat": "Document",
   "desc": "Sumatra PDF is a lightweight and fast PDF viewer with minimalistic design.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADAklEQVR42u2azU8TQRTAf7ttaZdSoOWrUqoiKkiiiGLgYqLE6EHiAU8qRw9evHoz4ep/QIwXY2JMTIwnFY0xUSIS0SjhIwgWKLWFFgqln9uW1oNCLA1IIom7ZN9tZ14m7zfvvZk3OyOwhfQ87MyiALlx9YmwWZ+gZMO3AyKowfCtQES1Gb/RVhGVi6i22d/oBdV7QFDj7OeFkAagAWgAGsB/E/1ODmYyWqivbcdZ3Yy1xImxwAxZkJMR5FSUWHyJ4LKbYGgGn3+UUNinHIC91Sc523YTk9GS11coWSmUrFiLa3BUHQVgZOI5fYP3lAFQYavjwulbiKJenSF06tiVHOPTaZn+L/dx//hEPBHCYDBhLa7BWX2Cw7VnMEs25QCIon49LNbk08hjRid6179X5RS+wBi+wBiDQ4+or2tHMpYoA0AyleSFTiS6sKl+JrvK2OQr5SyjmUw6r+1o/UUkU6k6ciCeCBGNB3PiurLsENcu9eCZ+8pcYIzAkotA8DvJZFSZSTz87RmtTV05bTqdgX2OFvY5WgDIZrMsLk/jcr9ndPIlcjKyIwC6jstHuv91kPmFcSxFVZSV7t/84CEIFEpWHPZjNB48z9LKLKGwVxkAANOeARaWXJglGxZzxWZ/bH57p4BaZxtTng8k5BVlAACEwl7Gp94wMvGCwOIk0djC+k4sCLnrhSjoAAG397NyaqE1ScgruGb7cc32r9dIrU1dNNSdy9Ert9aqoxpNyGHefbxLejWZtwkqAqCjvRvnnuNbxr1eX4Ao6nLaorFFZSyj9ooGHFW3CUf8TLr78PlHCS7PEJdX0OuNlJXu/1UvCbkAnrkhZZ0HLEWVNDd20tzY+VfdcMTPuOu1MgBSqQQ6o2Hb+sGQm963d/Jy4r8BPHh6HXtFA/byBsptBygusmOWbBQYJARBJJVOEI0FWVyeZsozwPTsAJnsqnJKiUwmjXd+GO/8sHao1wA0AA1AA1AZwFaXyKjgunV3hJAavbBm8+5JYjV54U9bd9djDzU+t/kJiToW/qLpoDcAAAAASUVORK5CYII="
  },
  {
   "id": "Xournal++.Xournal++",
   "name": "Xournal++",
   "cat": "Document",
   "desc": "Xournal++ is an open-source handwriting notetaking software with PDF annotation capabilities.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAC+ElEQVR42u2aXUhTYRjH/+85mzPMTBS1MrOmmy77MNd9EHWhoZGZIhVd1MWkLtSLroLoLghFKoeIGVKkYEVFRWBUamXhF5ZmoZjNIaLp2NSNfZ0uom3vjpui0DlHzrOr9/8+7/b83o/zPGfnEISxkod5HERgzYXPSag+IubAVwJCpBB4OBBGasEHx8pA4sZIbfaDV0HyK0CkOPu8LSQDyAAygAwgmClWOzBSEYnrh28hISrJp3k4D668qcSYZWTJMepYDa4dugGG+OdtenEKl9suwu62/98VcLgdMPZUg+P8aYQlLMr0FVAySp6/ko1Amb6CCp4Dh7qemlUHv+YtNDwziBcjTygteVMKinSneb7FurPYGp1Maa9Gn2FwekDYM9Ay1ASzzURpx9JPQBOX6Wtr43TITSugfCbnzXjw9a7wh9jlcaK2uwoezuOvTwiBIaccKlYFFauCQV8OQvy3Hl7OC2N3NZwe55oB2KxizdW1fsmcYxYso0BmfJZP2xgRjQ3KKOxNzMa+xBzK/+mPVrT/ei3sVSjYHg0340DSQaRuVvu0o+o8np/JOo7Wb/fFlwc8Xjdqu6vg8roC7lf/foJ93F63OBOZyTqO1qHQs/v4ewt+WkbFnYm7zB1Ubgi0jxMd4i4lCAjOZ1+irjiBdiFMnygAjuzKw56E/SH7M+J38/KBaAASo7agNOscpdmcVtic1mUzsuAAhBAY9OVQKSIp/U5fLRr6bi9bEwkOkJt2HNo4HaV9mGhHl7kTn8zv0Wl6y6tK8zUnxQGwLXo7inVnKM3imENjv9HXbuw3Ytb+m/IpzCxFSkyqsAAMYWDQV0DJRlB6fd9NzDttvvaiawF1vTV0CcAoUKavBMsohAMo0J6COjad0t6Nt6F38jPPd2CqF21jLyltR8xOFGaUCAOw1I/P2mfQNFAfcsy9Lw2YWpiktHxtEW8S5H/mZAAZQAaQAWSAFQOEe4gMCTxuXR9bSIqr8C/m9XOIpbQKgbGur5c9pPi6zR8Rp/wA9Oi+DQAAAABJRU5ErkJggg=="
  },
  {
   "id": "DigitalScholar.Zotero",
   "name": "Zotero",
   "cat": "Document",
   "desc": "Zotero is a free, easy-to-use tool to help you collect, organize, cite, and share your research materials.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACwklEQVR42u1abUhTURh+7t2d2206U1c6v+aWlREIRUmSEEFE0B//FEEUQRSIP6xBGhMbzGyJKDIKwgilKEYR+CeCggqMgiH9CenTNd38TLNZ6j7c1g8JPLslrQ96r+79+Vzuvc/zvu8573nPORyWsN5NZTEQsG2vXNzPnnGUif+KEE4OxJcSwsuNfDxXHjI3Xm7ej4+C7CPAydH7khSSswmJvqCtKMf6jvZ/Qmb02g0MtV5aWRFYeSkUDQQQ9A790U+VukzwoshgsUgE/sc99GchdVEhSm53QZGqYXBfiwNjnTdppxAvijA5miXk/U+eYqzrFv0xUNhwBmKxicFCw6PwWGxALEZbgO5gJbIq97N5Hwqhv6YO85/9tGchcWMxCs6aJbj3Yjtm+17TnkYVmlUwtV0Ar1Yx+NT9h/jovEu8DnAcDE3noDYaGDjgGcSA1U6/kGUfPYSMvbvj6kgQ7tMWRL7O0BagKd2MPHO1BB+0NWPuzTvaSwkhXQtTaxM4pZLBJ+50Y7L7HvG1EM/D2GJDSp6egefe9sNrb6O/mNOfPAZtRTmDRWZm4TZbEA0EaQtIK9sKffUJCT5Q34iA20N7Oa3MyoSxpRGcgv3k+HUnph48ot0PcIqFvFeu0TH4zMs++BLssP6LgNyaKqTt2M5g8/5puM31iIXDtAWk79qJnONH4rqeKDy1VoSGRmi3lCk52SiyWwGO3XMd6eiCv+cZ7Z6YEwQYW89DWJ3O4F9cLzBy+Sr9pj6/7hRSt5QyWHjyEz7UNiAWidIWkLFvD9YePhDXlC/kfXh8gva2ispQAIPNIsGHHVcw/dwF0nujvFqFEmcnxA3rJM+CvuHf7msX2/sqc0JVW0jU+z8iDwCq/Ny/41GlkNxaRPJ8IBmBBAQsdYgMGRy3Lo9BLMcofOe8fKZROUVhMdflddlDjtdtvgGx2+fu89DHYQAAAABJRU5ErkJggg=="
  },
  {
   "id": "Blizzard.BattleNet",
   "name": "Battle.net",
   "cat": "Games",
   "desc": "Battle.net is a launcher for games created and developed by Activision Blizzard",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACCklEQVR42u2aT2gTQRSHv03bzWYpigUraUMlKAiFFHswoB70YPxT9FREonj2IJ49ikfPguChHkUR7cGCCB68eCiCoCVobWpSTVtspGkTd7vZpMST4jZtKvTgvDDv+N6yvG9+780MM2PQwm7fudZAAbt1876xVcxQOfF/ATEkJN4KJCQt+Y25hhBuIWmjv1EF8QoYEke/qYQ0gAbQABrgv1nnTn9w4exVhoeObxlfX69T9T1Wy8t8XyownX3P9MwHoKEGwHbW0dGJHenGjnQT3TfA4cQxCgs5Hj27h+tWZJZQrC/O+TNX1FXg4ZO7ZHMZACzLJjGY5NypS4Hd+6GDQ1iWjee5aivgeS5v373ma2E2uIcxQuze1SN7Flpbc9Rv4nA4QmIwyUDsQMA/v5inXCmpCXD54o2W8ZXVH4xPjMlcyHy/yotXj1kuFWUCmGaY9Oh1UidHZUyjpmkR64szkkrTs6f3zzdHkyny3z4zMzultgK+7/El/5HxiQdNsSPDJ+SU0PziHLVaNeDr3dsvrQeCB2sRy5YD0B/dT1eXGfD9dCrqL2SmaRGLxhk5nW6K5eY+yVzIAOr1Gm8mX6qvwGbmOGWePh+jtFKUANCgVvNx3ApLxQWyuQxTmUmqvqdP5vSphAbQABpAA+wcoNUlMgKuW9ujhCSq8Dvn9mliSSr8nWt7PfaQ+NzmFz61tJpn3BUyAAAAAElFTkSuQmCC"
  },
  {
   "id": "Cemu.Cemu",
   "name": "Cemu",
   "cat": "Games",
   "desc": "Cemu is a highly experimental software to emulate Wii U applications on PC.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACeElEQVR42u2aS2sTURiG37llcmnS1E6UJtPGEkJq2qgtBStYvFBBzUIqFvwNomsXVXDpWsS/4EpKEXQhiouKF/BKicXaou2kgZDm0jFNMpNJXSlNpw2VRmdOmG/5DufwPuc7lzkXCg3i4tS9DZggpsevUTt9o8xsfDcgFAnGG4HQpJnf6pUG4UGT1vpbs0B8BigSW1/XhSwAC8ACsAAMC7bZFdpZDicCYcSEAEJeH9p5B5ycDWpNQ6FSgiTn8GU1hdepRUhyzjzrAE1RuBQewnh4EC6O31WZu++f4fnSnPEZcLI2TI7E0S/4/6qcg+WM70IMTePGsXM68xWtikcLnzAjzSNVLICiKPgcbhz2iTjfOwDR3WGOMRDvjeGIr7tOk5Uybr2cxvdCpk5flrNYlrN4vPgZY8Eo1JpmLABHM7gcGdbp9z++0JnfHBsAnv5IGD+N9gt+eGz2Ok2Sc3i1skDGOjAgBHTah/QSOQvZPrtLpyV/5skBcHE2nVaqquQAFFXln8zt/w0gWy7qtECblxyA2UxSpw3u7yEHILG6gjWlXKeJ7g4c94fIAFA0DQ+/vtPpV4+ewsF2AY3OM8eCUZzsjuwZgOm7cuH2Xir4lk8j2unHAafnj8YzLE739IFnWKwpZZSqKjiaQVebF6NiGNeHzuBsMIrZjIT5XNrYfyGtVsOdN09wcySOQ51ddRATkWFMbPOrYbodWVGtYHJmCg/m3mJ9m6l1p2jGmtH0gy0Hy2FUDCMmiAh5ffDY7HByPNSahnxlHUk5h4QZd2TWpt4CsAAsAAuATIBGl8gg4Lq1NboQiVn47bl1BjFJWdjstbUee5D43OYXhELUGrXNo2IAAAAASUVORK5CYII="
  },
  {
   "id": "Overwolf.CurseForge",
   "name": "CurseForge",
   "cat": "Games",
   "desc": "CurseForge is a desktop application for managing mods and modpacks across multiple games, powered by Overwolf.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACvUlEQVR42u2aTWgTQRTH/7O7STZpNKkkBBRielGbHNRa2gp+oeInXoqgtCoe4kkRKYIoCtqboAcVL1bFS1EoClJ7EIUgtAGDRKhW02Bpq01RGmiLxTab2V0P0ahts01xs90t+467w87/N+/Ne4+dIVCw8XCNDB2Y626MFHpH9Cy8GBBiBOFKIIzRxE/XysDgxhht9ad7wfAeIEZc/RkhZAKYACaACbBgxhUzyFK3F4zbq9qk4tAn0PdR7QDEL0nwDWdB7E5VJs12tmsLIKX6MNlyCY5T1wCG/f/q6faAq6xRHCOLFGIyrm4l5g+ehnV3oyaxnXl2D5mnd9TxQN4TE6MlFy5nJpFpb4HwvFW9ENLCpG+fkY29gPDqCeTxtLp7IL+Ze+PIPL79K54cIEvKwfj8YH1+ELdnnool0O5O0O4u0MQbSCNDpdvEeYD+Hoj9PbMXFO8KWDbuh3VXA4jNrvgd2vMaU61XIY2k9NdOsyvXoOzC/YLZin6I4ceNM4Ak6rMSi4MJ0OTbgu+Flw9VE1+yVkIphIjFpu9eiA0EwVaECrclW+v1C0DsTtjDV5SzRrAG1j1H9QdAnG44mm6B8fnnruj1J2HdcUg/AGwgiLKLD8AGgkXSEvCHm8AfOw9i5Rc2jVqqd8J+onlG2pTHRiAOJiClhyGPpUHKvbBs2A7i8syowBOXGwEqlL6QzQqw6UBevJTqgxDtAI1HIKWHcxOEamHbdxzsqqrZQ8DnB1dZDfouqj0A4R3gVldB+jqAqbabORFyzqGMZzn4I+fAhermXoT12xYGgAvWQujqwNSj6wDN/nm+bgvs4eY5W4r8+LWbAcIAsqQtgDjwEdl45F+vLF0GtiIEIdI2zyzmgvx91Py1aAKYACaACaAxgNIhMgxw3Lo4QsiIXvitefFsYiN54W+ti+uyhxGv2/wEMnbtzcXAv7QAAAAASUVORK5CYII="
  },
  {
   "id": "ElectronicArts.EADesktop",
   "name": "EA App",
   "cat": "Games",
   "desc": "EA App is a platform for accessing and playing Electronic Arts games.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAC7ElEQVR42u2aTyh0URjGf3cMM0V3TJFJ2dhcWampkYhmhwU7JHtlYSE2iiQbC0RJGiVlYyOxULITlq4okqYUNQspCmNi3m93+8Z8uC7zcaf71Nmc857O87zvc/50uwrvQ/gdUD478FuIf8hXsQnxN3m7bEg+hasLm8Nlw+ynVMH2FVBsmn2ybg84AhwBjgBHgCPAEtxfmVxUVISqqqbjY7EYDw8PqKrK3d3dt74pPt1UVZXLy0sxi6urKyksLBRA1tfXpaWlRayu/apZmzg7OyufQWtrqwDS0dEhIiIXFxdSUFDwZQGW3kKlpaUsLi7icpnbQrquMzAwgN/v5+TkhJKSEgCmpqbo6+v7GQtZaZFIJKUqz8/PEgwGf8ZCn2319fWSTCbTrKXruuTm5v4fC5WVldHU1GQqNpFIsLS0hIjg8XjQdZ2KigoA1tbWCIfD+Hw+APr7+5mYmMi8hTY2Nkxv2tHRUWPeyMiI0X99fS3FxcXS09Nj9N3f30t5eXlmLdTZ2Wma/NnZmXi9XgFE0zR5fHw0xrq6ugQQl8sle3t7Rv/m5qYlAaYvskAgwPj4OKFQiHA4DEAymWRmZoanp6eU2NXVVeLxOIqiEIlE8Hq9AGxvb7O8vExeXh69vb2cn59TU1MDQGNjI+3t7aysrGTOQvn5+RKNRo2sTU5Ovhvf3d1txMbjcdE0Lc1SfyMWi4nf78/cKTQ9PW0sFo1G372IAoGA3NzcGPGDg4P/tNRrzM/PZ+YUqq6uZnd3l5ycHAD29/c5Ojp6M76qqopQKATA8fExwWCQRCJBXV0dlZWVaW+qsbExFEVBRGhoaGBnZ+f7LOR2u+Xg4ECs4OXlRWpraz9cY2FhwZhzenoqHo/n+yw0NDQkVjE3N2eKiM/nS3kcDg8Pf98pdHh4SFtbm6VLZmtry1Tc7e0tzc3NaJoGkHayOR+2HAGOAEeAI8ARkLUCFBvzV7LGQnasgpJ1m1ixW/az8mcP2/1u8webLvf4PLj49wAAAABJRU5ErkJggg=="
  },
  {
   "id": "ES-DE.EmulationStation-DE",
   "name": "EmulationStation Desktop Edition",
   "cat": "Games",
   "desc": "EmulationStation Desktop Edition is a frontend for browsing and launching games from your multi-platform game collection.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAA1ElEQVR42mNkwAPaSm3+MwwCUNV9hBGXHONgdjgxHmEcCg7H5xGmoeZ4dLcyMQxxwDTUQh89FoZ8DDAOxdDHSEKjHhj1wKgHRj0wYICFGoZ4hZQz6Jv5kKTn7LF1DLs29I/GwGgSwgVWzi1huHfz5GgMjHpgxOaB8OQevPITGn0Yvn/9OBoDo0lotBgd9cCoB0Y9MDQrsvdvnzLM6IwYjYHRkbnRGBj1wKgHRj0w6oGh7QF8k8gMQ2C6dXgkoaEYCzA3D59MPJRiAdmtw2uxx1BcbgMAjp1F2M2/McsAAAAASUVORK5CYII="
  },
  {
   "id": "EpicGames.EpicGamesLauncher",
   "name": "Epic Games Launcher",
   "cat": "Games",
   "desc": "Epic Games Launcher is the client for accessing and playing games from the Epic Games Store.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEw0lEQVR42u2aXUjTbxTHP9ssnG6+yxQyRfLdKYo3qaVd5AtKrokThCCzC2fkleKNxR8MQi/02hslb0RdUWGKLzhFFkKFN4JvYJBK/bSQTTcx62dXjf9Sq1lzTjp3e3YOfL/PeXnOc56fhJ9IWlraHidApqenJYf9JznJwH+HiMQTgP+MiNTTwP+IVYqHi9TTdv9HL3i8BySeuPv7QsiTxcsZ5by8POrr6wkODnYJmE+fPtHS0sLIyIhrPKDX610GHiA4OJjq6mrXhVBAQIDLQyIwMNB1IfS3ZHNzE4vFgkKhwN/f37GqSCTHQ2BtbY2CggL77+TkZG7cuEFDQ4PDWltbG83NzYyOjjI2NkZfXx/t7e2IoohEIkGn0znYHHsVioiIQKvVcuXKFfvaxYsXuXz5MjMzM/T39zvod3V14e/vz927dzl37hx9fX1sb2+7j4BaraaxsZHKykr7Wk5ODrdv3wbAbDY76NtsNqKjo6msrCQ1NRVRFLHZbCfjHNjbc+5MdDbeXZLEZrOZ2dlZFAqF04B0Oh3Z2dkolUr3ETCZTJhMJi5dukRxcTEAgiCwtbUFwNmzZw+1TUpKIikpyb0eSE5ORqPREBYWZgfd2dlpB5+Tk8PS0tKBth8+fGBjY4MLFy5w5swZ9xA4f/48Wq0WgOHhYQCuX79OdnY2iYmJqFSqQ207OjowGAy8ePGC8PBw9xA4SOLj4x3K6olp5g4Sm83G6uoqXl5ev115rFYre3t79pCTSqXuIzA+Ps74+DgxMTFUVVX9Uj8uLo7Z2VkyMzPZ2dkhNDSU0NDQ4yfg6+tLbW2tQxMWGxtLbW0tarXaQbewsJDExETkcjmtra0YDAY2NjZQKpWUlJT8kQecupEZjcZ9zdffFrPZ7FT+nI6pxFFlYGCAW7du8eDBA0RR5P3799y5c4fNzU3m5uaoq6vj8+fPPHz4EKPRSF1dHXq9nnv37jE1NUVVVRVNTU2Ionj8BNbX12lra6OmpoaIiAi2t7cxGAysrKzw/PlzLBYLExMT1NTU8OTJEwRB4M2bN8TFxZGens7g4CAhISGkpaX9UQ4c2fJ7Pw/w+PFjFhYWePr0KSqVit7eXkRRJCsrC5lMxrVr1+x2SqUShUJBWVkZarWa1tZWVldXj0xAFh4e/t/vKt+8eRNvb28AFAoFcrmcjo4OoqKiiIyMJCgoCL1ez/LyMn5+fvj4+HD//n0EQSAoKIi1tTXm5+d59+4dPj4+DA4OEh8fT3FxMTKZDICdnR0ePXr0rwodKLu7uy6vKl++fHFdDrx8+dLlBEwmk+sOMqlUSm5uLuXl5WRkZOy7wAiC8MsdlEqlB3aer1+/pqenB6PR6FRZPfJsNDIykpKSErRaLX5+fgBYLBYmJycZGRnBZDLx9etXO+iUlBSuXr1KXl6efThmtVoZGhqip6eHxcVF9wx3fX19KSoqQqfTER0dbV//+PEjo6OjyOVycnNzHZL/7du39Pb20t/fj9Vq5cRMpxMSEqioqCA/P39fey2KIq9evaK7u5vJyUmnBwDHOl5XqVSUlpai0WgAePbsGQaDAUEQ+Pc+cOq60Z89IuMBz62n4z7giV74jvn03Mg8yQv/x3q6PvbwxM9tvgFHI8rSEPrVAAAAAABJRU5ErkJggg=="
  },
  {
   "id": "Nvidia.GeForceNow",
   "name": "GeForce NOW",
   "cat": "Games",
   "desc": "GeForce NOW is a cloud gaming service that allows you to play high-quality PC games on your device.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAFB0lEQVR42u2aaWxUVRTHf+/Nm62dpS3TdVpKR2FKWrqXFgQpBRWKRlBQhAIRIqGoESNLNLgEP5igMUgMBIjBwgeqEtnFNlYCEdnapoXY0rJIlW7OlNpOp+0snfEDoSAIqbGtHTLn00veu/ed3z3n3f+59z6BB9jaYrwMA9v4FML97gnD2fH+gAi+4PiDQERfc/5uX0V83ERfG/27o+DzERB8cfTvSSE/gB/AD+AH+N9MGugOV2SeIEKTOCB9fXAsZOgBVJIOtTzY9yIgExWEBphpsVfT6bSglLSEBY5FJemGL4BK0pMSuYCk8LnEBk1EElVsPp1OQ0fFTZkXRIzaNJIj5pNhfJkAeQjDopQIkIeQE7eO7OgCFLJArrYdp661mCZbFdkxBegUkbT11HP5xo9UNRfR7WpDIdOQE7eWKaPWIonKfr1nXYkwsAACAhnGpeSN2YhaHkxF425Kr26gtetK3zOvZp0iUpOEXBYAgLPXzolrn3Ds149wexyEaxJYmPQV4ZqEoQXQKMKYl7iTeEMedpeVovMLqWstQRBE4g15pEUtJi5oEl9UzKTJVoVOGcW48OeZErcOvdJIo62SXZWzaeuuRyHTkJ/8DWbDjKEBiNKmsiT1AEGqGNodDWw/NxVr1yWitKnMTdiBUZdOk62KyzdKsdjruGg9QnvP9b5Z6YXEQhLCZtPuaGDbuSm0dl1BJipYnLKPeEPefwLol5DlJ39NkCoGgD3nF2DtukRi+HM300Wbwv6a1/jsVCqHa98iK3o5aybVYTbMBKDH3cGRutW4PT3olUZyTesB6PU4OVm/eWiUuLxxV9/1rdzVKiKQRCWdzhbOXN+G945AykU188ftJlBuIDZoIivH/4wkqrDYa/mudg0A0fpMFiQXDQ3AT79totPZAsCUUWuQRCXljYV0OBrRKaNIj1ryDzPVCJakHmB5RikaRRgWey07yqZhd1l5JGQqr6T/gFoKwuv10NBRPrgADreNgxdXARCijuPxUatx9trZV12AFy+zzJ8QGhh/T7tb2lBrPcqWsxNpdzSQHbOCZWnfo5J09Lg7KKx8ls2nM9hVOQdrV93gFXNVzUWUNX4JwHTTe8QGTaDacpDDF99EJekpyDxBUvg8REHW16als5qiC4vYWTELSVSxKOVb5ozdikxU0GSr4vMz46mxHAbglz/28+nJRMobCwdPyCRRxbK0o5hCcrC7rOwom06TrQqzYQbPmDcRGmhme1kuPe4OulxW2rrr0SojmRCzksmxq1DINPR6nBy/9jGlVz/E7XHcLkUEOY/FvsGTj25ALqoHR8gAFLJA8pP3YjbMoMfdwb7qFVQ270EQREbqsxkb+jRerwelpMOoS2OkPhtRkOHxurnQspeSy+//LVVkgpyUyJfINa3HEDB6cJW4L+8EiWmmd5lqehuZIOfanyc59fsWLllLWJZejFGXBkC3q40GWwV11mIqm/f0aQNAaKCZ1Mh8Mo1L0SmjhqaUuNsMAWPINb1DcsSLSKIKgK1nJ9PuuE6XqxWH23Z7apUFMFKfxegRTxBvmEWkNmnoa6H7mVLSYgrOwahLxe60YndaUMuD0SojCVGbiNAkEqEdh0yQ/6t++wMwIOsBh9tGjeUQNZZDvJ51lmh9pu8uKR29Nrpdbf6tRf+2ih/AD+AH8BGABx0i4wPHrQ9HCvliFG75/PB8xL4UhTt9fbh+9vDF323+AoLUyvwlO5YSAAAAAElFTkSuQmCC"
  },
  {
   "id": "GOG.Galaxy",
   "name": "GOG Galaxy",
   "cat": "Games",
   "desc": "GOG Galaxy is a gaming client that offers DRM-free games, additional content, and more.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACmklEQVR42u1aS2sTURg9M3lMniapCUlIY2OLaVGbBomiYMVi6cpWcVEo6saFP8AuBRV0qwiK4EYRF4IbiwgKaqRdVOkmIShpI7ahSduxjkkaYt4PV6LpbUOL4uSG+ZZnuJdz7vnufPfFoEE8uHmihiaIC+Nvmc2+Mc1MfCtCGBqINxLC0kZ+PVcWlAdL2+ivd4F6BxgaR59IIUmAJEASIAkQLeT/sjOZTIGOPf2wO72w2Hqg0prAcXrUUEO5lEc2IyCdWoLAz2J5MQCBn2uWOsBg34Ez8Bwag0pj3HKraGQS715cF9cBhUKNgZGrcHT4tt9WqRU3hVhWhoHhKwT5arWMzx9fYX7Wj6SwgFIxB6VKB2PbLtidXnTtHYLeYBN/DvT0jcDhOliHFQsZvH52GavLn+rwfDYFPpsCHw8h8P4xXO5+2No94gmQyRToO3yOwKff3CbIk1FDNDKFaGRKvN+otd0DldpQh60lY1iYm6SjDmxkf3xhBkCNjjqg0ZkJLJ2IE1ibpQunzt/ftJ8P/rsIByf+vwMcpyOwUilHz1KiUMhsWBOoWUrkMt8JbIfJQWCJb1/w8NYgAMBsdWP47L3mcICPhwjM4fLRk0L8Ugj53FodZtzpgrPzCB0CKuUiQjNPCPzo0DhMlk469gPhwARWYsE6TKUx4uTYHfiOXYTZ1g2FUgNWJodWbyGWHaKvharVMvzPr2Hw9A1YHft/dyrn0OsbRa9vtPl3ZMVCBi+fXkJg+hGKhR/bapsUokgK881zsKVQarC7+zjsTi/MVjc4tQFKTotKpYRSMYtM+ivSiRhWV8LgY0GkEovSyZx0KiEJkARIAiQBfyeg0SUyKLhubY0UotGFX5xbZxLT5MKfXFvrsQeNz21+AurK4kQt5SxTAAAAAElFTkSuQmCC"
  },
  {
   "id": "HeroicGamesLauncher.HeroicGamesLauncher",
   "name": "Heroic Games Launcher",
   "cat": "Games",
   "desc": "Heroic Games Launcher is an open-source alternative game launcher for Epic Games Store.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAA0klEQVR42mNkwAM2OMz+zzAIQMCBVEZccoyD2eHEeIRxKDgcn0eYhprj0d3KxDDEAdNQC330WBjyMcA4FEMfIwmNemDUA6MeGPXAgAEWSjQblNoyyHupo4gdL9/B8OrUE6zqNZNNGNRiDFDEznceYni049ZoEhr1wKgHRj0wEotRbMCy02M0BkaTECWA1Jp4NAmNemDUA6MeGPXAqAcYRkfmRj0w6oFRD4x6YNQD5HoA3yQywxCYbh0eSWgoxgLMzcMnEw+lWEB26/Ba7DEUl9sAAF2KP2rybpmnAAAAAElFTkSuQmCC"
  },
  {
   "id": "ItchIo.Itch",
   "name": "Itch.io",
   "cat": "Games",
   "desc": "Itch.io is a digital distribution platform for indie games and creative projects.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAsklEQVR42u3asQ2DMBCF4TsrkzAChdegoWEQWgrazJAqReZgDKT0jAFVpOAoVpooPOe/EiTrfT67se2WqdvQr3aA6sazv/vnRw7+CcQVgucgQS18mjWYeAW12U+7IN8BV5z9lyUEAAAAAD+r0zcGjU1rVR1336brxZb7TAcAAAAAAAAAAAAAAAAAoBgAJ3MAAAAA8OeA3CWyCVy3lrGEFLvwyFzOJlbqwnPWsh57KD632QCCpTJc9pwsIAAAAABJRU5ErkJggg=="
  },
  {
   "id": "Modrinth.ModrinthApp",
   "name": "Modrinth App",
   "cat": "Games",
   "desc": "Modrinth App is a desktop application for managing Minecraft mods and modpacks.",
   "icon": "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"
  },
  {
   "id": "Playnite.Playnite",
   "name": "Playnite",
   "cat": "Games",
   "desc": "Playnite is an open-source video game library manager with one simple goal: To provide a unified interface for all of your games.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABmElEQVR42u2avUtCURjGnyOaoplQYYRQRBQORSEJDQUFLTU0tRTRENSf4NJ/4Fh7U9naZFM03KWgpEywDzJEM5C8hpimCaepEG9qENQ5t/cdz3u4PL/zvOeDew5Dg1ja8XEIEIFlP6uXYyIL/w4Ik0F4IxCDbOJrtRogeRhkG/1aF6R3gMk4+poSIgACIAAC+LMw/vQDa+MLmOr31s1zzlGslJAt5HCvJnEcD+M8dQXOuRgATTcaxmA1WWB1WOByODHR58HtUxxbSgCZwrOcJTTQ2YuNmXWYjS1iOuA/2sZF6hoA0Ga2YcTlxsrYPKwmy2efLnsHZt2T2I8ciu1ArvQCJXaGvVBQk/P2DMlTQpePN5o2Z2s7LaO/BjDcPahpS+dV8ZdRu9mGUZcbi545Te40ERETwDe92rRPOq/iIKqI78BXcZdJYFPZxWulLD4AB0fprYxsMYeYmsRJPIzQQ1Tso0T1RkanUQIgAALQNwD9mSMAAiAAAvjnAI0ukSHBdas+SkhGFz4062cSy+RCtVZ9PfaQ8bnNO3sLizrlgVCbAAAAAElFTkSuQmCC"
  },
  {
   "id": "PrismLauncher.PrismLauncher",
   "name": "Prism Launcher",
   "cat": "Games",
   "desc": "Prism Launcher is an open-source Minecraft launcher with the ability to manage multiple instances, accounts, and mods.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABl0lEQVR42mNkwAOWFQX9ZxgEIKpvHSMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALpQaYhWUxKJs745T///8/w5+f3xm+f3zH8O7JXYZHF44xPLt+luH///+DwwMEKxpGRgZWDi4GVg4uBj5xGQYFY3uGNw9uMhxd3Mfw7cOboZmERBTUGZwyGxlY2NgHZwwcmN3C8PzGeQYGBgYGdh4+BilNIwbjgGQGVg4uuBpeEQkGdXtfhqu71wzuGPj55RPD/dMHGC5sXoQhJ6trMXSS0PNbFzHEeITFR4tRunlAUk0fQ+zL25eDvxhl5+ZjkNIyYjDwjcOQe3L55OD0gENqDUE1X96+ZLhxaPPgjwFs4O2j2wxHF/Uy/Pn5Ywh44P9/ht+/fjB8//ie4d2TOwyPLx5neHr19OBuSiBXZKOt0VEPjHpg1APD2wOjI3OjHhj1wKgHRj0wwj2AbxKZYQhMtw6PJDQUYwHm5uGTiYdSLCC7dXgt9hiKy20A9qqLGaabGM8AAAAASUVORK5CYII="
  },
  {
   "id": "Roblox.Roblox",
   "name": "Roblox",
   "cat": "Games",
   "desc": "Roblox is a platform and game creation system that allows users to create and play games developed by the community.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAC40lEQVR42u1aMU/yUBR9BUJMowYYJA4mhEQSWIEfQGiRxUk7MduJGRJ+AbOLdCOMjKwt/AKMg4MJCCEEJS4SFoPScty+KAZKWx5Q8p3kTvS297x7e+/hvTJkOUB2A4zRH3YlcN14GZsEvjBuhw2D/xWrg9gcDhuu/q8s2D4DjE1Xn+zNO+Cy4txoNIimaURRFKIoCrm/v9/ay2DYvF4vVFXFT7y+vqJarUIURZyensLsvQ2aOcfr62ssg6ZpaDabKBaL4DgOBwcHu0WgVCrBCD4+PiDLMvL5PKLRKBiG2S6BTqcDK3h7e/tXbmdnZ5slEAgEsG50Oh1IkgRBEHB8fEyXgCiKoInPz0/UarWVYjE1B1KpFNW26Ha76Q0yp9NJEokE9d6uKAqdORCPx7EJhMNhOiXE87zuNaPRiGiaZnr1X15eyNPTE50SWoVALpcjHo+H8DxPbm9vSa/XM/QMWZbpSAmWZTGZTHTTHwgE/viGQiFks1mMx2Nd/0wmQ6eNptNp3Ye3Wq2F/h6P549+msdsNjOkoxzrLp9l3SOZTBKn07nU//HxkQyHQzpt1CoBjuPWXv8rl5Df78dsNluaflVV4fP5Ft6j3W7rluDFxQUdLZTJZHQfPh6Pkc1mEQqFTOmnyWQClmXpECiXy4YG0XA4RKVSgSAI8Hq9uLm50fVpNBr01OhgMDA9VVVVxfv7u+51hUKBDoFIJLIR+RCLxQwTcKyr+1jFaDQiDw8PdLZVVml/VlGv103pp5UIACBfX19UCZjp/4bmAMuy4DgOxWIRzWZTdyYYRTAY3Oyf+pOTEwiCAEmS0O/3LQX//Py8+V2JeQsGgxBFEdVqdSXF+RN3d3fbJ/DTXC4XotEo8vk8ZFnGdDpdSuDq6mq3CMzb0dERLi8vIUkSut2uIf2kZ1vZXj8/Pyc8zxOO48jh4aGlXY7/5wO7QICx8wnT3pxS2jELzF6dE9stC8zefuxhu89tvgHWEtRqrH0wlAAAAABJRU5ErkJggg=="
  },
  {
   "id": "Valve.Steam",
   "name": "Steam",
   "cat": "Games",
   "desc": "Steam is a digital distribution platform for purchasing and playing video games, offering multiplayer gaming, video streaming, and more.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAE6ElEQVR42u1aX0hTbRj/7ZyzmTnTApeBJBpIIpEXrWCSEKZJKgOhYXhj3ggKMigC0WCUphGBo0agCSUE4hDchReCf5gpsosuBCGczj8Zy0rQJEeBnd938ZG0b6k78yycfA+8N+e87/P+nvd9nvf5Pec9GuwuxMEQjdIXBwX4nng1MQJ8R9xCDIIPwiogxkWIwdUP2oWY3wFNjK4+Dk0MSGop0mq1uHz5MkpKSnDx4kWkpqbi1KlT0Gq1WFtbw/z8PMbHx+FyuTA5OQlZllUNhoibXq9nQ0MDV1dXGa58/PiRt2/fZlxcHPc7/74MsFgs/Pz5MyOVxcVFms3mv2+AJElsa2ujLMvcr8iyzLa2NgqC8HcMEASBvb29VFu6u7up0WgUGyACsCkJmKdPn6KqqkpxoAUCAQwMDKCvrw8ejweBQADp6ekQhH8PwvPnz0OWZbjd7ugFcUVFRUSr29vby5MnT4boy8rK4ps3b4LcqaysLDoudOzYMfr9fsXgX758ue0a5eXlfP78Oe12O/Pz8wmAOp2Obrd7u7/P56NOp1PfgJaWFsXg/X4/ExISKAgCnU4nh4aGeOvWLdbU1PDt27d8+PAhATAjI4Pfv3/fHldfX6+uAZIkRbT6jx49IgDW1dWxr68vKEi1Wi09Hg+vXr1KAHS5XNvjlpeXlQT03p1KS0sj8v0bN24QAMfHx2kymUL0VlZW8sWLFwTApqamoLFGozG8UzGcKC8sLFR8MmxsbGBychIAEB8fj83NzZA+3759w9GjRwEAP378CHpnNpvVI3Pnzp1TbIDVasWHDx8AAKOjo7BYLCF9KioqMDIyAgA4e/Zs0DuTyaTeMerz+RS5Tn9/f9D4pKQker1e2mw2ZmZmMjs7mw6Hg263m6IoUq/X88uXL0E6lpaW1IsBvV7PmpoaTk1N7Qn+06dPNBgMITqOHz/OZ8+e0ev1cnp6mjabbZvM2e32ED1fv36NDpXIy8vj69evg46930UJOZMkic3NzX/UEzUDfjWDwcCGhgYuLi5yaWmJra2ttFgse447ceIECwoKePfuXb57927HnVTVhfYidzqdjmfOnOH9+/dpsVh2ZJbFxcVcWVkJK46Gh4f/jgG/t8zMTHZ1dXFwcJCiKG4/P3LkCNvb2xXR7wcPHqhnwKVLl9jc3MzTp0+HpbSnp4dVVVUEwJycnLCC/79y4cIFdanEysoKt7a22N/fz6Kiol1TfXV1NR0OB41GIwOBgGLw79+/D5tKhJXItra20NnZCVEUYTabMTg4iJmZGeTl5f2xf25uLhYWFmA0GhEfH684CT5+/Bgk1a0HEhMTQwjdwMAADQYDnzx5wvz8fKanp9NqtdLn8zEpKYljY2OKV39ubi46dBoAb968GTJhbW0tMzIy2NHRQbfbTbvdToPBwDt37igG//PnT5aUlES3Jm5vbw+Z2Ol08vr168zKyuK1a9fodDojYq9NTU3RL+olSYoY4G7y6tWriIp6RJq8HA6HKsBlWea9e/ciBb+/RFZeXh5RpfZL5ufnIyni1c3EycnJbGxsVGSI3++n1WpVetr8san2eV2n06GgoABXrlyByWRCWloaUlJSIIoi1tfXMTs7i4mJCbhcLng8HtU+7v5/P3AQDNDE8g3TobmljMVd0Byqe+JY2wXNof3ZI+Z+t/kHUfHY2/Jmf9UAAAAASUVORK5CYII="
  },
  {
   "id": "Ubisoft.Connect",
   "name": "Ubisoft Connect",
   "cat": "Games",
   "desc": "Ubisoft Connect is Ubisoft's digital distribution and online gaming service, providing access to Ubisoft's games and services.",
   "icon": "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"
  },
  {
   "id": "VirtualDesktop.Streamer",
   "name": "Virtual Desktop Streamer",
   "cat": "Games",
   "desc": "Virtual Desktop Streamer is a tool that allows you to stream your desktop screen to VR devices.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACYklEQVR42u2av2/TUBDHv89O05aE0igIitIGx1YTiaoD4peKRDowMiGxI/4AFrb+HWwsrAxISEjMtGokKsFQqUVKmpo0lICrWrSlCaQkjhkQkGc7TkRT2y96N9lnP+s+7+7e3bNN4CKP7z41EQB5+OIB6XSNBNnwXkAIC4a7gQisGW+1VQDjIrA2+1YvMO8BwuLs20KIA3AADsABfJPQ/w68s3AbqWtTlO75witohV3XcdF4BPef3AMh/9owfesrnj166a0H8q83bbrMvNJ1XDqbooz//SzV+xDaereNevWI0k3flCCI7o/MZGnIltHCxvIH7wGMZgvFXInSjYyNIHk50XFMPBlD/GKM0n1c/Yzv+z/8SeL8ouoww3Ln2Z+XewpFzwB2NnaxVzmgdKnrSYRHhxz3ftO3aICj2k+U3m77u4wWLF4IhUXIN5K2+xKXJnD6bITSFXMlGA3DX4D8kgrTNLuuRo7hs7gJ3wtZVa+hsq5RusnZCzg1Pvr3XAwJUOYk6p79L9+61gzPKrE1EYlAkG6Ld+nqFIYj4b4mb18B1JUyGvWmpWDJjscAANOeO74CNOpNqCtlSndOiSOWOIPhSBjSlUnq2qf3Gg71WrCaOaeETGdlKHMSxCHxRMLnWM2cVSprGqp6DdG2pTKTVXCoV+3eelMOXjttmiYKS3Rcj52PIjEz4ZAvjWDuB/I9JGY/1v4TA9irHGCnqLvXjDUt2DsytwR1qtqBAyjmSjCarZ76JvA3c/ytBAfgAByAAxwXwO0jMhj43DoYIcSiF/7YPDhJzJIX2m0drJ89WPzd5hcTz+F3vPyx3wAAAABJRU5ErkJggg=="
  },
  {
   "id": "Microsoft.DotNet.DesktopRuntime.10",
   "name": ".NET Desktop Runtime 10",
   "cat": "Microsoft Tools",
   "desc": ".NET Desktop Runtime 10 is a runtime environment required for running applications developed with .NET 10.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABmElEQVR42u2aS0sCURTH//fqIioRMUWzRklKI2t2YY9Ni7Zt2vUx+iB9hzZ9gKBNmzYhCNLLCR+koREtaqGl5mvGVl1SaQiS8sg9q/nfOwPnd885d7gPBhM7ODruYAhsf2+HfdfHhtnxn4AwCo6bgXBqzvf6ykHcOLXR740C+QgwiqPfl0ISQAJIAAnwb2b9zcfbqyoiQaWrTTcMHJ6coVyp9b2veFzY3Yp2tZ3Gr3CbfxieCFg4x9pyiHYKhf0+OO02ugCMMWyoYdpFHPR54J1y0J6FNtVFegCFp2fxPON2wu910QI4v079aRQGDvBSekW68Ci022HHgjJNqwZiN2kYhiH0+koYnDE6AOVKDclcUWiHbQJLc7O0ZqG4lkVb14WORkKwWjgdgGq9gYtMXujJ8TGo8wFa/4FEKod6syV0wOumBdBotpBI3dFeD1xm7lF5r9MFaOs64lqW9opMyxVReqvSBTA6HcSSGcidObkrIQEkgASQAAMHMDtEBoHj1tFIIYpR+PR5dIqYUhS++jpalz0oXrf5AIJEg1hUwEEGAAAAAElFTkSuQmCC"
  },
  {
   "id": "Microsoft.DotNet.DesktopRuntime.6",
   "name": ".NET Desktop Runtime 6",
   "cat": "Microsoft Tools",
   "desc": ".NET Desktop Runtime 6 is a runtime environment required for running applications developed with .NET 6.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABoUlEQVR42mNkwAOiJ6z5zzAIwNKCEEZccoyD2eHEeIRxKDgcn0eYhprj0d3KxDDEAdNQC330WBjyMcA4FEMfIwmNemDUA6MeGPXAgAEWSjSnuBgzOGgroIj9+fuPoXTRLobXn75iqNeRE2OoCLRFEZu1+wzDoWsPB08MsDAzMQRbag3tJGStLssgI8w3dD3AyMjIEGalM7QzsZGSJIOqpPDQLoXCrLSHngcuPXwJZ2vKiDLoyYsPLQ+sOnaF4T9KLOgwMA4lDzx+85Hh+M3HcL6CmACDmarM0MoDa45fZfj77x+cH2qpzcDMxDh0PPDq41eG/VcewPkSgjwMdloKQ6sUWn/yOsOvP3/h/EBzTQZWZuah44GP334w7Dh/B84X4uFkcNVXHlr1wJazNxm+/vwF59OiSKWpB779/M2w5cytod0f2HnhDsP7rz+Grgd+/fnLsOHk9aHdIztw9T7Dyw9fhq4H/v77z7Dm+DWG0ZG50VGJUQ+MemDUA6MeoLoH8E0iMwyB6dbhkYSGYizA3Dx8MvFQigVktw6vxR5DcbkNAPm0hFlqOaI0AAAAAElFTkSuQmCC"
  },
  {
   "id": "Microsoft.DotNet.DesktopRuntime.8",
   "name": ".NET Desktop Runtime 8",
   "cat": "Microsoft Tools",
   "desc": ".NET Desktop Runtime 8 is a runtime environment required for running applications developed with .NET 8.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABoklEQVR42mNkwAOcNnX/ZxgEYJ9fKSMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALJZpL9N0ZPOV0UcT+/PvLEL9/HsOLbx8x1BuJyjN0W4SiiHVd2MGw8/GVwRMDLEzMDAnq1kM7CblIazIo8ooMXQ8wMjIyJGnYDu1MbCWhzKAlKDW0S6EUTduh54HTrx/A2frCsgymogpDywNzrx9mQG7eJmvaMjAOJQ/c+/SaYd/T63C+Kr84g72U+tDKA/NvHGH48+8fnJ+oYcPAzMg0dDzw/NtHhm2PLsH5MtyCDB6yOkOrFFp86zjDz7+/4fxYdUsGNiaWoeOBdz+/Mqy9dw7OF+XgZQhQMBha9cDKu6cYPv/+AeebiikOLQ98+f2TYcWdU0O7P7D+/jmGtz++DF0P/Pz7h2HxreNDu0e27dFlhqdfPwxdD/z9/49h/s0jDKMjc6OjEqMeGPXAqAdGPUB1D+CbRGYYAtOtwyMJDcVYgLl5+GTioRQLyG4dXos9huJyGwDQ+4RYZi/IAQAAAABJRU5ErkJggg=="
  },
  {
   "id": "Microsoft.DotNet.DesktopRuntime.9",
   "name": ".NET Desktop Runtime 9",
   "cat": "Microsoft Tools",
   "desc": ".NET Desktop Runtime 9 is a runtime environment required for running applications developed with .NET 9.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABoklEQVR42mNkwAPyPXv+MwwCMHF7CSMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALJZoj8t0YLNx1UcT+/vnL0JY2n+Hti48Y6tUM5RmyWkNQxJb172A4tfvq4IkBZhZmBo8Yq6GdhEwcNRkk5UWGrgcYGRkZvONthnYm1rFQZlDQlBrapZAPHWKB6h64cfYBnK2iJ8ugYawwtDywZeERhv//UWOBkXEIeeDZ/dcM5w5eh/NlVMQZDGzUh1Ye2LboKMPfP//gfK84awYmZqah44G3Lz4ynNh5Gc4XlRZkMHfVGVql0M5lxxl+/fwN57tHWTCwsjIPHQ98ev+V4dDGc3C+gAgvg42v4dCqB/auPs3w7csPOF+TBkUqTT3w/etPhr2rTw/t/sChjecYPr79MnQ98PvXH4Zdy08M7R7Z8Z2XGd48+zB0PfDv7z+GbYuPMoyOzI2OSox6YNQDox4Y9QDVPYBvEplhCEy3Do8kNBRjAebm4ZOJh1IsILt1eC32GIrLbQD+yYVWLw5/zQAAAABJRU5ErkJggg=="
  },
  {
   "id": "Microsoft.Sysinternals.Autoruns",
   "name": "Autoruns",
   "cat": "Microsoft Tools",
   "desc": "This utility shows you what programs are configured to run during system bootup or login.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACSUlEQVR42u2aT28SQRjGn2EXuqA09ABeBA9tYv9EuhWa2BiCwIJ8AQ8evPgV/ADGePLQL2LSg3dtS2MLpBxoUmiLFw3qwdbEmtiGio6namdYsKnIzpB5T7vv7G6e37zPvrPZXYIe8chKUggQiy8LpNsYEVn4eUCIDMJ7gbhkE89rdUHycMk2+3wVpK8AkXH2OyykABSAAlAAjoXe7wv6/KN4/HwJmu7uGHv28AH2m02xK2Cm0rbiASCevSu+hXqJjFk5EOISFyAYDiMyOdV1PBAMYcI0xQWYz+aZ/R/tNr4dHrJV6LON+gZACMHNjMXk9iqbqBaWmVw0kcSI1ysewIQ5h0DoCpOrri6jusICeAwDNxJJ8QB4a3xvtVDbeI23tW182f/037pRXwA8hoEoN6s75RJax8eglGKrsMKMjc+aHdVyFCCaSMJjGJx9Xv3Z5mxECEHcyokDEM+xlmgdHaFeLv3ebzb2cPDxA2c5QQACwRDGZ9nevl1cR/vkpOOGZtaMq2Fcm55x/lnIbnWNZbKIZbLnWrXf1WvOVuBfrGDeSUF3u50DiExOIRSOXPh872U/ZhZuO2chvp9TSvH0/j18/Xxge7ym63iy9AKG79KZBpDH1trq4Cug6W6YqTSTe/+m0VX86bNRo1Jhctfj8/CPjQ0eYPrWAnz+USZXL2789bx6ucgK0DTMpa3BA/C9306cXeyWS6D0J3etvHozpwAUgAJQAArgYgC9PiJDgs+tw2EhGatwqnl4bmKZqnBW63D97CHj7za/ADI+rz4emQsFAAAAAElFTkSuQmCC"
  },
  {
   "id": "CodingWondersSoftware.DISMTools.Stable",
   "name": "DISMTools",
   "cat": "Microsoft Tools",
   "desc": "DISMTools is a fast, customizable GUI for the DISM utility, supporting Windows images from Windows 7 onward. It handles installations on any drive, offers proje",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACQklEQVR42u2aTU8TQRjH//uSzRQu7a4fgBLAA2KqJ9/QE1GCVg4aDxrPmjQqGI5GDEeUGMVA6icweiIgaOAE5aR015NAPbWE9iDZbVy6qdutJ4jLhoakoDPNPMf/zmaf3zzP7DzzIqCGxa9eqYICm5qeE/Z7JtDs+EFABBYcrwUisub8Xl9FMG4ia72/NwrMR0BgsfcDKcQBOAAH4AD/zeR6Xk48eISenssBveK6+O262N62YVkWCvk8Mpl1LKeWsLGRowdgP5NkGZIsgxACVdUQjbbizNlzuH3nLgwjjbfJSeSyWfZSSBAExGKn8WLsFbovXqIzAs+Gn2Dl6xcoigJV09DZ2YX49X60tER32xBCMDA4hGKxCENP0xmBcrmM/OYmFuY/Y+BhAp/mPvrTTJIw+HgIhBD6U8jzPExOvMHq6nefHg5H0Nvbx8YY8DwPH96/C+jnL3SzM4i/GToqlYpPa2vvqCuN/imA4zjY2voZ+DOFIxF2ZuJSqRTQmpua2QEIhUIBzbZ/sQFACIGmHfNp1WoVpmmyARCLnYIo+j+5vrYGx3HoBxBFETdu3groy6lF+oq5QHEnSbh3P4H2juM+3bJMzM7O0AmgKApUVcWJrpO4FvfXQjsT29jz0brS50gAng6PHGg+GH/9Erq+Qud6oJYZehrJ5MShrQfko6p7XNeFbduwLBOFQh4/MhmklhaRy2XBd+b4rgQH4AAcgAMcGkCtQ2QwcNzaGCnEYhR2fG6cQcxSFP72tbEue7B43eYPNxPPVBjZlW8AAAAASUVORK5CYII="
  },
  {
   "id": "Nlitesoft.NTLite",
   "name": "NTLite",
   "cat": "Microsoft Tools",
   "desc": "Integrate updates, drivers, automate Windows and application setup, speedup Windows deployment process and have it all set for the next time.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABo0lEQVR42mNkwANs64P+MwwCcLhxHSMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALJZrL/bIYvI2cUcR+//3DEDMll+H5+1cY6k2U9Bj64upRxNo3TGHYfmH/4IkBVmYWhiSHiKGdhFz17BgUxeSGrgeYGBkZ0pyjhnYmtlY3ZdCWVR/apVCac/TQ88CpOxfgbEMFbQYzFYOh5YFZe5cy/P//HyUWGBkZh44H7r58yLD3yhE4X01SicFBy3Jo5YE5+5Yz/Pn7F85PcYpkYGZiHjoeePb+JcOWc3vgfFlhKQYvQ6ehVQotOLiK4cfvn3B+gn0oAxsL29DxwLsvHxjWnNgK54vyCTMEmnkMrXpg2dENDJ+/f4HzzVUMh5YHvvz4yrDs6Iah3R9Yc3Irw5vP74auB37+/sWw8OCaod0j23JuD8PTdy+Grgf+/vvLMGffcobRkbnRUYlRD4x6YNQDox6gugfwTSIzDIHp1uGRhIZiLMDcPHwy8VCKBWS3Dq/FHkNxuQ0ABHmGV6IpPH8AAAAASUVORK5CYII="
  },
  {
   "id": "Microsoft.NuGet",
   "name": "NuGet",
   "cat": "Microsoft Tools",
   "desc": "NuGet is a package manager for the .NET framework, enabling developers to manage and share libraries in their .NET applications.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADuElEQVR42u2aa0xTZxjHf6dQuSlh4IUBKkxEVATdqE6NpgKJuiji1A9umagfthBvH8wubksk8ZppNFGDS0wWJ8kUo2YzTMmY6FRUYHOUOVIo2k1KBZVmM1osvRw/qA0VKaeF1h7i86lvzpOn//95nve5vO8RcCfzCkUCQcoKhZ4eCQENXAIRQRbA3RBRyA78C1gVyFwUsnv7L3hB9h4QZPn2u4WQjCVYkpsE+EA9icyUOKq0LZRcvIEoyojAzlU5fLZspnOdljicr7+vkE8IFSxQuazXLFTJaw887rS5rDssNnkR2Fx83hnzovh0Lbs0OmVMLKqUeKoaDGhutbnVDVEGERczBAGhV7v3H5h5YLa8+jogCLB4xnjWLFQxa+JolMHSMrQowo1/73K4vJaDpTV0dNr8TyAqIpQfvljC/MzkPtlpMppYsvU4dfo2/xWy8BAl5Ts+6jN4gOS4aC58s5IJo4b5j8DO1Tlkjo0D4A/dHdYWnWH13p/48arWK3tvDA7l2KalBAdJgxZEsrrQW/AJQyMp/vR9ghQCP1fryPnyCFXaFmpvtlLy29/YHSJZGUke2x0RFYGuxSQplPrkgWWzJjg36+fflWOzO1y9c/wyd/975JXt5eo034fQ89ABaDC0d3tusztoMpq8sq1Kifc9geghYc7fkxKHv7QepI4c6pXtmMgw/7bTez6eS9gg195wW362C0nP8rtAv3WjUkSdnoimqIAj5zQ8etxJ3oxUZqeNDox2WqqMjY9my4o5gTcP9KdU1jez60Ql17QG7HaR9KQRrFs0lbzpqYFP4MDpajZ8W4ajyzhXodFTodGzLncq+wrmB+5MfE1r6Aa+q+w/XU3xubrAJbDn1NUewT+X3SevBC6BmkZjrzp//dOG2WL1HwGL1S5Z1yHhGEMUcU5+HZ1W3xPQGdsl604ZE9urzriEGCJClT22Jv1O4GxNk2Td9YumIfRSXDfkvdvFts73BM7X6fnzZqsk3ayMJDZ/qHbbfX7y3jsAmC1WikprfD8PAPyuM7IiO0PSAKJOT+Tt5De5fe9/7pgeIvK0kG3Jz2JbfjaKZy7aeOgXfq3V+28mXjAthZJNSwkPUXq0qR0OsRvx7ccu8ZUHp379kkZLqxpRrT9E+fVb0v9YEFzAN7a0k1t41CPwPjleH5cQQ/bkt0iKjSIyPMStrtlipdX0kMr6Zq7UN0tKtT7vhRoM7ZJTIK/vB0Dh7hIZGVy3DpBbSjl64RnmAeIBuXmhC9YB9rGHDD+3eQKI8kv1MWk/NQAAAABJRU5ErkJggg=="
  },
  {
   "id": "Microsoft.OneDrive",
   "name": "OneDrive",
   "cat": "Microsoft Tools",
   "desc": "OneDrive is a cloud storage service provided by Microsoft, allowing users to store and share files securely across devices.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADAElEQVR42u2ay08TURSHf7cFWijtGGnaQqkSQEF8FKJYMbKortxUFu4M8ZGQ4MJEg3HhQmtcGBNfC6MmJgb9B9C4MC4wEjE+gISHDTQpIILSJ/b9oLXjysRhoB2Rdhgyd3nmnpPz3XPOvSf3DkGGceTUYxrrYPR2d5CVvpH17DgXECIExzOBSITm/FJfJRD4kAht9ZdGQfARIEJcfVYKiQAigAggAvA2CtbSWKWOgtlUjT115ajUUlCVygAAwUgCLm8Io3Yn+gamMfnNt77OAaVChnPtB2HeXw1CSNb5n0ZmcfdpP7w/I/ynkF5L4aG1DYdNNZycBwCT0YBH1jZsr1LzGwFFcRHuXzkGg45iyCemPOjuGcL4pBvpNI1tVWq0W5rQ1FDBmOfzR3H22nMs+KP8ROCEpYnl/Kh9HudvvMTglzlEYouIJZIYtc/j0q1X6B/6yphbtqkEHceb+UmhkuJCWMw7GDKapnH7yTukUmnWfJqmce/Ze8QTKWZX2VILTVlp/gEa6ysglzE3sZEJJ767gyvq+IMxfBieYTogIWjeXZl/gJ21WpbM5nBm1bM53Jxs5RxgM1XMkrm84ax6Lm+Ik6081EARS5ZI/sqqF19MLbub5R0gGltkyWSF0qx68iL24R9ZxlbOARYCMZZMq86+m2jVSk62cg5gc7iWKUYdh+LXcLKVc4DhiR9ILMlnY70Oeo1qRR1KKUdL41aGLJ2mMTg2x0cNJPHizTizLyEEXWdaUVDANksIwYWTh1hnR+/HSbh84VUDSKsbLdbVKtunPWjdVwVVqZyR43t36eFZCMMfjEMqlaChVoOu060wGbcwc98fxfUHvYjFk/y10wYdhZsXj/5zOxAIx3H5zmvYpz38ttOzzgA6rT3o+zwFmua2FgNjc+i82vPfzq/5xZZBR8F8oAbGunLotSooFTIQQhCKJOD0hjBmd+LtwBQcMz7xZk68lRABRAARQARYG4BMj8gQwHPrxkghIUbhj88bp4iFFIW/fd1YP3sI8Xeb3z8BE0ihwjiWAAAAAElFTkSuQmCC"
  },
  {
   "id": "Microsoft.PowerShell",
   "name": "PowerShell",
   "cat": "Microsoft Tools",
   "desc": "PowerShell is a task automation framework and scripting language designed for system administrators, offering powerful command-line capabilities.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABmUlEQVR42mNkwAMqk6b/ZxgEoH1eJiMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALpQYEJTgwmNhq4JT///8/w88fvxk+ffjK8PTBa4bLp+8y3Lz0iOH///+DwwMEKxpGRgYOTjYGDk42BjFJQQZDSzWGR3dfMiyfsZvh47svQzMJySmLM6SU+jKwsbMMzhhY0L+V4daVxwwMDAwM3LycDOq6cgw+UdYMHJxscDXCYvwM1q76DPu3nB3cMfD183eGc8duMuxYfQJDTttYcegkodtXH2OICYnyjRajdPOAqrYshti7158GfzHKzcPBoK4nz+ARaoEhd+3c/cHpgYRCb4Jq3r3+xHBk16XBHwPYwJP7rxiWTd/N8Ovn78Hvgf//GRh+/fzN8PnDV4YnD14zXDlzl+H6hYeDuymBXJGNtkZHPTDqgVEPDG8PjI7MjXpg1AOjHhj1wAj3AL5JZIYhMN06PJLQUIwFmJuHTyYeSrGA7NbhtdhjKC63AQD5yosrVdHmQwAAAABJRU5ErkJggg=="
  },
  {
   "id": "Microsoft.PowerToys",
   "name": "PowerToys",
   "cat": "Microsoft Tools",
   "desc": "PowerToys is a set of utilities for power users to enhance productivity, featuring tools like FancyZones, PowerRename, and more.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABmElEQVR42mNkwAPqepz/MwwC0FSylxGXHONgdjgxHmEcCg7H5xGmoeZ4dLcyMQxxwDTUQh89FoZ8DDAOxdDHSEKjHhj1wKgHRj0wYICFUgP83YoZjHQ9ccr///+f4eevbwyfv75lePbiJsOVmwcZbt8/yfD////B4QGCFQ0jIwMHOzcDBzs3g6iQHIO+livD42fXGFZvaWb4+Pn10ExCslJaDAlhPQxsrByDMwYWr61kuPPgNAMDAwMDNyc/g6qSOYOnYzYDBzs3XI2QgDSDpXEww8ETSwd3DHz9/pHhwtVdDLsPzcKQ01S1HTpJ6M6DsxhigvySo8Uo3TygomCMIfb+4/PBX4xycfIzqCmZM7japWHIXb99ZHB6IDa4naCa9x+fMxw/u3bwxwA28PTFDYZVm5sZfv3+Pvg98J/hP8OvX98ZPn95y/Ds5S2Gq7cOMty8e3xwNyWQK7LR1uioB0Y9MOqB4e2B0ZG5UQ+MemDUA6MeGOEewDeJzDAEpluHRxIairEAc/PwycRDKRaQ3Tq8FnsMxeU2ABjIiuLyFVuWAAAAAElFTkSuQmCC"
  },
  {
   "id": "Microsoft.Sysinternals.ProcessExplorer",
   "name": "Process Explorer",
   "cat": "Microsoft Tools",
   "desc": "Process Explorer is a task manager and system monitor.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABj0lEQVR42mNkwAPKWjP+MwwC0FU9gxGXHONgdjgxHmEcCg7H5xGmoeZ4dLcyMQxxwDTUQh89FoZ8DDAOxdDHSEKjHhj1wKgHRj0wYICFUgNCvGMYTPWtccr///+f4eevHwyfPn9kePLiIcOla2cZbty9wvD////B4QGCFQ0jIwMHOycDBzsng5iIBIORjjnDw6f3GJatn8Pw4dP7oZmE5KWVGNKiCxnYWNkHZwzMWzGF4ea9qwwMDAwM3Fw8DBrKOgx+bmEMHOyccDXCgqIMtmZODHuPbh/cMfD12xeGs5dPMGzbtw5DTkfDcOgkoVv3rmOICQmIjBajdPOAmpImhti7D28GfzEKy8ReTkEYclduXhicHkiKyCGo5t2HNwyHT+0d/DGADTx+9oBh6frZDL9+/Rz8HvjP8J/h16+fkKbE84cMl26cY7h++9LgbkogV2SjrdFRD4x6YNQDw9sDoyNzox4Y9cCoB0Y9MMI9gG8SmWEITLcOjyQ0FGMB5ubhk4mHUiwgu3V4LfYYisttAAuBiw1yA8QeAAAAAElFTkSuQmCC"
  },
  {
   "id": "Microsoft.Sysinternals.ProcessMonitor",
   "name": "Process Monitor",
   "cat": "Microsoft Tools",
   "desc": "SysInternals Process Monitor is an advanced monitoring tool that shows real-time file system, registry, and process/thread activity.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABlElEQVR42mNkwAM63DP/MwwCULFzOiMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALpQZ4FsYw6Llb4ZT///8/w69vPxi+vP3I8OL2Q4brh84x3Dt1heH///+DwwMEKxpGRgZ2bk4Gdm5OBmE5CQZtZ3OGp9fvMWxqm8vw6fX7oZmEpDWVGCI6CxhYOdgGZwysrpnCcO/MNQYGBgYGLn4eBiUzHQaXjFAGdm5OuBpBKVEG00BnhmPLtw/uGPj28QvDld0nGA7MXY8hp2ZjMHSS0P2z1zHEBCRERotRunlA0VgTQ+zDizeDvxjl5ONhUDbXYXBIDsSQu3X04uD0QGhLDkE1H56/YTizfu/gjwFs4PnNBwwbWucw/Pr+cwh44P9/hl8/fkKaErceMtw4fI7hzonLg7spgVyRjbZGRz0w6oFRDwxvD4yOzI16YNQDox4Y9cAI9wC+SWSGITDdOjyS0FCMBZibh08mHkqxgOzW4bXYYygutwEAQG+KsRqA9woAAAAASUVORK5CYII="
  },
  {
   "id": "Microsoft.Sysinternals.RDCMan",
   "name": "RDCMan",
   "cat": "Microsoft Tools",
   "desc": "RDCMan manages multiple remote desktop connections. It is useful for managing server labs where you need regular access to each machine such as automated checki",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACDklEQVR42u2aQU8TQRTH/zNQNyyxQVpaFAMl2mqaQgOiJBKJGi4ejQnc+B5+Ar6FdyBcSDx4MCYlkFRTEkJTQApRhARMN9JWti7TbjlVWTatRA/Ma+Yd39ts3u/935vZ7AxDA5udWahCApt6/YrVizGZE78MCKOQeCMQTi35i7lyEDdOrfoXVSCvAKNYfVcLKQAFoAAUwJVZ6/++4OGLYfTHQ3XjdsWGsASKP37C2DfwZX0P+VxBHoC/StzCoekaNF2Dv8eHyKMwNla2kF7K0GwhxhiiY/fRF+uVV4HE3DIOd4/AWzi8vusYfBZDd3/Q8Uxk5C6+pvfkVsCu2Dj+nkdy8RPsiu2I3ejuAOOMRgtZpVOYBdMt/7VWQjPAnNUuizLEL0EDQNM16N42hy/3zZB/Ga0Ncfz5ADj/U6uqXUVmeVNegPHJsboxYQl8fJtC7sCgsZGdt5PjEyTmV1A0ijS/hdo72jEx/RTBUEDuT4naRqZ72xB+cAf3RiO/Yx7Ng8cvR/HuzXuYeVNuBcxCCWsf0simdhx+j+bB0EScTgutJzKwSqcOX0/4Jny3OmkACEtgK/nZ5Y+NR+kMcTa1C8u0HL5gKAD/bR8NgLIoYzO57VbhSZTOMppd3XGpEOjrQlevX/2ZUwAKQAEoAAXwbwCNDpFB4Li1OVqIogq1nJtniCmpcD7X5rrsQfG6zRmWLLK1h1KntQAAAABJRU5ErkJggg=="
  },
  {
   "id": "Microsoft.Sysinternals.TCPView",
   "name": "TCPView",
   "cat": "Microsoft Tools",
   "desc": "SysInternals TCPView is a network monitoring tool that displays a detailed list of all TCP and UDP endpoints on your system.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAzElEQVR42mNkwANam9b/ZxgEoLoukBGXHONgdjgxHmEcCg7H5xGmoeZ4dLcyMQxxwDTUQh89FoZ8DDAOxdDHSEKjHhj1wKgHRj0wYICFEs3ZeW4M/PxcFDng/LkHDNu3XhhNQiMzCU2dtAuruLunHoOxiRKK2JpVJxlu3Xw+GgOjHhj1wKgHRj0w6oFRD4x6YNQDox4Y9QDD6MjcaAyMemDUA6MeGPXA4PAAvklkhiEw3To8ktBQjAWYm4dPJh5KsYDs1uG12GMoLrcBALkJOj82iI7EAAAAAElFTkSuQmCC"
  },
  {
   "id": "Microsoft.VCRedist.2015+.x86",
   "name": "Visual C++ 2015-2022 32-bit",
   "cat": "Microsoft Tools",
   "desc": "Visual C++ 2015-2022 32-bit redistributable package installs runtime components of Visual C++ libraries required to run 32-bit applications.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACYUlEQVR42u1aPW/TUBQ9fomJXEIbVaVJioNUKgEFWkgGUFWhCNEw8xOQGJlZujMxMPEj2BjbUlVECDHQQqoKIoYgYactNYEEFOqS1HYHhNpnO06EwPaL3t187Svfc++57x1/CPCwp/n7FkJgt4sPhU7nhDAn3gsQgYXEvYAQ1pK350rAuBHWqm/vAvMdEFisvoNCHAAHwAFwAIFZ9G8Drz24g9TsBcr34t5jfHv3yTNOOjmEwpN5CORQhn2vbOP53Uf+dkBZXHX45EKua5w8l6WSBwB1YdV/Cu28KqP1Y5fynboxDSFCugI4apZhorr81n8AZtvA5so65Ts2dBzJq+c6xgyOpzA4kaZ82usP+FVvBjPE6uKaC42ynavvQjFlYS24VaheVtBUNMqXmr2I6EDMRXUJkG9eoVztpo7PL98Hu4yqS2+o40hMRPr6Jcd1I9PjkJIJyre5sg6zvR88AMukBW3GhSryrVxPFPQdgK418LVUoaudm0Bs+MThTcQIxvJT1DU/q7Wue4ZvO7Fiq6RACMX35MwkxLjkGRMogK3iBoy9VsfVKDNno49lQV0KEQBjr4Wt4gblS5yVET89CjEuITlznjpXK32EvtMIl5hzG8hMIYux/BSIGO0qQ3wXc3arlSrQtQak0QQlG3a1hqNb27ZuhaIDlmmh+ozWNAPpYYxcPuOYl329Fc7nAaUHVan+o9XnvwBoql9QL6uee0bNtmeE7olM9RhQt107dAB+6xvDF/rwN3McAAfAAXAAHADx+ogMBj639geFWOzCn5z7Z4hZ6sLRXPvrZw8Wf7c5ABtx4fqP0ppSAAAAAElFTkSuQmCC"
  },
  {
   "id": "Microsoft.VCRedist.2015+.x64",
   "name": "Visual C++ 2015-2022 64-bit",
   "cat": "Microsoft Tools",
   "desc": "Visual C++ 2015-2022 64-bit redistributable package installs runtime components of Visual C++ libraries required to run 64-bit applications.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACaElEQVR42u1aPW/TUBQ9dpKikqqo0JQOVAQQLLQVoLYJhsRN2oGJv8GAhBALAwMS/4OFgR/AhMiH00T94EskAdEWBAxpGOJKRWqrWoojMyBob5zYFXFjv+i9zcd+1j3vnOt7n20BFuP2rTkDHhgvXmaEducELwd+GCICC4FbERFZC745VhGMD5G11W9WgXkFBBZX32QhToAT4AQ4AdeG/38nPnr8BDNRiWAPH9zD2upny3mnhkN4+uw5BGG/Dfvx/Rvu373TXQWy6VcmTE7O286TE0kSfLt7HTmBt69XsLO9TbCbcRk+n8+GwBw5bjQayOey3Seg6zryCwrBBgdP4NrUdNs5Z8NhhM+dJ9iH9+/wa2vLnSRW0inbFbazWCf26ZjAl/VVbFQqBItcl9Dff9zcdAkC4nKSYLu7O3izsuTuYzSXpSr09R1DVLphuu7y+ARCIyMEK+QU1Ot1dwkomRQMgza0sy2s0gpTMin3C9mmquJjuUiwyStXMTR0cr/Y+P2QYnFyzc9q1bZmdK0SZ1M0EUVRRGw28e94OhJFMDjgaPI6SmB5sQBN06hlDjyN5AS1j2EYptxxlYCmaVheLBDswsVLODM2hmBwAFMzEXLuU7kEtVbzVjOntGotEvOQYnEEAoEjsU9HzVzzKJeK2FRVDIdCpKipas2k1lKTWp5Q4I+v0wQ7PTqK8YlJc77s7XlzP3AYaygO2sdxAtWNCr6ur1nWjHKp6O0dmZUKraq25wjkFxTout6WAPibOf5WghPgBDgBTsBJAlYfkcHA59besBCLKvyNuXeSmCUVDsbaWz97sPi7zW8rYODOBgd+4wAAAABJRU5ErkJggg=="
  },
  {
   "id": "Microsoft.WindowsTerminal",
   "name": "Windows Terminal",
   "cat": "Microsoft Tools",
   "desc": "Windows Terminal is a modern, fast, and efficient terminal application for command-line users, supporting multiple tabs, panes, and more.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACyUlEQVR42u2aQY/SQBiG3ylliywsQmFZoID6E0z8DyZ79Ud4WS9782K8+B88GS+evHswXryZaIyJyV5MNtCysNkWiGxhF9jWgxY7w1DZ6sTtpnOi00n7Pe/7zTcdWoKA9uTZaxdXoD19/ICsOkeucuDrgJAoBB4EIkUteDZWCRFvUtTUZ12IvAMkiuovpVAMEAPEADHAf2vyugOzmRT293apvg8fv+HN2y9LYwv5TTx6eJ/q6/aGeP7iHffa+3u7yGZSi+PD1glevnr/bx0YnZ5hMLSpvka9yB3b0Jb7y+UclA2ZC+sPHgDauikmhdgL72znoCjJZYC6unwjQqDVVM7YZdi2IQigpVv0Mk4I6rXCWg6sAmsyYx3Xhd7pC3KAo0yTUTB9Q4GqZhfH09k8EIx1oHc8xHQ6FwNgWiPY4/PAABp1ldolffp8uPitVQtISL9vuZlWoBYyTJpaYsto26BvUKvkISckrsqDoY2vB8biOJlMoLJzc6V7l83/cADMRJblBKqVPDfP24aFbm9Ap5HvPHcCC3eAU+K8QJIyrXBbN+E4LgzfpPQ7xDrQH9g4tc/EAnSPh5Si/kC0Gp3jHqwf2nNA2ZBRLudC1//QAKyiAFDXVBBCKHXHkylMa/Sr/JpUlSqqWdQ1FRIhf5X/oZ+FWKVSShLbpS0m/014Wz3jqI8Lx6HSiFdS2QIhDKDFsfpWowStWuBOxtnsAt3ekEojdlGzx+cLx4QDGEd9OA69lb539w71WMG65D++3SyhVqVXcD2E+qEBfio6oPqKvtV3NqcVZ13LbaWRlBN/dFXofqAVUK87TM57+e1eYoEUDhBUMXhqTiZTnJjf13ZUPIC+WtFVq+mqOs+bU8IBxhN+1XBcF0bHWtuZsPU//mcuBogBYoAYIAYAACnoJTIi8Lr1eqRQFF3wYr4+kzhKLvhjvV4fe0Txc5sf0H5AKP9YTQ0AAAAASUVORK5CYII="
  },
  {
   "id": "AIMP.AIMP",
   "name": "AIMP (Music Player)",
   "cat": "Multimedia Tools",
   "desc": "AIMP is a feature-rich music player with support for various audio formats, playlists, and customizable user interface.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACSklEQVR42u2azU8TQRjGn+ku6UJLVKQGBC9+FiKtCpW2rG23tPHGX6AXw8mTN/8QE+9GExOP3ryJ1cAWWiAaMYLRg0qMigke2qyS8VTDbHcXorU7U2dOu+/s7L6/eZ75yO4SeJTLV2coOCiP7j4kbnWE58T3A0JESNwLJCBa8vZcAxC8BETrfbsKwitAROz9JgtJAAkgASSAb0Vt9Q17Q2Hcv3UHqtp869mb1/F+8wPfCmSTGcfkAaAwZfBvoeKlvGvdtG6AEMIvwPDgEM4cP+VaH+nrR3w0xi9AUWd7/+fODra/b/9TG7UMgBACI51lYpXnVcyZT5mYnkihW9P4A4iPxnDkcISJzS2U8HihxMS0oAZ9Is0fgN0almVhvmri5foaPm99Ya/1GOi+AGhBDXoixcTM1SXU6nVQSvHEZqNY9GyTWr4C6IkUtKDWZB+n48Z4mZ7K8QNQsM0+tXoN5ZWl3+ev327g46dNzza+AUT6+hEfGWNi81UT1g+LVcRmo6GBoxg5GfV/L+S0uubTOeTTuX0oZ2Bt45W/CvyNl7OTOrrULv8AoidO49jg8B+3D4fCSF646J+FCjo791NKceXGNXz9tuX8MEXBg9v30NPdw2w/SuVn7VdAVVVkkxkmtv7ujWvyjb1R5cUKExsfO49DBw62H2DyXAK9oTC7eC2X92xXXl5kzhVFgZHKtB+g6DCPm7vmfleA1QoopS1bE+SbOQkgASSABPjPAbw+IkOAz62dYSERVWjk3DmDWCQVdufaWT97iPi7zS/u769bgNa0KAAAAABJRU5ErkJggg=="
  },
  {
   "id": "Audacity.Audacity",
   "name": "Audacity",
   "cat": "Multimedia Tools",
   "desc": "Audacity is a free and open-source audio editing software known for its powerful recording and editing capabilities.",
   "icon": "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"
  },
  {
   "id": "BlenderFoundation.Blender",
   "name": "Blender (3D Graphics)",
   "cat": "Multimedia Tools",
   "desc": "Blender is a powerful open-source 3D creation suite, offering modeling, sculpting, animation, and rendering tools.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAErUlEQVR42u2aaWxUVRTHf+/NPGafTpepkDYuuLQ0GiggCgaMSgSpUqyRpYGYuhAMLomAMTGtHxQ0xA+CUcESZCkxLOFDYyEpxiaA2lQQNyoaCVvDUqCdvTNv5r3nh9G2r6VNITNDH+n9Nvfde+f/P+d/7znnvicwSLtY7dIYBm30+0FhoGfCcAY+FCKCEYAPRkQ0Gvi+WEUM3kSjWb+vFwzvAcGI1u8noRECIwSGKwFBwOwtQrTnpO0vzOnE71mwDUtJOVoiSrDhbbqObjGWB0x59yYdYbbiLl+Pu2IDgmQzDoHOzWXIpw51/7ZNqCRn2UHM3mJjEFAjV+ncWk6keWOPZr1F5Cz9Duv9FQY5hdQEwX2rCNS/CUo8KSmLk6z5W3DPXYdgGpX5TSw6vLjK1iIVTLqueZqaQDBJPZKaXIU5vwTfrhdQA+czl0q4KzZgm1CZOieFr+Df8xLyyabMSEhpPwFa6lIo0ZFH9pK9OGasyFwyJ9pzESwu/WKSDdectYwa+6iuP3HxN7qObkM+04wWCyBIdqTCSdhKFyPdMVU3Nnz4E0KNNZnPRk05Y/Es3I559AO9tKEQbKwm8uPnoKnXnGcdvwD33PW6+ODf/SLR3/dkLhJbxj1D1rNfIFjduv7AvlV0tWxKbtiJS7A/vAyztxgl3E7szwbCTWuI/roTLRbEs+hrEJKlruupj4j9tR9NDqf5GBXNuGatxrOwrh/4+NnmbvCuWR/gnvdZ0jsmCZO7APtDS8l55VsEaxaxE/uIHt/bs6wzH+v4hemNA6JrDNlV32B/5PVuy/VuXT/XJaWVezf2aa9dW3a59+CYtjw5/tgOvbTGPZ0+CY26awZZz29GdOYPOCbR3gqAVDARhIHtJBVO6TnZegMbMz4NBAQBx/QVOB9/F0RTT4CSw2hyWE/ov4Clhi4PHgNCl3Tjuz1sy06thERbNp7KnThn1ujAK52n6aidiRK80MeyDwIgnz5E4tIfA6BXiLTU6sZ3GyUeSR0Bc/44cl49hKVotq5fPnWQjo2Pkbh0HNV3TvfMPuVlBLMFVAVf3Xzi51r6JHod+HdXEW87AoKIfepyvQQv/506Cbmf+xKT53ZdX6SlluD+d7oTNPlkE5ZeG8+UfSeuso8J1L+B4m+jo3YmUsFEzN5i1PBl5DPfo8lJKzufqEYqKNUb558DqQtk+TXtCGZr0rWKTLBhFV1HvtIvZM3Cu6K1X3SOtdYTaFiJGrx4TVk6Z6/GVrpYL59EjKvrSlH8banxQKixGsf0t1A6zxBsrCF+trl/phn1E2pag2v2h/ogVzKXvPueJHaigfi5n1BD7YiOPKTCyViK5iBYnP3Wivzw6ZDAp/5iSxDxLNqBpbjshpeQTx/Gt3UemiLfhIJGU/HvqiLWWn9j4E824dsxf8jg01KRaYkovp1LCDasRIv6hzZHDhM68B6d2yvQYqHhczcqWLOwlVZiKSlHKpysLx/VBPHzvxBrrafrWB1q+Mowv9w1SZictyHac1GjPtTAheuSyk252NKXcXEUf9uQT5eRu9ERApkiMNhLZAzwuvXWkJARvfA/5ltnExvJC72x3lofexjxc5t/AaRtv8EXENw7AAAAAElFTkSuQmCC"
  },
  {
   "id": "calibre.calibre",
   "name": "Calibre",
   "cat": "Multimedia Tools",
   "desc": "Calibre is a powerful and easy-to-use e-book manager, viewer, and converter.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAD7ElEQVR42u2aXUybVRjHf28/6Wj56igfLVKGgwqbnTjEZOASUEymbtfqvFAvDJeLMV66C730yphwY+JHnMlMnNHoomiMMdOwTQyrIC2VwNoFbGG046P0431fLyYHukJD3LB9iefqec77vMn/f57nnPOc5xyJPO2JL95TKYI2dPJlabtvUjED3wkRSQvA8xHRaQ38nVh1aLzptDb6d3pB8x6QtDj6OSGk5WbY1dGRJI7VNvK4634O22uxGk0kMmkC8Xk+nxrn0txM8RLodLgYaO/CZS3P6rcYjHjtdXjtdZybHOX9iV+Li4BBp2Og/VGecXtyvqUVGaNOL/RnD3q5Ggnz+82/ioOASafnjc4+Oh0u0Te7usSFqTEuzc0QTazQWlHN2c4+7CX7kIBTTW3FQ+CMtzsL/Pmgjw/8I6QVWfT5Y1E+9I9wxtsNQEd1PRKgFppAr7OZPlez0AfHhvlsamxL25vJhJBLDSaMOj2pTST/82XUZjQzcKhL6N+Fg9uCB2jYNLEDsfl/Df6eEXiuxUu5qQSAeGqNwbHhvEtrf8NBof80O13YjazKbOHpxgeEfm5ylFup5Lb2z7ccwW2rBCCRSfNNKFBYAk+5PZj1t5fGxWSCr6YntrU90djK6ZaHhP5J8Fpesrs+iSWg37URDhevB7aMZ4vByEuehznV1Cb6ri3M8WnQV9iduLncTs0+a9bkLdEbaLBWIEngsFh50F5Lr7OZMpNZ2E0sRjl75XtkVSksgaPVTiGHV+KEl+M84nDxZlf/lvYq8PXMBINjwyRlmYInc55Kh5B9C7d30+QWIaSoKpcjIT4OjOKPRYsnG11fTQD+jC+I2H7H9wtuWyVpRWZ6aZErkTALa6vFlU5LgMNSmpXzAKiqypfTfxT/gcZiMGLQbfweT61p60Rm0uuz9IyiaIuArKg55wBNEUjI6awU2GY0a4tARlG4tSnuayxW7VUl5laXhdxoq9AegUBsXsje/XXaI3A5EhLygbIqWiv2a4vA1cgNIomNMHrRcxRph3vIq95ueurchSUgqwof+X8Tekd1PS+0duT951BVDe8+dpIn72vh9Y7jmHT6wtaFvg1Nctx5QGSmp1uO0FRWyfmgj0BsHllVKDeV0F7loNfZTE99k/BSSs6QucuU+p4Ud21GM28fO5GV3K3nRSlFESe2zS2WXOOtkR8YnZ8tfHF3KZ3ktZ8v5hSoJEnKAa+qKkPhIK/8eOGuwe9Keb2t0kFPvZvDVbU4S8so/aege305zkj0BkOhIOGVePFWp8cXI4wvRv6/H9gxgXyXyGjgunVv3FJq0QvrmPeGB7Tmhc1Y99ZjDy0+t/kbCqVwEMuBllUAAAAASUVORK5CYII="
  },
  {
   "id": "File-New-Project.EarTrumpet",
   "name": "EarTrumpet (Audio)",
   "cat": "Multimedia Tools",
   "desc": "EarTrumpet is an audio control app for Windows, providing a simple and intuitive interface for managing sound settings.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAA1UlEQVR42mNkwAPWTiv4zzAIQHDWBEZccoyD2eHEeIRxKDgcn0eYhprj0d3KxDDEAdNQC330WBjyMcA4FEMfIwmNemDUA6MeGPXAgAEWahhi5BDOoKBpQZKee1eOMFw4vHY0BkaTEC5wdOtMhpePbozGwKgHRmwesPZOxyu/ZX4Nw68fX0djYDQJjRajox4Y9cCoB4ZmRfb10xuGnUtbR2NgdGRuNAZGPTDqgVEPjHpgaHsA3yQywxCYbh0eSWgoxgLMzcMnEw+lWEB26/Ba7DEUl9sAAClqRxaWt6HPAAAAAElFTkSuQmCC"
  },
  {
   "id": "AdrienAllard.FileConverter",
   "name": "File Converter",
   "cat": "Multimedia Tools",
   "desc": "File Converter converts and compresses files from the Windows Explorer context menu.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAzUlEQVR42mNkwAPcV6X/ZxgEYGfYTEZccoyD2eHEeIRxKDgcn0eYhprj0d3KxDDEAdNQC330WBjyMcA4FEMfIwmNemDUA6MeGPXAgAEWahhSaBLL4K5oTZKezXcOMEw9v2I0BkaTEC5Qc3gyw5kXV0djYNQDIzYPtNjm4pUP21TC8Onnl9EYGE1Co8XoqAdGPTDqgVEPjHqAYXRkbjQJjXpg1AOjHhj1wEB5AN8kMsMQmG4dHkloKMYCzM3DJxMPpVhAduvwWuwxFJfbAABMhkChatONBQAAAABJRU5ErkJggg=="
  },
  {
   "id": "PeterPawlowski.foobar2000",
   "name": "foobar2000 (Music Player)",
   "cat": "Multimedia Tools",
   "desc": "foobar2000 is a highly customizable and extensible music player for Windows, known for its modular design and advanced features.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADYElEQVR42u1av0vzUBS9CQVrUUmxWkcVEQsRXPQfEH+AiCAaLFQEsd0cRAddSpeuzkWHDp1MQVHopO7dRIhY3W2irS2kgw7F49TwxbSKbWqT8l3o8s57zTnv3Xffy71h6HsDWcOY3wJWIf4jX8YmxGvyZm1IXseVJZsba8PZ162C7VeAsensU9vtAVNsY2ODOI6riff09FAgEGjKZjDld3Nzg/39/Zr4wcEBbm9vYeYzTRMwNTUFAFAUBU6n04B3dHQgm80CACYnJ60n4Pj4GBULBoMGPBQKafjR0ZG1BHR1dUFVVY3gw8MDWJbVcJZl8fj4qOGlUgnd3d3WERAMBvHVlpeXNXxlZcWAb21tWUdAOp02EMxkMkgkEkgkEshkMgY8nU5bQ8D4+DjqtYmJiYYFNHwOhEKhusdubm629hxwOp0oFAp1r0ChUKgacv9sBRYXF8ntdtc93u1208LCQuuuEmtra0REVCqVfj1WVVXdf7TEhWRZxu7uLogIPp8PZ2dnP7rN6ekpfD4fiAh7e3t4enpqTRQaGBgAAMzNzenaw+FwTfLhcFjXd35+HgDg9Xr/XsDIyAgAIBKJGLBYLGYgH4vFDP0ikQgAYHh4+O8FdHZ2olwuQ5ZlcBynw1wuF2RZ1shns1m4XC5dH47joCgKyuVyo5Gofv+7vr4GAIiiCIZhdFg0GtUERKNRHcYwDERRBABcXV217iSenZ3VSMbjcTgcDg1bX1/XsEAgoLU7HA7E43ENm5mZae1VIplMamQkSYLf7wfP87i4uNDaz8/PwfM8/H4/7u7utPZkMtn6u5DH44GiKL8+hXO5XKPRx7zbqCAIVUmmUimkUqmqmCAI1nojq2zKihWLRQwNDWFwcBDFYlGHiaJo2huZaXkhj8dDkiSR1+slIqKdnR3q6+sjAPT6+kqHh4dERJTP54nneXp+frZeVmJpaQkAcH9/j9HRUby9veH9/R1jY2OQJAkAsLq6ampWwvTMnCiK1NvbSwBoenqaiIguLy/p4+ODVFUlQRCsmxf6LiqZGHWas4mrudK/ZrbrNFXA16h0cnLSLPLNE1BxpVwuh/7+/qYJcDQra5zP52l7e5uIiF5eXv7XB9q6PsDYucLUNhUaO64C03Y1MsZus9+WH3vY7nObT/Fo3Vy4p+0IAAAAAElFTkSuQmCC"
  },
  {
   "id": "GIMP.GIMP.3",
   "name": "GIMP (Image Editor)",
   "cat": "Multimedia Tools",
   "desc": "GIMP is a versatile open-source raster graphics editor used for tasks such as photo retouching, image editing, and image composition.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEgUlEQVR42u2af1BUVRTHP2/37bK7sqz8DJBVATMcg1SUZLAQJRuTGabflBKVijoOmUaTM5XaTJqmluk0zpg5lM5UykyNP8swRHFsB0cFJTZjFZEAdwUEFkjWt9tfbSasGbQ7PIfz15t7zznvfO8598y5516BO9CcZ6e7GAC0a88RwdOcMJANvxsgghwMvxMQhdyMv91WBTInhdxW/3YvyN4DghxXv0cIDQIYBCBzAFlzcvH318sTgD7AwPTHMggOCfM9AD8/Tf9SoCDwau5SNFod/nqD7wE89dxLaLS6PskqlSJzFyxjYtIUAHS6Ib4HEGWM5vX899BotP9JLjpmNCvf30zqtJnuMZVa3ScbxP4AUCpFxsaPZ9XqLRRs34y5qsIjr1arY9yEyTwydQYPJiQiCMJt4aTwPQBRFHE6nfhptCxf8SH1dbWUHivi4L7dPXjVaj9eyM4lMCikV13STYd3Qygi0sj4xGQMQ4PcY9ar9by5JIeli2fz2sIsOjrsdHff+DvD6A1kPj2bpORUWltbOLhvj0f9nZ0d3vNAWvoshgYGY22sZ+1Hn3P0yAH2fLWDbwt3YrM2kpwyDX2AgYLtn2AwBLrlFuYtJ2HcJAA2/NHF73WXPf6j9Xqz9zyQkZnFd4U7OXG8iN9+PU9GZhbzFuW7vfHy/CVkv7IYUaUiPDLKLRdgGOr+9tcbiLhl7lZyuVxYrzb0bR8mjI1Z9W9Ms3MWERgcSuQwI1OnP4FSqWTEyFhCQ8MpMx3nck01lefPkJySxuSUNEpLDuNwOKitsRAaFkH5GROlJYeZtzAf3RD/Hvpt1gYO7N3tvXJ6zfptGEfE9DrX1nodS7UZ4/BoQkLvA6DuSg1f79pG5bnTIAjEJySSNWcBkcOMveooKf6e7Vs3eA9A+uOZ5MzN81o5sXHt25w9bfLeHigu2s8vlWf7bai9va3H2DVbI+fKT3m3GpUkiY/XvcuJYz/icvXtACdJEpbqKoqLDvxjvPCbL5AkyXdHyuCQMMIjoogdFceTz2QjqlQ9eG46HNhsjTQ3XaO52UZb63U6O+ykPJqOKIp02O0Yh0dTUV7GpvUr+7wo/T4Th0cM4/kX55OYlNKjNOg117e20HTNSkzsA1ypvcTWLR9w5fLFfoXlXaVRjzFtb8d08ihlpuMoFAJh4ZGo1X4e+TUaLSqVmkP7C5kwMZnUtJnY7W1cunhhYHQlRFFkdFw8cWPiiRoeTVBQCAqlEkmSsDbWY66qoOznY9jt7cSOiiNv2QqCQ8IoPnKQgs824XQ65dVW8dcHMDd3GRMfnsIpUymfbl7NTYfDdyHUX+ruvoHp5FFqayykpc8i/qFJtLQ00dxkw+VyyquxpdXqeOuddcTePwZzVQVrVr1xV9lpwLRVuro6aaivAyBuTALRMaPl1xcq+emQe9VHjIyVHwBzVQVf7tiC0+n0WDz+r0dKb1DRD3u5ZLnAlNQZ8gQAYKk2Y6k2D/ZGBwH4BMCdLpGRwXXrvRFCcvTCXzbfO5tYTl641dZ767GHHJ/b/AkoW5nAgKhKBAAAAABJRU5ErkJggg=="
  },
  {
   "id": "HandBrake.HandBrake",
   "name": "HandBrake",
   "cat": "Multimedia Tools",
   "desc": "HandBrake is an open-source video transcoder, allowing you to convert video from nearly any format to a selection of widely supported codecs.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAA0UlEQVR42mNkwAPcIv3+MwwCsGv5JkZccoyD2eHEeIRxKDgcn0eYhprj0d3KxDDEAdNQC330WBjyMcA4FEMfIwmNemDUA6MeGPXAgAEWSjQXpuUweDi4oohVdzYynLl4Dqv6hLAYhsiAUBSx3hmTGHYd2juahEY9MOqBUQ+MxGIUG2gtrx+NgdEkRAkgtSYeTUKjHhj1wKgHRj0w6gGG0ZG5UQ+MemDUA6MeGPUAuR7AN4nMMASmW4dHEhqKsQBz8/DJxEMpFpDdOrwWewzF5TYA+fQ/22y0t+EAAAAASUVORK5CYII="
  },
  {
   "id": "DuongDieuPhap.ImageGlass",
   "name": "ImageGlass (Image Viewer)",
   "cat": "Multimedia Tools",
   "desc": "ImageGlass is a versatile image viewer with support for various image formats and a focus on simplicity and speed.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAArklEQVR42u3asQ3CMBCF4TuLVbIEvTuyQxYIM3iU7AAlK5AtmCOpIoFRLBqEn/mvTCTrfT67se1WqFM/LVZBXS+D7/3zmoN/AnGF4CVIUAufZw0mXkFt9vMuyHfAFWf/bQkBAAAAwM/q8I1Bz+PRYuxevqV0s/v8oAMAAAAAAAAAAAAAAAAA0AyAkzkAAAAA+HNA6RLZBK5b21hCil3YMreziZW68Jy1rcceis9tVnFyMlxeLAucAAAAAElFTkSuQmCC"
  },
  {
   "id": "IrfanSkiljan.IrfanView",
   "name": "IrfanView",
   "cat": "Multimedia Tools",
   "desc": "IrfanView is a lightweight, fast, and free image viewer and editor. Supports multiple formats, batch processing, and powerful plugins.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAsUlEQVR42u3asQ3CMBCF4TsrG0WZIaJLwR7pUiVdKoagYIlMkQEQw0CFBI6waFD8zH9lIlnv89mNbbdEHcbhbhnUMp/80z/POfg3EFcInoIEtfBx1mDiFdRmP+6CfAdccfY3SwgAAAAAdqvqF4P23dHaunn7Nl3Ott6udAAAAAAAAAAAAAAAAAAAigFwMgcAAAAAfw5IXSKbwHVrGUtIsQvPzOVsYqUuvGYt67GH4nObB6kxMlxnnl84AAAAAElFTkSuQmCC"
  },
  {
   "id": "Apple.iTunes",
   "name": "iTunes",
   "cat": "Multimedia Tools",
   "desc": "iTunes is a media player, media library, and online radio broadcaster application developed by Apple Inc.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAE2UlEQVR42u2aS2yUVRTHf+d+03boPBhqKtPSYJ9QKa0BlmyMCSTEBDfuiFGiJiSsXEmMxIXGmLghcYEujBiDuBUTHxgTN8SF8mh5lr4jtFBCp8xMy5SZ7x4XH1L6mOnXcQod4k1mMbnzzfmfe/7neT+hwMruO62sglVxfKfk25PVDNyPIlIOwAspYsoN/HyshjJfptxOf74Vyt4CUo6nv4BC5bwCpYttBumKIVtjSHMYqa2CaIW3l86htzPoQBq9MIn2TELWrhIKhQKYl+sxL8XRG9Po+YQHdPQepLJepglXIHVrkNYwsq0GiQexv93E/jQK0+6TU0B21uLsa0S7E9iTN9Cxe/6e21CNeaUB6ViLe2wQ/fPOY1bAEczrzUjHWuznfWhfqjjhm6OYA23omQnst8Ng9TE4sRGcg5uQeBD3cHdx4AMCz1ShvUncw91IUwjnQFueyqzEFjCvNSEbq3E/vQL3fThipUGeCyGNYWgKIY0hZEM1GCG3/w/IKVQanEMd6EAKe3x45aKQ7KjB7Kgh9353XvCyPoh0rfPANoWR+jXgSF5rgsJ9i3vkKoEPu9ArSfTsxAooEHRw3mjGPdoH6Vx+C73TjjRU+zyRRxRLZnG/HMB5q5XcxUl/1l2OD5hdcbQ/hV6+uyRl/Jt07lftmURHpjC74iV2Ykcwu+uwJ28sG9TDZdXLE6dvY38czfu4/eE6Znedb4f2RSFpj6KpLDqU9sEK8cCO3oOhNDo0hQ6n0ZFpmJlNWmZP/aLP67UUmrXI5ih6NVkiBTpj6PmEb1q4H19aWniBmK/nEp5MHwr4opA0h9H+tH9uF3DyWZQFtvpTSFO4hD5QG4RbGd+JzldG1QK/uZWBZ6tKp4CEHDSd9R9Z/BaaeXTQdA6pDpTQAjovZi8V21WXlwMWlVfCMKrpHBIOlM4CjnifPIpKOIBO5ShdJh7PQDwI16d95QxdzAfEqz5lcxTpjBU+4fVBGJ8pnQI6lEZaI+hfE0uffkDAnafAGgfnUAfS4i+ySEvEV87xT6ELd5HtNXmjjmyNYV7diHO4E6ocyM3lkHlx/eLg87iKbFvntZ0ls0BvEgk6nhX6U3PqHue9DqQ1MveBnC5ZXmhvctG+WNoiSKVBryVLGIWsYk+NYfZumCtse81C8MqCStL+fgsdSD/c18t3vap2MUB7G7C/jBVMdEWV0/bXmwR21yFb16IXH1Sk7kIp+vfUwkQ27eJ+0APhAMzYvBMJ6Yp5zdJnvSvQUs64uMcGcd5uhYg3LtGzE55jq0cb7ZnEHuktXGLkG6dEK3DebMH9atB3L1BcS7mvEWmJ4H5yaVZQpfF4X0RTDkCVg3NoC3otiT0xsrJNvT0xAndmcN7d4lGCB5wvFnykwvuv8Qz2uxFWfiphFfdoHzo8ReCjF5Dno8XPdNqjXh88kML9ot+34/730aJV7DdD6NUkzsFN6JUk9vvrqJ9MDcjGaszeBqQ9ivv10BMYbM1r9s2eeq9nvp1BzyTQgZQ3pZtyvRwQCiDxoBfjt9UgtVXYU2PYn8cg466S8XpAkM6YFwqbw0ht0ItWqpDKoeMZdPDBcPfi5MJk98Sn0zlFzyXQcwn4/35gGQoUukSmDK5bn45bynK0wr+Ynw4LlJsVHsX6dL3sUY6v2/wDNyce73oelCMAAAAASUVORK5CYII="
  },
  {
   "id": "CodecGuide.K-LiteCodecPack.Standard",
   "name": "K-Lite Codec Standard",
   "cat": "Multimedia Tools",
   "desc": "K-Lite Codec Pack Standard is a collection of audio and video codecs and related tools, providing essential components for media playback.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACIklEQVR42u2a3UobQRTH/xuSrPFJCn5WCdZLpdpqVo31FapVa2xsArUfNGYVo1axGCuBaAmKH1hTG7QVRFrQRq0Kvod9BCeMV6KbiTHixc6E+d/tmWU4vzlz5uzsjIIsqql1U3CgP79/KDe1KTw7nguIIoLj2UAsojmf7qsFgssi2uinR0H4CCgijj4zhSSABJAAEsA0We/bgd//Eo0Njw22/n4dR8enzLvFxQ8wEvqIwkKHwR6LLWN+YdUcgFxVWlqE0PAHOBwFBvvc3CIWl9bMi0AuKi8vQWj4PVRVNdij0QUsr3w3dwrdpsqKMgwNvYOq2g32SCSG1W8J83Mgm5zOhxjU38JutxnsX2a+Ih7f4COJb1JVVSX04BvYbEbnw9OzWF//yc8qlEmPqp3QXHWwWq+6p5RiKhxFIrHF1zKaSe6WBsMzpRSTnyPY3Nzmrw7cJkopJiZm8GtrR9xKTEHF/ZRQFAV+H1utuQY4O/vPQPh83XC56sQAmArP4uDwhIF43dcFTavnH4CcnyMQGM0I0eftRJP2hP8cIIQgEBjF/v4RA+H1vkBz81P+k5gQgoHgGJJJFuJVbwda0uoFl6sQISkE9TH8Tf7LCOF2N/JfBwhJQdc/YW/vkGnr9bSjtdXF/5aSkBT0wXHs7h4wbZ6e52h7psk/cxJAAkgACSAB7g6Q7RAZAhy35scUEjEKlz7nTxKLFIXrvubXZQ8Rr9tcAPyCssWc2ZE4AAAAAElFTkSuQmCC"
  },
  {
   "id": "clsid2.mpc-hc",
   "name": "Media Player Classic - Home Cinema",
   "cat": "Multimedia Tools",
   "desc": "Media Player Classic - Home Cinema (MPC-HC) is a free and open-source video and audio player for Windows. MPC-HC is based on the original Guliverkli project and",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAB1UlEQVR42u2aS0tCQRTH/+MjKRXdedEWqaGuJcIWbaMHERUSRFDfos/SvlpU7rTaG9SiRQVGio9F15CSMuTiwou3hTaIV0WkcEbmrObMA87vnDNzZ+4MQR85PV7UwIDs7iVJrzbCsuGDgBAeDO8HYuDN+E5bDeBcDLx5vzMK3EeA8Oh9XQoJAAEgAATAyMQ0zKD5yCH8/jVdfaWSx1XioOc4o3ECG5sxWCwOXdvjwxGeUyejjYDT6YNLCvdsn/EudTWeqRQKBqNDtTED4PYswGZz6+olaQ4Op5d9AEIMCAS39d4PRcH0KlQup2jZ51+F2TxFdbt9Gm5PpGtfZgDSL+e0bDZb4fWtdHiftPU9Yw9Afk1CUUpUb6YRacEs0/qP9yd8fWbYA9C0BjLpmC5t/LPrMJkm/8X7fz6Jc9k4VLVG9VBoB4HgFtUVpQRZvmEXoF5XUMhfU90lhWG1SlTPpGPQtAbby2hzMusPeapaQy4bZ/87UK3KeCve6erzuSvU6wofu9H2JbU1xZFJX/CznS6V7vFdKVC9WLxFtSqzs50eRC4T++JAIwAg/syJCAgAASAABADrAP0ukcHBdet4pBCPUfi1eXwmMU9RaLd1vB578Pjc5geS0pwFBbiLZwAAAABJRU5ErkJggg=="
  },
  {
   "id": "mpc-qt.mpc-qt",
   "name": "mpc-qt",
   "cat": "Multimedia Tools",
   "desc": "Media Player Classic Qute Theater",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAB60lEQVR42u2azy8DQRTHv9NIoyvhhiIp/gCK+HUiqFI/W+IPIJykB4m/RlwcRIStYFPqRxwQK0gQRYRqUkLv7TrtOhl0tREXM82807z3Msn7zHszO7MzBBmktb/DAAOyt7pN0vkIy4H/BoTwEHgmEAtvwafGagHnYuFt9FOzwH0GCI+jbyohASAABIAA+DfJ+Uun6ckpeFzdJvtDNIIx/0TaflarFYuz8yjILzD5ZuZmMb+88L8ZqHRUoKbKmdbvamn/MXimSmi4z5fWN5TBxwxAc30T7MV2k72uuhYVjnL2AQgh8PUMmjPT7wPTq1D49pq2PR1dkGwS1ctKStFY10D1q5swewBLqzJtS5KErvbOb7VPyOfhb2lNZg9gXz3AS/yV6t6eQRBCkCflwd3movaL8CXu7u/YA9B1HQFlxVQ2vW4PbLm2HzPF3CRWQkFobxrVRwaG4fUMUP0l/ooD9ZBdgEQygc3dLarXVDlRVFhE9YCyAl3X2V5Gl9dkGIb5kKe9aVBCQfa/A7HnJ6inxyb7xk4IiWSCj91o6kQ1DAPyeoCf7fTp+Rki0UeqH52oiD0/sbOd/o2M+sfFgUYAQPyZExkQAAJAAAgA1gEyXSKDg+vW7CghHrPwEXP2TGKesvA11ux67MHjc5t33DefYMgnyPMAAAAASUVORK5CYII="
  },
  {
   "id": "shinchiro.mpv",
   "name": "mpv",
   "cat": "Multimedia Tools",
   "desc": "mpv is a free, open source, and cross-platform media player supporting a wide variety of media formats, codecs, and subtitle types.",
   "icon": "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"
  },
  {
   "id": "nomacs.nomacs",
   "name": "nomacs",
   "cat": "Multimedia Tools",
   "desc": "nomacs is a free, open-source image viewer, which supports multiple platforms. You can use it for viewing all common image formats, including RAW and .psd image",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABnUlEQVR42u2azUoCURTH/3e0jSBiiCiSkuIm/FgEtgnKTQ8QfZAP0Au060l6AqOCgkKoldAicOk4MMxiBNtItUhwShuamVZdUkmCtObIPas5987A+d3/OXe4HwxjbK9cduACOy6V2Hd9zM2B/wSEUQh8HIhELfjhWCUQN4na6A+rQF4BRnH0R1JIAAgAASAA/s28v/l4v1DAeio10PZu2zioVPBkGCPvZyIRHBaLA21HtRpum033KOCVJGxls7RTaDWRwEIgQBeAMYadfJ52ES/HYkiHQrRnod0/UGHiAHK7zZ+XwmHkolFaACf1OpwhFRglgPtOB3etFvcXg0GsxOO0auBMlmHZNve3czl4GKMD8GgYqOo696N+P9aSSVqz0Lmi4M2yuL+ZyWDO46ED0On3ca1p3J/3+bCRTtP6D1ypKl5Mk/v5KUypUwV4NU1cqirt9cCNpuG516MLYFoWLhSF9oqsqut46HbpAliOg9NGA2JnTuxKCAABIAAEwMQBxh0ig8Bx62ykEEUVPmOenSKmpMLXWGfrsgfF6zYf0daEV+c4kvMAAAAASUVORK5CYII="
  },
  {
   "id": "Notepad++.Notepad++",
   "name": "Notepad++",
   "cat": "Multimedia Tools",
   "desc": "Notepad++ is a free, open-source code editor and Notepad replacement with support for multiple languages.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABoElEQVR42u2aO0/CUBTH/7fVgQHREKBBRQkaDQ8HDQ4OuvlgVz+CH8BP4eAHIe6KIdFBF9TBBBEQI4RFTdT4oCmhaevkDY9ITCTKIfdM/d+2yfndc85t74OhjW3vxS10ge2ub7Lv7rFudvwnIIyC4+1AJGrON/sqgbhJ1Hq/OQrkI8Ao9n5LCgkAASAABMC/Wd9vXt6Yi2Le729oM0wTO4cHeFHVlucn3R5sLS41tMUvznBeKnVPBGRJwkowTDuFZn0+KAMOugCMMayFI7SLOOT1YszppD0Kxf4gCh0HyD8+8OuAy40pj0ILYD+dRv3vbSwSAaMEcP/2istymevhwSHMjIzSqoFEJg3DNLleDYUhMUYH4FlVkSoWuXbZ7YiO+2mNQslsBrphcL0cDKFflukAfFSrOCnccO2w2bAQmKD1HTjO56DValxPKwotAE3XcZTP0Z4PnN4W8K5pdAF0w0Aye017RpYq3uGpUqELYFoWEpkriJU5sSohAASAABAAHQdot4kMAtutvZFCFKPw5XPvFDGlKNT72luHPSget/kE9syEWAgAFNkAAAAASUVORK5CYII="
  },
  {
   "id": "OBSProject.OBSStudio",
   "name": "OBS Studio",
   "cat": "Multimedia Tools",
   "desc": "OBS Studio is a free and open-source software for video recording and live streaming. It supports real-time video/audio capturing and mixing, making it popular ",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAGb0lEQVR42u2af1BU1xXHP+8tLjjIpsOySzsu8ofajEuETQKdiXUKSxULAzoBElYrYIwZA4hFUNNOa+I/UQtW1ElM1Mw0rKaETIhJwOCYyBKBqgFc+bHGCXHcumwny2MR2TGMFNj+kZamEs1bWRvX6fnznXvP+37vOe/cc899AncQQ+yjXu4DudBlFW6nE+5n4HKICIEA/E5ExEADfytWkQAXMdBW/1YvBLwHhEBc/SkhFMgS5LeVEEUMhjiSjEkYDAZm62ajUqkAGB4extnnxGq10mRporOzi4mJifsjhIKDg1m5ykRuXi7h4eG4XC462jvo75eQJAkAjUaDVqshPiEerVbL4OAg5qojVFdXM3pz9IcjsGTpEso2l6FWh1P7bi0NDSfo/aKXkZGR736ZIKDX60nPSCcrOxP3gJuK8goaGy13TUDx48ifbL+bcCnaUMjWF7Zy9swZNpWUcu7cZ0RHz+HLLy/fca4kSbS2tNLwUQNz585lfcF6FAoF7e0d/xsCoiiyY+fLZGVnUbmnkj/t3sPN0Zusf349NTXv4PXKc+jwsIeTJz/m669HKCwqIDo6+q484TOBog2FZGVnUVa6mQ8/qANg3XPrOH/+PFf/dtVnAF2dXfT29lJYVIBCoaCtrf3epdElS5ew9tm1VO6ppMnS9E0aCwri6ZynaGtru+s4tjRa2Ld3P+ueW0dysvHeEAgODqZscxmffPwJR4+8Nfk8NnYhXq932tnEXGXGYmliy9YtKIOV/iewcpUJtTqcfXv3/9dzXVQUYWFhiOL098TKPZWoI9SYTCb/EhBFkdy8XGrfrcXpdN6SGkGpVLJgwYJpE+hz9PFe7THy8nNlL4isUQZDHOHh4dTV1U/ROfv+DsCvV6+SDXTRzxcRExPDjBkzpujq6+pRq9XExsb6j0CSMQmXy8XnFz+fouvp6eHGjRukpqWSkrL0e22lpqXy6oFXOPqXI5w42cCG4iJCQkIm9TabDUmSSDIm+i+NFhQWcOnSJU6dapyiGxsbw+XqZ2RkhLT0NARB4OLFi1P2A1EUWZ27mrXPPkPz6WbOnjvH9aEhEpMSWbFiOa2trQwPDwOg1+uZP38+77//gX+KOV2Ujo6O87fVH68/zvH64wAkJv6CA6+9itV6AbvdTlBQENHRc1i8eDFHj77F8vQVjI+P/2cFFQpS01LZuWsHxUUbGRoawuVykfCzBP9Vo7NmzZoszL5PPv30ND02G2+++Wd0UToArl27Rn7eGhxXHVPGj4+PU19XT09PDzmmHA6+fhBJkggLC/vhzgPuATe/feF3k2H04raXvhP8t8V+xY7NZkMdofb/RubxeNBoND4ZttlstLS00PtFLy3NLbLmtDS3oFKp0Gg0eDwe/4VQn6MPrVbjsyfO/PUsGk2ET3PsV+xERkbicDj854HOzk7iE+IRBMEnMJIk8dVXLt8OKILA4/GP03mh038ELI0WtFoter3eJzAzZ84kNDTUpzkxMXo0Gg2WfxWLfvJAF4ODg6RnpPsEJi4ujoULH/FpTnpGOu4BN91d3f4jMDExgbnqCFnZmeh0s2UZfuhHD/Gr1GU8segJlEp51WXUnCgyszKpqjLLPvTLTqPV1dW4B9yUbCqRFcfbXtxGaGgorx14ndFReaV2aekm+vv7qXm7xv/l9OjNUSrKK0j+ZTK5uatvOy40NJRd5bswGpPYW7kPc5VZlv01z+STmJRIRflu2YR97gs1Nlp44/AblJSW0Od00ny6mXnz5hESEoJKFcajjz1GyrKldHd183R2DpcvX5ZlNznZSPHGYg4dPDR50rtnbRVBENix82VSlqWwb+9+zFVmVCoVkZFaRkf/gdPpZGxsTLa9/DX5bPxNMScaTvCH32+T3RSYVlul8VQjCoWCwqJCfvrww1itVuxX7Fy/fl32xxc1J4rt21/CtDKHw4cOU1G+22fw025sJScb2bJ1C+oINcfeO0bdh/XYbLbbAhFFkZgYPRnLM3gy80kkSaL8jxU+h41fW4vKYCUmk4m8/FzUajWSJNHR3oHL5aK//5sKNjJSi1arJT4hnoiICNwDbqqqzNS8XePTB3tP2+uiKBIbG0uSMRGDwYAuSodKpcLr9eLxeHA4HFywdtLU1ER3V/f909zl//cD0yRwp0tkAuC69cG4pQxEL/wb84PhgUDzwrexPlg/ewTi7zb/BO54iOlnWt04AAAAAElFTkSuQmCC"
  },
  {
   "id": "dotPDN.PaintDotNet",
   "name": "Paint.NET",
   "cat": "Multimedia Tools",
   "desc": "Paint.NET is a free image and photo editing software for Windows. It features an intuitive user interface and supports a wide range of powerful editing tools.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABmElEQVR42mNkwAPsl7b/ZxgE4GB0JSMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALpQaUmnsyeCvr45T/9/8/w/c/vxjefP/CcPPtc4b9j24wnHx2l+Hf//+DwwMEo5iRkYGblZ2Bm5WdQZ5PmMFNUYfh6punDI1HNjK8+vZpaCYhbRFphn7nSAYOFtbBGQNl+1cxnHp+j4GBgYFBgJ2LwUJamSHX2IWBm5UdrkaaV5AhVMOUYfGVY4M7Bj78/Maw495lhhnn92PI2cmqD50kdPr5fQwxKR6B0WKUbh4wlVTEEHv25cPgL0b52TkZLKVVGDIMHTHkDj++NTg90OUYRlDNsy8fGFbfOD34YwAbuP72OUPDkQ0M3//8Gvwe+M/AwPD99y+Gt9+/MNx495zhwKMbDMef3hncTQnkimy0NTrqgVEPjHpgeHtgdGRu1AOjHhj1wKgHRrgH8E0iMwyB6dbhkYSGYizA3Dx8MvFQigVktw6vxR5DcbkNAOJtih3LTz0MAAAAAElFTkSuQmCC"
  },
  {
   "id": "ShareX.ShareX",
   "name": "ShareX (Screenshots)",
   "cat": "Multimedia Tools",
   "desc": "ShareX is a free and open-source screen capture and file sharing tool. It supports various capture methods and offers advanced features for editing and sharing ",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAFXklEQVR42u1aS3AURRj+umdmZzdk0YRsSIQ8dvMgZQEJUDyzBANYlCdBEa3yoAdBxCrK0oMHL168qOgBi4paZRUHS1EB7xbPZCOgEpOgRdiwycKSxCxJDEkWZqen28OSkM3OLAtMKJbyP073TH/f//f/6h6CNFLz0ajAIyAXP3iCWI2RRxl4JkRINgBPR4RmG/iZWCmyXGi2aX+mFbLeAiQbtZ+yhbJZ5Ad6mQINFTIaqxQsLqYoyaOY4yAwOBAd57gU5Tjby9B9nWPHMgcWF0sodBNousDlIY7WHobD7TrCw/zhbiGJADuWOfBmvYr5bnLX+YYArgxzCAC+eTRl7Eh7HB8f0zCuidknUOSm+PwFF+oWSPe82C1doLOfY0kxhVNJJh4e5th1KIYrI3z2fKA8n+K713PuCzwAOBWClaUSfr9qYCKerLeyfIqDr+agMJfMDgG3k+DLl3NQ5H5wv/f7ZLT2MMw0fdFcis+25YCSWSDw/iYnSvPsC1p+n4zmyyzl+YoSCdvrHPZGofJ8iq1LlZTnGgPOhhk0JsAFIETimcYEiuZS1PtkSBbadCkEXABxA3DM2JG76x043B6HwW0i8GKtkgSEC6AllNDe6jIZqslXQkMc35zR4JsnYVO1+TJryiSc6WVoqEgeL55LUe+VcdrEQve1hdZ67ywwpgkcv8SwqkxGQ4U5eNwOlzvXqiiYQ3CgRQPj5k59SzcPgo1Vsn1byJuf4BmLC/zVb2Dzoru/NnCD43iQoS1ioKPPQDDKsW+rK2MHXfKUZB8B9XbM/nuAY015+lcuDhrYf0rDyW4GPk25V0Y4Kgso3l6vpiQyMyl5ktpH4Pq4wERcpNWKIYAvTmv4ulWzBNUU0LClRkGlhyYFAjPJVYl9YfRCvwFKYLnfGQfeORJDU8Aa/OS8/c1aSna2mmsbgR/a4mlzQFNAQzCa2YrHunRExxOgu6McJRbfjY5z+whUFlBL5/ulS8d6n4zaDJ3OEMDxoJ4gE9Qtfapr0EYCqy0WMQTQM8RRu0BC3cLM66O2iIHzEQPVHsky0Z0LM/sIVHvMpwVCDJsXJTL0xirFEsxMab9m4GyYWcZ6gycUYxsBT675tL5RPlXfz3cTNFZnlnyeLpKwc61qOd47zPFShvVQRgQotS6Pp8veBickmr6D27tBxSfPuyBbzLupC1ACLC6m9hGYsOiUnDMUXuWh2F2vmnZwW2oU/PxGLt6qV9Nm484+A955FAW5NiayyChHTWGqk5oB2eNX0R3l6Bo0ULtAwvKFEhqrFHgyaFSaQwwrS+WpssU2Ap19hikBU5MS4NOtLnzVqmFNuYzlGUSnWFygJcTg98lTVg3Z6cQngszSB24x872+x69iJCbQFNDQbZHkbuoCJ4IMf0QMPFujIMdxx0qtPcw+CzRfZhgY4ynt5OoyGWd6GTZUmn9mU7WMZ6pk/NrD8NtVBqdM4FQAhRJwIeByEPh9MhQpNYwe7dDtI8A40NQSx4fPOZOrVBkgJKFJl0Isj2D8vns7fjrUFkfkX25vT/zTn3Gcjximve1kd2aHhIY49p3Q7G/qDQG8ezSGgRs8xWnXeWUEeh6cRN8ox67vYxlHoHs+F/pnTOC1b2MpR4FzHAQrFko4F2aW5fHd5FyY4ZWDE7g2ymf/aNGtEry3UcX2OkdK/TMZ/sryaNqsPF3rB1o0HO3Qkzq4h3K8XppHsW2pgnVeGd58ihyVYHCM40K/gR/bdFR4KFaVyqgupCjMpVAkYCQm0HeDo+OagZPdDIEQS9sE/X8/8MgTSHeJjCy4bn08bimz0QqTmB8PC2SbFaZjfbx+9sjG323+AxfYIXYBUME1AAAAAElFTkSuQmCC"
  },
  {
   "id": "VideoLAN.VLC",
   "name": "VLC (Video Player)",
   "cat": "Multimedia Tools",
   "desc": "VLC Media Player is a free and open-source multimedia player that supports a wide range of audio and video formats. It is known for its versatility and cross-pl",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACY0lEQVR42u2aS08TURSAv5kWZKqWtvYRAalpazU+CsYFJsQVPiKiaNS1CSaa/gCjP8EfYAz/wKWPpTsS48aF0QUaDAuLj0QCKQ2SQrV1cYLUikOndJq5dU5yk5nbO/ee795zTs+9MxomUrlPBQeIdg/tn785WfF6QDQVFDcD0VVTvlZXHcVFV232a1dB+RXQVJz9v0zIBdhMzj6EOyUp5yYVA9jRDZmboHulZCagK6gQQHIMPJ1Vo3RAYlQhgPTl+uqaIF5bep1+BMU8dMeh/BMW38PMEzeMumHUBXA8QOK8ebzf3QvpKw6OQmcewK698PklLLyDte9S3xWEyFHoGYKljzDz2IEA0QEIJOQ6PiJlMwkkIJKB+bcOMyErptHEP7XmARwYt9DWaQD+fogO1t8+dhx8EQcBLH+B15NQKW/ddrUAz7OwMu+kVEIDKhBMiS/ETsiqrGekq0uQn4VPL+DDU7l3c6HthlH/Psnzi3koLja48QmAEYJyCQpzLfSB1EXI5uD2LOw/vY2NzwXpI5uTPlsGcPDaxvXgLfAa1vvwReHk3Y37Q9dbBKB5IFm1PYyPwI1XMoOaZ+vnO3wCPfEGIseq8qhR2T/b7gN9w2CE/6wLH4Grz2DlG+SmYGEalr/CWkH8pNMvPhMdgL5TAlErxh7oHYa5KZsBUpfMzaJBU/jtWxYB9IYGsUsayJGsAYQPQyhtH0AgKWPYBmBmPs0Si2P8RwC+qOyo7JaeIdgZswHACEH5h/0A5ZKcrboHW6oAmL1ERoHXre1xsKXiKqzr3D5HiyqtQrWu7fWxh4qf2/wC/4+QOYfKaaYAAAAASUVORK5CYII="
  },
  {
   "id": "Famatech.AdvancedIPScanner",
   "name": "Advanced IP Scanner",
   "cat": "Pro Tools",
   "desc": "Advanced IP Scanner is a fast and easy-to-use network scanner. It is designed to analyze LAN networks and provides information about connected devices.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACSElEQVR42u2aT08TQRjGn9nd0lbKn6T0IMUIEWxKu90DJjSubaFy4QNw9Wg8SsLZg5/AkwcO3ExM+ACcC6Eo1aoJ1pQKFwmYmGoCiTVLdT0YhNndVlKhO9PM3Prs7uT5ve8zu5PuEjQZj2fnTDAwHq0sk0bHCMvGzwNCeDDeDETizbzVqwTOh8Rb9a1d4L4DhMfq2yIkAASAABAArg3loif09wQw/2wRsmKf+un9h6ju7bPdgVhGdzQPAIm7GfYjpDUxmcimQQhhFyA4NIjByGjD472hIIa1OLsA2gxd/V/1n/h+eGSJUZpRAEIQn05R0k7xLUqreUqL6kl0+X3sAYxocfSFBijtfS6Prdw6pXl8XkT1SfYArNGoGwbKLwr4VCrj8EuVPndmii2AP1VNUlplswij9gMwTZTW6BgNq+O2brkKENWT8Pi8lvicRmcrl7etF/WCFrN0GXcfo1ZDpVD8+/ugsoOv+58v5aH23wC9oSCuJ2KUVt54hbpxTGnWu1EwfBVD0Zvu74Wcnq5qNgU1mzrHws9g78O2ux1Qs61nOZa+DdnjcQ8gHBnDwLVwy9f7At2IJG+5FyHbtsA08eTeAxxVvzlXS5Gx8HwJ3it+KkaltY32d0BWFMQyOqUdfNxtaP5kb7RbfEdpNyY0dPf3tR9gbHIC/p4ApW2/fP3P6yqb9DmSLCM+faf9AE77fqs5R4DCG5imaZlrSvwzJwAEgAAQAAKgNYBmL5HBwevWzogQj1048dw5i5inLpz12lkfe/D4uc1vVGqsHT6hF9YAAAAASUVORK5CYII="
  },
  {
   "id": "angryziber.AngryIPScanner",
   "name": "Angry IP Scanner",
   "cat": "Pro Tools",
   "desc": "Angry IP Scanner is an open-source and cross-platform network scanner. It is used to scan IP addresses and ports, providing information about network connectivi",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACMElEQVR42u2av0/bQBTHv3c4EAJWBMgRwcQJSVDLAgMDHSJFQCqWduyA2q39tzq3asXIkA3ogIjEWiSQiIRDQkoQ4kcJhQQzgXq2k0YKje/C3eS8c6zv573vnZ9sEzQZn78vWeBgfHyXJY3mCM/CWwEhIghvBkJFE2/XSiH4oKJl314F4StARMy+w0ISQAJIAAng2VCe+oJ9vSqW33wBpc5Lr2Q/4eyiwHcF4pG0q3gASEYz/FsoGX3deM5YBCGEX4CgOg5t+EXD+YGAhrA2wy+APft3dzVc/zn/rzZ6QgCChDHPRA7L28gX1plYTE/Bp/TzBzAWmsFgIMTE9s117Jtr7Lan+BHTU/wB2K1Rr9/goLiJcuUnfl8ds+fGMnwBuGXVLG3htlYFYCFf2GDmwtq0o1qeAsT0FBTF77CP2/Hjeoku8gMwabPPba0K8yj3+Ltyuovzy6LtnpDhA2AgoGHUtrcfFDdRr98wsbytCkFVR2hkyvteyO3umjAWkDAWWlr4v052vK1Asg0vT4yn0UN93gFowy8RVCNtdK6DMMZeeWchZ1tg4evqB1xVT9yzRRW8f/sNPl+AaT/yhR+drwClCuKRNBOrnO41FP/QGx2Wt5mYPjqLfv9Q5wGM8Bz6elV29ylt/fN/ZinHCiA9iEfmOw/g1vebxRYAjnKwLPZZ2mQbrYV8MicBJIAEkADPHKDZS2QI8Lq1OywkYhUeNHfPIhapCn9r7a6PPUT83OYepFinItV/48AAAAAASUVORK5CYII="
  },
  {
   "id": "Maxon.CinebenchR23",
   "name": "Cinebench R23",
   "cat": "Pro Tools",
   "desc": "Cinebench R23 is a benchmark tool for comparing CPU rendering performance across systems.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACd0lEQVR42u2aS28SURiG37kwA8FCqbYIFGorvQhOTE3TEDdaE01jF6b9Af4Ct+7du/UXuDJuTFcaGxNdeE8biw0SadVQWik60NEU5sKACzXpMEowRYdD5lu+k3PyPuc7l/lyDoUmcePWzTo6IK5duUr96RvVycZbAaFIMN4MhCbNfKNXGoQHTdroN2aB+AxQJI6+aQrZADaADWADWBZsuzt0sA5MHBtF5GgI/r5+uJwu8BwHXddRlisQpRK2Cp+wvvkeolTqnHOAoihMx09jOj4JnuNbanP/6UOsbaStzwDn4DA/M4ewP/jX2bJ8CtE0jctnZ03mtWoVK+lVpD9msPtNAkDB4+7BUGAQp8ZO4rDX1xlrYHJcwFAgbNAqiow7S4v4XPpi0EWpCFEqYiWdhBCNQa/p1gIwDIOEMGXSl54/MplvjDfrKeu30bA/CBfvNGhFqYR32Q0yzoGwP2TSPmxnyTnI3C63SSt+3SUHwMlxJk2rauQAyKr6T/b2/wawV9kzaX2eXnIANne2TNpwMEIOQG5nGxVFNmbA68NY5DgZAFVdx4u1ZZN+IXEO/b4jTdsK0RhiI+MHBmAuzl+6fpAO8mIBoYEgvIc8+xYyi/jIBBwsi7IsQ9U0MAwDX08vTgyPYvbMeQjRGLL5HPJiwdp/oVqthsXH97AwM4fQQMAAkRCmfvur0XEVmaIquP3gLp6svoSiqS23a8eZ0baKrF6v41nyFZbfvv5ZkQ3+qMh4J3iOR1XXUZbLKEol5NpYkbW9pFQ1DclMCslMyi7qbQAbwAawAQgAaHaJDAKuW7tjCpGYhV+eu2cRk5SF/V6767EHic9tvgM/kd1DisThpwAAAABJRU5ErkJggg=="
  },
  {
   "id": "CPUID.CPU-Z",
   "name": "CPU-Z",
   "cat": "Pro Tools",
   "desc": "CPU-Z is a system monitoring and diagnostic tool for Windows. It provides detailed information about the computer's hardware components, including the CPU, memo",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACg0lEQVR42u2aTWgTQRTH/7v52CSLKQ2N1WhpTVLFGo2NlgaNiQT2IKig0lLoSejNg16VFgTBsx7qUT3Zg4JQEUTUQxVtBS0aTQ+p/dq2xiQU2zRfmw3xotjttiFSYXfCvuN/meH95s2bmbczFCrYlTMDZajAbj25QW32jVKz49WAUCQ4XgmEJs359b7SINxo0kZ/fRSIjwBF4ujLppAGoAFoABqAYqb/3x0yJiPaT3jgPuhEk9sBts4Cs8UEsSgivZxBgk9iKjqHyNgEfvBJ9ewDNE0jfCGA8PkAzKypqjZDtx/j/ctx5SNgsjDo6++Fy9Pyz9FSfArpdDpcvNojc14oFDEy/A7jryNIfV8CRVGot9eh1evC8VMdaGyyqyMHAqc7sdfrkmiZdBZ3+u9jcTou0eN8EnE+iTdPx9DJ+SAWRWUB9AY9uK6gTH84OCxzfq2Vy2WMPv+g/DLq8rSAtVokWmI+hU9vo2TsA+4NknbiY4ycjcxq2ybTEgspcgA2Wu+FnEAOQC6Tl2lGs5EcgJWltEzbvquBHIDJLzMybb+vlRyAb19nkFnJSiOwuwHeY21kAIiCiBePRmR616WzcOzZsfkJkqLg53w4etK7ZQCdf1/o+lY64GOLcB5ohq2x/m8iMwZ0hA/DyBiwupxFISdAb9DDvtOG9uAh9Fw+Bz93BJOfpzEXW1D2LFQqlXD35hD6BnrhbGuWQHDdIXDdIfVXZLlMHoPX7uHZg1fIZ/NVtyvkBfX92GLMDHzB3xWZywHWaoGJZSAWS0j/XEViPoWp6CwioyqryLSiXgPQADQADYBMgEqXyCDgurU2phCJUfjjc+0kMUlRWOtrbT32IPG5zS8LvtZG89Wk6QAAAABJRU5ErkJggg=="
  },
  {
   "id": "Wagnardsoft.DisplayDriverUninstaller",
   "name": "Display Driver Uninstaller",
   "cat": "Pro Tools",
   "desc": "Display Driver Uninstaller (DDU) is a tool for completely uninstalling graphics drivers from NVIDIA, AMD, and Intel. It is useful for troubleshooting graphics d",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACLklEQVR42u2azUobURTH//dmxiRa2tDWmkVMW7QGUhBaiGBBCAWx4MatglAKPkAeoIs+gQ8gFBc1azeCCykpFASbbqrGRSRqXCRGiSbGJJOPmS5SqeNgEOLHPeGe5RmGOb/7P4dz7tzL0MTCn2YNCGBTX0PsqmdM5MCvA8IoBN4MhFML/nKsHMSNU1v9yyqQV4BRXH1LCkkACSABJMC9mdLKy0MfR9E38tri1+s69Fod1VIF2mkRhcMcsnsZ7EfjyKePxQG4UlYbB7dxKHYVTlcXXL3d8Lztx+DEO6S3kvgdjiCfyhJMIQa4/V6MfZ7E8yGfmApEZheR2tiFrUOB09WFZwMe+EbfwOV5+v+jdhXDM2PQCiWkY0kxFahXaihkckj83MTylwVs/1g3i8E5hmc+QLGr4qeQoRuIfvuOo0TK5Hc87ER/cJBGDRi6gdjSL4vfG3hFp4gPtvZh6LrJ9/hFT0tpdKcANa2K0smZuRYYg+NRJ51OXC1XLD7VaacDoDo6rFBFjQZAozM/MBe3YaCcL9IAcPu9YNz8byq7c4CaVhUfgHEG/3jA4k9G4+INc9bgOQLT7/HkpdvkL+eL2I78ERPApv6bhXzWWei8sa3OLbeUPrcCEAxNXKsfrM2vtDzI3VkKXbR07Gb3A8ptzT2NHZmG8mkJhcMcjvcySEbjNxa4/DMnASSABJAAEgAAeLNDZBA4bm2PFKKownnM7VPElFS4GGt7XfageN3mL5+V0AIqrsD/AAAAAElFTkSuQmCC"
  },
  {
   "id": "TechPowerUp.GPU-Z",
   "name": "GPU-Z",
   "cat": "Pro Tools",
   "desc": "GPU-Z provides detailed information about your graphics card and GPU.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACoUlEQVR42u1aXUhTYRh+zrYzd3b2o87VbMt0tbJZm2gsyChICoxCIeiH7iLoMgoiKIgo6OcmioJujG4ikAgCicqLIrRSCNHUGSud6dxcw20u99N+Ol0FbkeH/dDZN857+Ry+j+f5nvf7Oe/3UcgTLe2HOBRAPDveQS31jSpk4ssRQpFAPJ8QCWnkc7lKQHhISBv9XBeId4AicfR5KSQKEAWIAkQBgoXsX3ZGS2k0VTtgq7Rig96CMkYLVQkLjuOQSH/HbCwIb8QPV+AzBrzDcAXGCmMfoEChta4FB+1tKGU0y27X7e7F1Zc3hXWAoRU433waDUbbb7dV0oywKSSVSHFu1yke+fSPDLpcr/B67C0mQpOIp+JQlbBYrTXBtsqK5nU7YFCvEH4O7Nu4G40mexYWTUZxoes6Rv2uLDwcjyAcd2JoxomH/Y/RVOPAZoNVOAG0lMaR+gM8/Pabdh753ODAocfdhx53n3DL6CZDLTQKdRbmmfOie7yXjH1gMfvfewbAgSNjH9Cx5TzME/bxMLOuGnfari3Zz91399HpfPH/HVDJlTwskU6Qc5SYT8Z4mEKmIOcoEYyFeJhRa+Bh47MT2HvvMADAUmHGrdYrheHAkM/JwxqMdnJSaHhmFJHEtyxsTZkJW6sayRCQzKTQMfiEh5/cfgI15VVk/A90Op/jg28kCytlNLix/zKOOY5ivX4tlDQDmUQGPavDFlN94ZVVWDmLi3vOoG5l7R+1F2wfWHh4O/v0Eh70P0J0kaU1X3wJTcEdnCycwhZDM9hp3gZbpRWWCjM0CjVYuRKpTArxVAL++QCm53z4+PUTBn0jmApPi5U5sSohChAFiAJEAX8nIN8lMgi4bi2OFCLRhV+ci2cSk+TCQq7F9diDxOc2PwH+ZeU2VmbnMAAAAABJRU5ErkJggg=="
  },
  {
   "id": "gerardog.gsudo",
   "name": "gsudo",
   "cat": "Pro Tools",
   "desc": "gsudo is a sudo equivalent for Windows. It allows you to run commands with elevated administrative privileges directly within the current console window.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACsUlEQVR42u2aS2gTQRzGv103m83DNI2xMW3Sl7FNbYrUioISpL6ooke9CCr2plCkHkW8exA8qBcRUepJEAUPihXBXLQBaYqY1qaP2EeSJiSmbZJNk8aTYjI2WBV3J+z/+C0z+/3mP7Pz2GFQJs4P9Bcgg7h3+gaz1jNGzsZ/B4ShwXg5EJY286VeWVAeLG2tX5oF6jPA0Nj6RBdSABQABUABkCy4f1oZy6HL3gGnxYFmcwMMgh5aXgugADGXRTz1FZHFKCZjQXwKf8Zk7Is8ABgwOOR049j2gzAI+l+/iOeg47WwGa3Yae8AAHiDw7jjeSAtgJpT46L7LNqtresuK6gEaTPAMiwuuM8Q5vOreXgm3uPd1AfMJOaRyYnQ8RpYDRY4LQ7sbdoFs94k/Rg40LIPLquzSEtl07j55i7Go1NFejKzhGRmCaORAJ6NvERXfQdaa7ZKB8CxHE64DhP6w6HHhPnSKKAAb9AHb9An3We0paYZerWuSAslIxiaHqZjHmi1kOkfmfOjgAId80C1porQQosLhFZfXYdrR/vXrGfA+wSvxzz/PwNaXkNo4opIz1IilU2Tc4JKTc9SIpFOEpplo5nQgvFZ9D66DABoNNlxteeSPDIwGgkQmusPZmPJAMYiASyJy0VabdUW7KhrpwNgJZ/D84+DhH5uzynYjFY69gODYx74w+NFmkHQ48qRPpzsPI6mTXZoVAI4dgNMWiNctU557Qfyq3ncensffft7sW1z0w+d53j0tHWjp61b/juyVDaN669u46nvBdIrmXWVnU2EMJOYk8/BlqBSY3dDJ5wWBxpNNujVOmhUAnL5HDI5EbHlOELJBQSi0/CHxzGfDCsnc8qphAKgACgACsDfAZT7iQwKfrdWRheiMQvfPVfOIKYpCz97razLHjRet/kG3mbh0fHFKyYAAAAASUVORK5CYII="
  },
  {
   "id": "REALiX.HWiNFO",
   "name": "HWiNFO",
   "cat": "Pro Tools",
   "desc": "HWiNFO provides comprehensive hardware information and diagnostics for Windows.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAA0klEQVR42mNkwAOy1lf9ZxgEYFpgGyMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALJZqjDQMZrORNUMSmHl/IcO3lLazqfTVdGTzUHVDEFp9by3Di0bnRJDTqgVEPjHpgJBaj2EC2ZfxoDIwmIUoAqTXxaBIa9cCoB0Y9MOqBUQ8wjI7MjXpg1AOjHhj1wKgHyPUAvklkhiEw3To8ktBQjAWYm4dPJh5KsYDs1uG12GMoLrcBALC+P2N1p2VYAAAAAElFTkSuQmCC"
  },
  {
   "id": "CPUID.HWMonitor",
   "name": "HWMonitor",
   "cat": "Pro Tools",
   "desc": "HWMonitor is a hardware monitoring program that reads PC systems main health sensors.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAA0UlEQVR42mNkwAO6fZ3/MwwCULp5LyMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALJZrdc4sZdF09UcTWNlQy3D93Gqt6m5hEBouwaBSxHRO7Ga7s3TmahEY9MOqBUQ+MxGIUGwhuaB+NgdEkRAkgtSYeTUKjHhj1wKgHRj0w6gGG0ZG5UQ+MemDUA6MeGPUAuR7AN4nMMASmW4dHEhqKsQBz8/DJxEMpFpDdOrwWewzF5TYAaPc/uu0ICJMAAAAASUVORK5CYII="
  },
  {
   "id": "MullvadVPN.MullvadVPN",
   "name": "Mullvad VPN",
   "cat": "Pro Tools",
   "desc": "This is the VPN client software for the Mullvad VPN service.",
   "icon": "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"
  },
  {
   "id": "Insecure.Nmap",
   "name": "Nmap",
   "cat": "Pro Tools",
   "desc": "Nmap (Network Mapper) is an open-source tool for network exploration and security auditing. It discovers devices on a network and provides information about the",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABpklEQVR42mNkwAPivF3+MwwCsGjrHkZccoyD2eHEeIRxKDgcn0eYhprj0d3KxDDEAdNQC330WBjyMcA4FEMfIwmNemDUA6MeGPXAgAEWSjQn5RUx2Lt5ooj9+fOHoSI9keH1yxcY6rUNjBjKWjpRxOZM6GY4vGfX4IkBFhYWhsDo+KGdhKwcnRlk5BWGrgcYGRkZQuKShnYmNjS3ZFDR0BrapVBofNLQ88Dlc2fgbA1dfQZdI5Oh5YE1C+cx/P+PaOCGxCcxMDIyDh0PPH5wj+HEwf1wvoKyKoOpjd3QygNrlyxg+PvnD5wfHJPAwMzMPHQ88PrFc4aDu7bD+RLSMgy2Lu5DqxTasHwJw6+fP+F8/8gYBlY2tqHjgY/v3zHs2rQOzhcSEWVw8fYbWvXA1jWrGL5++QLn6xqbDi0PfPv6hWHrmhVDuz+we9MGhg/v3g5dD/z69ZNh4/IlQ7tHdnDXdoaXz58NXQ/8/fuXYd3iBQyjI3OjoxKjHhj1wKgHRj1AdQ/gm0RmGALTrcMjCQ3FWIC5efhk4qEUC8huHV6LPYbichsAaxqGV9JozfYAAAAASUVORK5CYII="
  },
  {
   "id": "OpenVPNTechnologies.OpenVPNConnect",
   "name": "OpenVPN Connect",
   "cat": "Pro Tools",
   "desc": "OpenVPN Connect is a VPN client that allows you to connect securely to a VPN server. It provides a secure and encrypted connection for protecting your online pr",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEyUlEQVR42u1aW0wcVRj+5rIXdrsXLgVZy0ILtlAkUYTENG3TmCrRmFBNSy1NjH2r1aiJaXwxTdQX4yVNWzReEkO1iQ2pKWga0dZUalFTEitLFdAAUtm2UOjed5ndufiwsezsnNmFMosM8bzNnDPn/N9/+f7/nDMUMrSpQxUSlkErfv0vSq2PWs6CzwcIpQfBMwGh9SZ8uqw0dN5ovWk/3Qq6twClR+0rXEjPjdV6QqaoEmxpLZgCNyijFQAgxSMQbl0Ff/0KhOnR5QeAdriQ17gXprpmMM67M44V/BPgPF2I9Z2AGLzx38YAZbbB+tDLyGtoBRjDwj4WEohd+gyR84chceGlB2Aoq4d91zHQDteiNCj4JxDseB68t3/pgthU0wTHM58vWngAYJxr4Nx3EsYN25cGgPGebbDvagPFGrXjcoMZjt3vw1i5JbcAmIJy2HceBRjNyQtgDLC3tIHJL8sRC1EUbE+8A8psUx8jCuB+7wY38CUS3l8hhqYAigLjcIF1N8J835MZtUyZ7bDteAv+9lZAkrQFYKp9DAZ3g2o/7+1H8PRBCDf/lHdIEgS/F4LfC87TCUN5I2w73gZTUE4mh4oHYapuAjfYra0LWbYcUO3jBr+B/5MWpfCElhjvg++j5oysY9l6QNsYYF11YO/aqKJ5D0KnXoDExxXxYtr4KEzVj4C2lciNEgsgcGIfxMD1DOvVaOdCpuqHVX0+1HlQJjyV54St+U2Yappk42Z/6UD469cg8VzyVdSH0JlDcLR+TGa7DdvB3xjUyAJl9WTXGfoW/NQfc8KzRjif/lQuPADQDMwNe2DbeUT2Oj58DvzkEDkWMsTbwgEUVZIBDHwlezbXPwXWVZcxARqrtsrnuHJGtSjUDABtLSL7/zWP3OzV2bNpesblJy6T11xVpCEL0Qw5BMLT8mGW/HkoozBtjpvknDDP4nBeAKRETCV7yjlA8P2dvXjzXVVkYOKaXEQ7AGLgmkppUSH35/7TWTQhgvN0KuiWCDTg1Q6AGp0Z121KY6WzmL18SnWeyPnD4CeH5WyzdtOC1rwjAPGxH4nvzfe3AJR8ilDXK0m+nw3OWTByC8EvXkK0p03u5yYrzPc+Ts7Yo70aAhg6CwgJpQutroL5gd0KN4n93A4x6ktxQS84T5eyZNj8LKg8h9LTeA7c8DkNYyAyA+43Ml+vanoVTOFaxVaTyXfPAS1er2Ayg7sBls37yfmlvxNSLKBtMRfpOQYIvJLujBbQaVpkS2oAikrJ0CYwhevkCzvXEOlZ4jlEL7Rpv6ERpkcRvfgBOeDSjkrYUmXhl16cCdMjxLmi3x+F4J/IzY4s0nMEifFLCvdKDdiksLXZAcyMKWNt5AdEez/M4Z5Y4BE8uV9GhaSDKrY0OwCJCyd3bLfLkgEEO54DRCG3m3ox6kOgfQ8S431EABRrBLu6SgmgRFnfCzPJb+OjvfAf3wtpNrQ0J3Ni1Af/8VZYt70oo8skta4nlge0rRi0tRBiZGZO65PDiI/9hOiF9xas+cUfLQo8It+9K2MbtQBOdaP4yMXbz+HuN+5YcO3ORtNOD8TgpCpbKQq0RQr///3AsgCQ6RIZOrhuXRm3lHq0wr8yrwwL6M0KqbKurJ899Pi7zT92V9o70nr85wAAAABJRU5ErkJggg=="
  },
  {
   "id": "Proton.ProtonVPN",
   "name": "Proton VPN",
   "cat": "Pro Tools",
   "desc": "Proton VPN is a no-logs VPN service that protects your privacy online with features like Secure Core and Tor over VPN.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEfklEQVR42u1a/WsbZRz/PHd5uaZpckl7l763SW3qTDvZkA221lmZrrrOtOpk7XRFVt0LiD9YRsG/wMEQQQUnqL+UCSLFgVM3RBGxWLWCprB0s6xzq0vaJG3W5fJef0hNdmtS0/Sy5kofCIHnuefu+3m+n+/rHcEK49XJLxZRAOOsxU4yrZFCFjwbIEQOgq8EhJKb8PfKSkHmg5Lb6d+rBdlrgMjx9JdRaBPAOg5FthcuXLuF6YujiIejYHgWDGeAmtOjyGSE2qgDoanCBeAZc2Js8APEI9H0hkRTUBt1YExGMJweDG8AwxkS4Dg9GI6F2qhbPwDO94YzCg8Ai7E4gjNzCM7MZeaqUgGGYxM/kyEBkjeAKdMvAWehLNHkB0Bwdn7NJxWPRBGYnkVgejbjNTSjgqaKQ3XnLtR2tUnrRmNCCILLh9DMHISZxH/gHw9CSycfdPsQC0Uko0bTyW7UH2yXRgM+xySunfs2oXqOBcOzMG63ospkhKpUB4qmAQCR+QUIbh+C7jkILm8SnODyQXB5Efb6sRiLZwVg6rPvpANgsJkx4fXD/dOfy1VIUVAbSxI85tmUAZcbYWi2gOENULHapK2EvH4ILi/8l69jcugSwnO30z4z4g9I6EYJgfVEF0Zff2e5AcfjCM7OJ+xkPIMBq5Qo4g1QL2lPU1EKvu1hlO18CCOvnEYsFF62p/SRJmkDmWFrA/jWrbkZcDiCOzfc8P4+gelvRnH1k68w+trbUOmLwbctvyetVsF63C59JG46ZgdR0JIYaTQQQsh7O0mvu0djfyeKq3npAWiqOdQ8s1sSAGU7tqC4hofnl8uiedZmRu2ze/KXCz3Q91ROAUdkeBoGtoEeTH3+PRambomCnW2gB4Qi+QOg1BXD3LN3zT4+Honi6scXxNQ52gltfXn+s9H6g+3QVJblJLxxmxVVHTvheGsIsWDK++i31KHu+cfuTzpNFDQaj+5f9T6aUcE2cAjXh3+A74+/RNRpPtWbU0abcw5c3r4drM28qj0PnuwGIQRXPvpSbFcvPw1tfcV9LmgIQdOJLoCQLKnTiKr9uzB+5lPEhFByXtdYjfoXHl+fioy1mWFqbcmSOj34+/yP8PzmTD1cQaN58MU1FUNrLqOsx7tA/U9wsx6zg1AUrnx4XjRvOdKBEkvl+tbEmsoy1Ngz5+5sswU1B3Zj/Mw5RAMp6pQ0VMHS+0RhFPUNfR1pgxutVqFl8DBuXBiB51enqATN1evkBYCyRANzmtNs7O8EpVJi4qyYOg0v7YPOWlNYbZW65/agqKI0lb22WFDb/Sgcp4cQXRDE1Dn8ZOH1hSilAtb+A0nq2E714ubXP6enjkQZ7ar6QtkFt20I++9AW2cCrVTA+f6waN18aK9k1MlPZ44Q1NpbEfYtYPSNdxENBJNL2rpyNPR1yKC1SAh8jkkIN1PtE0VxEVrePAJKqZBPd3pmxAHP2ARUei0q9+0Aw7HYbK9vttcLEcBKL5Ehg9etG4NCctTCfzJvHCOWkxbulnVjfewhx89t/gUEYmtG3mjcFwAAAABJRU5ErkJggg=="
  },
  {
   "id": "PuTTY.PuTTY",
   "name": "PuTTY",
   "cat": "Pro Tools",
   "desc": "PuTTY is a free and open-source terminal emulator, serial console, and network file transfer application. It supports various network protocols such as SSH, Tel",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABkElEQVR42u2aPUtCURjH/0fUhGs5RFQWFlRLEQ2GS9KU1Bx9gYaWxtbWnPoIDW1N0RdwqSjCXoYIpKxByZdEbxKl11A4TYZ4U4OgznN7nvE8h8v/d/7PeeGeI9AmdvdDEgrE6kpEtMoJlYV/B0RQEN4OxEZNfLNWG4iHjdroN7tA3gFBcfRNJcQADMAADPBnYf/pB+b8G5gYXWqZl1KiWivDqOgoFONIpI6QejqHlFINgI4bjRBwOjQ4HRo83T6M+RaQ12M4jIZRMvI0S6ivdxKL89uw211qOhA52UQ6dwEAcHV5MDwQQGBmHU6H9tmnx+3F1Pgyrm/31Hag8v6Ch2QElzc7ptzIUJBOCWVyV6Y2tzbIy+ivAXj7/aa2t1JW/WW0Polnp9dMuWTmVE2AUDDcsc9rKYvY/YH6DnwVhec7HEa3UK0ZFAAkqrUKyoYOvRhHIn2Mx+yZ2keJxo2MT6MMwAAMYG0A/jPHAAzAAAzwzwHaXSKDwHWrNUqIogt1zdaZxJRcaNRqrcceFJ/bfABfQYpt35VnQQAAAABJRU5ErkJggg=="
  },
  {
   "id": "Henry++.simplewall",
   "name": "Simplewall",
   "cat": "Pro Tools",
   "desc": "Simplewall is a free and open-source firewall application for Windows. It allows users to control and manage the inbound and outbound network traffic of applica",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADBElEQVR42u2aXUhTYRjH/2c7+/JjbW2uVujKpmVOQc3sawgVpVMqMQjJiz4GRZcFddGNF10FIhF0EXgh4VUXybKiKFxTQywNNyzS5hS3dLpyX7ov5+kmR3NsGUaeI+e5O+95ePn/3ud53/Oc930JpLDL2uMUaGCt3a+JZO8IOgtfDQjBBOGpQDhME79SKwcMNw7TRn9lFBgfAYKJo5+QQiwAC8ACsADrZuS/7CxDLMZh3UloKsqxbacK6ZmZoCgKCz4/Fvx+uF3f4bCNw2G1YWTIDKfdQZ/vQPHBCly6fRMZYvGq/LueGNDecp8eEVDtzsO1O00geSQzU6hOfzFOfCgYxOMHD2F+1wfvnBtCkQjKHSoUHSjHoaoTkMhl9AEgeST2lJbEtXW2tcPY8TT27I9EMGq2YNRsQUdrG47UVEEskdADIFMiTUidH86ZpP5L0ShMhmf0WUYXFyMJbcfO1kEslf6XOcAtVeU2raWDcDAIba0OovS0WJs0S46j9aexa28BpAoF+AIB5r0+RMJhepbT1efPof6KPqUPtURh0mrFhy4T3ho6Me/10SMCAGAd/oQspRLZ6tzkI0UQ2CTbjIKyElSeqsG38Qk4J+30AAAFfOzuxcTIKCRyOWRbFCCIpFs54PH5KKvUYtDUA5/bQwOAX+actOPdi1cwdhhg+/wFczOzAChIZDIQnPj1gsPlAgAsff30qYWWzef2YMBowoDRFKuR6q/qoa2tjvPLyVczoxr1e7141HwP4VAoPvxckh4AN1ruonD/vpR5LxAKQJLxgt0uFz1qobxiDQrKSuCamkb/my6MDFlgt47B7/GALxAiW52LM/oLsbxftuH3A/T6H5Art0LX2ABdY8MffV1T0+h9/pIeKRQMBP7K32EbR/P1WwlzYt2+xCSPhFqjgbqoEDn5eVBsV0KSJYdQlAYOl4NQIIC5WRfsX8cw2N2DQVMvlqJRdmeO3ZVgAVgAFoAFWDtAqkNkMOC4dWOkEBOjsKx540xiJkXhd60b67IHE6/b/AQBYAtZQlsTrAAAAABJRU5ErkJggg=="
  },
  {
   "id": "Ventoy.Ventoy",
   "name": "Ventoy",
   "cat": "Pro Tools",
   "desc": "Ventoy is an open-source tool for creating bootable USB drives. It supports multiple ISO files on a single USB drive, making it a versatile solution for install",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACYUlEQVR42u2aS08TURTH//fSNs0AKi0kvOSlg0pEa4XWtO79EOyNcenSnXFhXLoz7t2x4DOIyMQxNIYI6YPyCKnQWB6moiNDx5Wpd6adEhw6c5t7d3Nm7uT8znseBDZr5uFrAx5Yb988IvXOES8rfhoQwoPidiCUN+XNulJwvihv1jd7gXsPEB6tbwkhASAABIAAcG35zrrxyeMHiN4eYWTPXs4hm9+13RfqaserFzMgpDqGbW2X8PT5bHM9ML+YsciScbnhvkRMZpSvd69zB0gtb6L8Q2Nk8akraKO0AcBV5vikUsGHj9nmA+h6BYqaY2SdHUHcunm57p7B/hCGBsOMbPnLNg6//3QnieeVTEMLMyF2T64Rimn3qtDaehGFnQNGdjcygmDQbx26CJCYZuGOjn5j6fOmu2X0vckLAb8PU5FRy3XX5T6EQx2MbPFTDsf6ibsAC0oWhsEOtPdrhEoyPm6F/4/q4xhAab+M1XSBkU1cG8DFC1K12fgoYtEx5pqd4mHDntG0TvzOZElKCZPMdyaHIUkBx2q/4wBqKg9N0+tWo4SpwRmGNXdcBdA0HWoqz8hGh3vQ33sJkhRAZHKIObeaKaC0V/bWMFcrJBJxGbHoGPy+NkdrvyPDnHmtpAso7ZcR7qqWymRMxjeTpTVNh7q07r1x2jAMLCjsTNPT3Ykb432WfPmlHXvzeeA0lcWp6nMuAF93D7C2UbTtGSumnuG5JzI7C9fq2p4DUNQcdL3SlPARb+YEgAAQAAJAAFC7j8jg4HNra4QQj174q3PrJDFPXvhX19b62YPH323+APtN4c0ZvTmeAAAAAElFTkSuQmCC"
  },
  {
   "id": "WinSCP.WinSCP",
   "name": "WinSCP",
   "cat": "Pro Tools",
   "desc": "WinSCP is a popular open-source SFTP, FTP, and SCP client for Windows. It allows secure file transfers between a local and a remote computer.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAC1UlEQVR42u2aPZPSQBjH/xuSAwTxON5f7zi1t/ZDOHO1rYX2OmNzn0ALW2vHxs7ORisLm3McK525uRwMgYFAThC44+CChQdmN0tEIHhhshW72STP7/+87IaEwKI9fv1shCvQnt9/QqYdI1fZ8FlAiBMMtwIRnGY8a6sAhzfBaeqzXnC8B4gT1TeFkAvgArgALsB/a+KsE0P+IPb3HlJjH79/xtuDD6a5keAmnt57QI0pWg0v3r3iXnt/7xFC/sCkf1gr4eX7N8v1QPu0g2anRY0V4lnu3EI8YxpLhePwShtcWKPxACCrij0hdKyWqX56MwYfx6idmBlMIATb0TQH1jz3uF62B0BmLkwIwXbUrHYhluF7hjO+y4zpoxGKjYo9AEcc17IKBrx+xEJbk/75cGAJwJ5fOamjbzhnqQBqW0O337NUsBDLUE9Jnw6/Tn7nIyl4hD+3DPquIXo9PHf8z1VG5Tp9g1wkCVHwcONf67Twpfht0pdECZlwwgCb/WueLR+AuYHoEZGNJLkVSFYVKFqNDiPDcV4CswLZAMDJg0slJY9IKSyrZegjHcVGleshNvyanR/4eda1F0DR6pSiALB7qWo+mqZifKym0WvjRPZKG0iF45ZVzhYAVtHfqmZACKGqTK9/CrXdNBkW8PoRD21hJ5qGQMhCCTz3XojNA5/kRfJGlAKQVQXjR71is4oLXae8wFvsVgfAcfXNRA55w0prNGYwHEA5qVF5sMtsN7r9HtS2thqAYrMKfaRTY3dv36G2FSyksX8rkUMukmLUr2Bl2+nBcABFq1FjxtV3cDGkFGfDbjMQguQRF07ghZ4HjizqdalBx/y4Io3+sTzbCmC1YsqcY73zM9RbjZk9ajuAscrMquY0r5U4OWU7QNdQ52fdDstTvDZv+Lj/zLkALoAL4AK4AILVS2Q44HXreoSQE70wtnl9kthJXjDaul4fezjxc5tfc8xACvkqJeAAAAAASUVORK5CYII="
  },
  {
   "id": "WireGuard.WireGuard",
   "name": "WireGuard",
   "cat": "Pro Tools",
   "desc": "WireGuard is a fast and modern VPN (Virtual Private Network) protocol. It aims to be simpler and more efficient than other VPN protocols, providing secure and r",
   "icon": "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"
  },
  {
   "id": "WiresharkFoundation.Wireshark",
   "name": "Wireshark",
   "cat": "Pro Tools",
   "desc": "Wireshark is a widely-used open-source network protocol analyzer. It allows users to capture and analyze network traffic in real-time, providing detailed insigh",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADiklEQVR42u2aT0wcVRzHP29md3B3LZ2lLexu3baUrkJlUWvQxCoLttmaWJJGEitGQ/RoS6+2XpvAwYtePBi1vRQl0sQ0plRIzNK0kWptYKtUZbH8LVAo06wCUtgZD0ajpSzbOEtmaH/HeW+S7+f93ve9+b03gjSRf+RTAwvE9cZasVSbsLLwTECEHYSnA5HsJv52rRI2D8luo397FmyfAWHH0V80hewcjkw7VoX8HI6GKQt4kYTIipiUbnB5VKOxLU6sd8w8gKqQnxN1FXT2T3D41PdoM3NZAfAoDl4sDdJUF6H2eAcdiTFzPPDVgSjazByvHj+LbmTXMkJAU10Er1vhhQ/azfFA2O/lVHwo6+IBDANO9wxT6veaZ2JZEtxK6StmzPkFHacs3V+FTA+XU2a7T6Vw3Rpcikysd4whbdraAA5JUB3exCs7Ctm5NR+nLGEYf5n1UMsFmrWr1gWoDPloqH6SoOqh9cowBz/v5OLgDeojJewszKelq9+aU0gSgneiZRyoKKb5Uj81H33NaHIWgByHTM3jmzl6ppuUblgPQBKC92qeYm9pkDdPnKe1Z/g/7U9vWY9HcfDlD0PWNPHbu8NUlwZ5+ZMY3w1OLmp/4qF19E38xo3pOet9zFVsK+BQZQn1LRfuKB5gS96DJCaT1vsaVRwS7+4rp/lSf9rpoboUpqbnrAfwenkR6z0PcPRM17IeMaxWDzgkwVvPFfPxN78sO7dn5hdYk+O0FsCuRwL4c90c6+xdtu9ocpaA6rYWwEuPbebcr+P/rPXpIjGRJLQhF7Nqov8NIEuCypCP0z8OZ9Q/PqKhuhRCG3KtAVBcsBbVpXD+6vWM+l8Zv8nN2VtUhfzWANjuU0n+MU9iIplx3dv+0zWqw8GV3YnrIyXs31G46PlG1U3fZJK7KdZOdg3w2RsR2g/uwbjDi3nuHPMBBrXf+Xl88Sh3j0zx7cDkXY1aR2KMhrb4ksvpo36VoNdjLsAX8UFOdg2YknbdMHg/1rNk+2vlRTz/sP/eKCnvDYCUbuCQVo5VkSXmMzwFyUjV5VGNaHFgRcQLAXtKNhK/ppln4sa2OE11ET6sfYbWnhFSenbOiJyyxL6yTTxbVMD+YzFzj9cj23wciYYJB/JwSNk53F3QDbpHpmhoi3Oub/z+/YA9ANJdImOD69bVsQ/YMQt/a149O7GdsvBvravrZw87/m7zJ9mKPVbMeGO5AAAAAElFTkSuQmCC"
  },
  {
   "id": "Jellyfin.JellyfinMediaPlayer",
   "name": "Jellyfin Media Player",
   "cat": "Selfhosted Tools",
   "desc": "Jellyfin Media Player is a client application for the Jellyfin media server, providing access to your media library.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAE30lEQVR42u1aXUwcVRT+7szs7N+wwyzLUv66heAC3UJT8EF+YtJKbaVoE03Kg018MxGN0aitNYJSn6o1vmlSNWmxDYk+2QdJ+wDRJ+1Dm0pEW1b5Udm0hQV22QVmZ2d8AHf3sixd6BZ2SE8yD/fec2/Od37uOffeIViLLno1ZAMdryCphkhWC54GEKILwdcAwuhO+BWyMtA5MbrT/gor6N4CRJfaT3KhRwCSqWWHGUNtpRhqK8VTO8z6AtDuEtB3oBDVIo9qkceVA0U4XpajDwDPFltxqakAHInnSJYA5xuceKbIkt0AqkUeF5ucYFcpUFgC9DYXoNJmyE4ABoagp8EJmyH1kqKBQW9zAXiGZB+A07V2PJ5npPq05S+R9klGdNZI2QWgOd+Ed3bnUn2DMzLcl8dReXkcgzMyNfauJxcNDlN2ALBwBD2NtN+PhhQc6p+ANxjBcDCCw/0+jIWU2DhHluaYWbL1AE55JJQJ8cAMKSpaB3zwzUdjfRPzCloHfAgrcYeqyDHgxAqrbTqAcsGAt6tpId66PoXfZ+Uk3qFZGSduTFF9Jz0Sdlm5rQPwWX0eTAlu8MNEGOeGAyn5P789iyu+cKxtZgk+rXdsDYDDRRY8V2KNtcOKho5r96hdp8FhwhMJwaoBeOXaJOajca7nS61oeYBSY0MAGAKcrcuj+s4MTVOB+qTTjIGDRRhoKUJzfhzEyFwEHw/NUHPP1jlANhNAu0uAR+SpXeeTBKGsHIMLjU4YGQITS3Ch0QkLFxfxzG802L0Sjxd2CpsDgCVAV42d6vvgVz/lFh/tpYOzXDCguzY+Zz6qoXvQT63xYa2EjSTodQN4sSwHVQn1zK1ABJdGgpQ2X69M3h7fqBJRkxu32jd/zWE4GIm1PSKPYxuwwroAcISgcw9dBnQP+pGgfLznkVYt5jhCcMoTn6toGk4PTlM8XTXrt8K6ABwttaAiJ6798ZCCb8fmKFdZy5ePuQRqfu9okIqFapFH6zpL7nUB6HhMpNpfDM9S2n+zSsRa1QFLgNfc8TWiGvCll84br7rFhwNgt8hjf8J+vahq+NobpHjaEvJCKjpSTGv4K28AshrXwtOFtJUzBqDDbaP26h/vzOPeYpTiuR2Q77tOYuACwJ2FKH66u0DlmA63Lf24TIfJyJCkM23fRDiJ71C/Dy4rh3LBAIeRhcO4pJ+7i1FMLar4MxjB32ElaV7fRJjKxi+V23Dyhh8RVcsMgIOFZogrTlq/TC6uyjsWUqjATId+nlyg2naewf4CM676wplxoSPFyb7tMLIZO1XZeea+sfJAABrzk09P5xudeH+PhH2ScWMZlAD1diO6aiT0NBYkjTflmzJ3tRhsL4PApcbql1XcCsgYDyn4N6xgSlYRVTXMRFSQ5cM8zxJIPIMSC4edFg5uGw+JT73mtKzC/t1IZmJgIapB4NZ2gQaHCQ2OjHlVWgGctgt13vSnvWAmSFY1dN70Z/Z2uiLHgJcrbDhaYoU7w5dT/x92/piV8f0/YZzzBjAyF3l41+v5RhZ1diN2CUv+7BIMcFk52HkGJpbAyjHgGQKbgYEGDcGIhoWohvmoipCiYVqOxrbbsZCC0bkIrvsX4ZdVPHof0B+ANR6RoYPn1m3yQqNHKyzLvI3eyPRkhQRZt9nPHjr83eY/G5qU7RCn8ZwAAAAASUVORK5CYII="
  },
  {
   "id": "Jellyfin.Server",
   "name": "Jellyfin Server",
   "cat": "Selfhosted Tools",
   "desc": "Jellyfin Server is an open-source media server software, allowing you to organize and stream your media library.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAE30lEQVR42u1aXUwcVRT+7szs7N+wwyzLUv66heAC3UJT8EF+YtJKbaVoE03Kg018MxGN0aitNYJSn6o1vmlSNWmxDYk+2QdJ+wDRJ+1Dm0pEW1b5Udm0hQV22QVmZ2d8AHf3sixd6BZ2SE8yD/fec2/Od37uOffeIViLLno1ZAMdryCphkhWC54GEKILwdcAwuhO+BWyMtA5MbrT/gor6N4CRJfaT3KhRwCSqWWHGUNtpRhqK8VTO8z6AtDuEtB3oBDVIo9qkceVA0U4XpajDwDPFltxqakAHInnSJYA5xuceKbIkt0AqkUeF5ucYFcpUFgC9DYXoNJmyE4ABoagp8EJmyH1kqKBQW9zAXiGZB+A07V2PJ5npPq05S+R9klGdNZI2QWgOd+Ed3bnUn2DMzLcl8dReXkcgzMyNfauJxcNDlN2ALBwBD2NtN+PhhQc6p+ANxjBcDCCw/0+jIWU2DhHluaYWbL1AE55JJQJ8cAMKSpaB3zwzUdjfRPzCloHfAgrcYeqyDHgxAqrbTqAcsGAt6tpId66PoXfZ+Uk3qFZGSduTFF9Jz0Sdlm5rQPwWX0eTAlu8MNEGOeGAyn5P789iyu+cKxtZgk+rXdsDYDDRRY8V2KNtcOKho5r96hdp8FhwhMJwaoBeOXaJOajca7nS61oeYBSY0MAGAKcrcuj+s4MTVOB+qTTjIGDRRhoKUJzfhzEyFwEHw/NUHPP1jlANhNAu0uAR+SpXeeTBKGsHIMLjU4YGQITS3Ch0QkLFxfxzG802L0Sjxd2CpsDgCVAV42d6vvgVz/lFh/tpYOzXDCguzY+Zz6qoXvQT63xYa2EjSTodQN4sSwHVQn1zK1ABJdGgpQ2X69M3h7fqBJRkxu32jd/zWE4GIm1PSKPYxuwwroAcISgcw9dBnQP+pGgfLznkVYt5jhCcMoTn6toGk4PTlM8XTXrt8K6ABwttaAiJ6798ZCCb8fmKFdZy5ePuQRqfu9okIqFapFH6zpL7nUB6HhMpNpfDM9S2n+zSsRa1QFLgNfc8TWiGvCll84br7rFhwNgt8hjf8J+vahq+NobpHjaEvJCKjpSTGv4K28AshrXwtOFtJUzBqDDbaP26h/vzOPeYpTiuR2Q77tOYuACwJ2FKH66u0DlmA63Lf24TIfJyJCkM23fRDiJ71C/Dy4rh3LBAIeRhcO4pJ+7i1FMLar4MxjB32ElaV7fRJjKxi+V23Dyhh8RVcsMgIOFZogrTlq/TC6uyjsWUqjATId+nlyg2naewf4CM676wplxoSPFyb7tMLIZO1XZeea+sfJAABrzk09P5xudeH+PhH2ScWMZlAD1diO6aiT0NBYkjTflmzJ3tRhsL4PApcbql1XcCsgYDyn4N6xgSlYRVTXMRFSQ5cM8zxJIPIMSC4edFg5uGw+JT73mtKzC/t1IZmJgIapB4NZ2gQaHCQ2OjHlVWgGctgt13vSnvWAmSFY1dN70Z/Z2uiLHgJcrbDhaYoU7w5dT/x92/piV8f0/YZzzBjAyF3l41+v5RhZ1diN2CUv+7BIMcFk52HkGJpbAyjHgGQKbgYEGDcGIhoWohvmoipCiYVqOxrbbsZCC0bkIrvsX4ZdVPHof0B+ANR6RoYPn1m3yQqNHKyzLvI3eyPRkhQRZt9nPHjr83eY/G5qU7RCn8ZwAAAAASUVORK5CYII="
  },
  {
   "id": "XBMCFoundation.Kodi",
   "name": "Kodi Media Center",
   "cat": "Selfhosted Tools",
   "desc": "Kodi is an open-source media center application that allows you to play and view most videos, music, podcasts, and other digital media files.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADQklEQVR42u2azU/TYBzHv0/bdRuOsXYggagnSZTESCLb2DCiB0/GFxBf0OjBePLmX+LBozEgBAlKwJeLicbEgxvg68EoEg9AQEWkW4ZsbKyrl410Y+3apcaW8Bzbp93n8/x+fX7d85RApdU/+SHBBG3xVANROkfMDK5FhFgBXE2Eshp8MSsFizfKaqNfHAXLR4BYcfQ3pdC2QIlWzRAMt/F42u6Fl6WsJVBFEwz4OXTUsfDxNjxu57HTTllDoIomuB/g0OZlN47tdTEYDfGod1DmFnDl0kYOL5cYbuNRa3AkDLub20YwFODh422KffZVMxgJGith2J1uNrlU4eUSA37OfAJ6ZhpJMmEKZTX2m1rJ4OqbqPkEtIzq1EoG3REBv1PZ/yvgYkjJmUYvvIMmuHPIg7EQX3Gx033VDoZgMMDh0m6n5mu+KsD3+Tw42ehA0MtiJFiZBKW3SA36OQR4Vhf8WQX4o3X2jWP73QweBnnwOiUoXfBFFbbgtZZoh7/n4wrg863ZzeiOhKaeTpqg388hKIOXyqwOfPuTwfnx0vAddcoRbHYzeKTj3UlTr16fB4dr1dNGLjS9kkFnWMDiWuFsc7ulRhU+35pcDPo1Fjuq0iKltFAznUubpRJTpZMmmlNDa19NAhfGo/gcz5StA2rwAHDjQwzvo+tlf29mVUTPRNQ4ASGdxbmIoCrxYD6pCg8A8XUJFycEVYmZVRFdEQHfk6Kxs9ByTuJLTqL4IY4spwvg7RTB3VYPnh/xotFJa5LQC6+7Diyns+iWSSg1O0XQ6/PgRIMDB2psGAvxZSVmE/rhK16V8LIUDnpsePkrVRK+z+/BsaJ5fjYhojNcCOi2EfS2cuBZCpcno7rhDV9WYXNpc7zeXvL8fFJEV1jAXEKE6d5Gy8EDwC4njdEQjz1VtPkEbrW4VeHlEkMBDhSx8sIWgQn/E3+M48Viqmy/+aSInvEospLJBNJZCdfexlQlTP0Q5yWuv4vh1VJ607m5hIjTr42F/yfPwJoo4cpktCASC0kR3REBC0kRllgbzUfi2c8UPsXXcSZs/Mhv7w+YRkBtExkW2G7dGjs0VoxCnnnr7JFZKQpy1q31sYcVP7f5C2O8ea6CdXQzAAAAAElFTkSuQmCC"
  },
  {
   "id": "LocalSend.LocalSend",
   "name": "LocalSend",
   "cat": "Selfhosted Tools",
   "desc": "An open-source cross-platform alternative to AirDrop.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAxElEQVR42mNkwAMylzX/ZxgEYHpULSMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALtQyKMfNhsFI2QBGbcmA5w7Xnd0djYNQDox4Y9cCoB0Y9MOqBUQ+MemDUA6MeGOb9AWwgxyESr/zrL+8Z6jdPHU1CDKMjc6MxMOqBUQ+MemDUA0PWA/gmkRmGwHTr8EhCQzEWYG4ePpl4KMUCsluH12KPobjcBgBmhTf4MpMs5QAAAABJRU5ErkJggg=="
  },
  {
   "id": "MoonlightGameStreamingProject.Moonlight",
   "name": "Moonlight/GameStream Client",
   "cat": "Selfhosted Tools",
   "desc": "Moonlight/GameStream Client allows you to stream PC games to other devices over your local network.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAB70lEQVR42u2aS0tCQRTH/yPmo4geJNlGA4uIssJuLiyksI3Zrr5EtGsR1BcI2rQPWraMNlkuglxYhI/A3tnb6B1IG1EX3lYN5u1KtHFG5qzmnMPlnt+cmbln7gxBCZmdWJDBgCyuzRE1H2E58L+AEB4CLwWi4S344lg14Fw0vPV+cRa4zwDhsfcVQ0gACAABIADKJtr/PDQ55cWAp1dhf0m+Y2lmRf1lVVrML0+jptao8G2tBhFc3y9vBswWE2x2q6rf4e76NXimhtDQmKTqG/RJ7M+BTqkNjc31Cnt7TyvMFhP7AIQQDHr7lZnxDbC9CiUTT7QteXqgN+qo3tTSgA6Hjer3iUf2AEL+CG0bjHpII/YfvU8K9n6hjQh7ACfhBFJvn1R3eSUQAhiq9egf7qb227MHPN68sgeQz8vYC8QUw8Y52gedQVfQ+1F2J3F4O45cJkd197gTLq+D6qm3T5xGEuwCZNJZxILHVLfZrWgw1VF9LxBDPi+zvYyG/BHIv8SYy+QQ3o6z/x34eE7h4uBaYY/uHCGTzvJRjRYuqQAgy8DuZhTclNOXh3d4Sb5T/fzgCh/PKXbK6b9IqbJabGgEAMSfOZEBASAABIAAYASg1CEyODhurYwhxGMWvmOunEnMUxYKY62syx48Xrf5AsDYndPUa3M4AAAAAElFTkSuQmCC"
  },
  {
   "id": "Netbird.Netbird",
   "name": "NetBird",
   "cat": "Selfhosted Tools",
   "desc": "NetBird is an open-source alternative comparable to TailScale that can be connected to a self-hosted server.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABpElEQVR42mNkwAPcnPr+MwwCsGtfESMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALJZoLS1wZPDx1UMT+/PnLkBy/kOHFi48Y6g2N5Bg6uoNRxHq7djHs2nl18MQACwszQ1yC5dBOQk4uGgwKisJD1wOMjIwMCUnWQzsTW1opM2hqSQ7tUigpxWboeeDM6Ydwtp6+DIOJqfzQ8sD8uUcY/iO1bxOTbRgYGYeQB+7fe8NwYN8NOF9FVYzB1l5taOWBhfOPMfz58w/Oj0+0YmBmZho6Hnj+/CPDjm2X4XwZGUEGNw/toVUKLVl8kuHnzz9wfkysBQMbG8vQ8cD7d18Z1q89B+eLiPIw+AXoD616YPXKMwxfPv+A801MFYaWB758+cmwcsWZod0f2Lj+PMPbt1+Grgd+/vzDsHTxyaHdI9ux7QrDs6cfhq4H/v79x7Bw/jGG0ZG50VGJUQ+MemDUA6MeoLoH8E0iMwyB6dbhkYSGYizA3Dx8MvFQigVktw6vxR5DcbkNAP9KhVdp5j0LAAAAAElFTkSuQmCC"
  },
  {
   "id": "Nextcloud.NextcloudDesktop",
   "name": "Nextcloud Desktop",
   "cat": "Selfhosted Tools",
   "desc": "Nextcloud Desktop is the official desktop client for the Nextcloud file synchronization and sharing platform.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAD5klEQVR42u2aW0wcVRzGfzN7m2VXll3o0i0FoQu0ELUKmqYWrY21pJaoBZv2rTXV6KumiSExYowP2sRo4oNaYooPmHojTVsfpIZGY2toNMWUWymXBlbZssAut70xu+vDblfuYrJVhsx5nHPON993/v/z/efMjMBK7e3WGGuhvblDWK5LWNPEVyFEUATxFYSIiiO/gKuIwpuouNVfEAXFR0BQ5OovSiFVgCpAFaAKUAWoAhTatKkG1AgCz5daebbYSlGmBEC/N8S5Hi9fdYwzG42t3UeJrZkSX9YUsj07bcn+Tk+Aw029tI8E/h8B6QYNlU4Lm8x6+n1BmvsmCEXi04szJS4fKyUrLR7U2WiMLk+c6LYsI3pN/AziDco81tBFR6JP0opUOi0UZBhwTYb5vm+CqXAk9SlUU2Kjviofq/T3lMGJMIe/7eXqn9M0HnQmyX92zUNtyxAevwxAplHLO3s280q5Hauk5YuDTsrqO9iRY+JMTSG56fok5nhA5vj5Ac7e8K4uZdnz0lv/NKgi9x4uHCnGpNPMu26RNBwqtTEZivLiQxsAON3m4fiFAfyz0eS4gBzlu5s+7CYdj2wykW3WMRmKcKqqALtJNw/TqBOpKbFxsX8S11Q4NS5UtzsHrSgQjcFrzYOU1bdz8spwXIRBw4eVeQDI0Ri1La5lcd645Eqm3Mm9eVgM8QV59/IwZfXtnLg4SDQGOlGgbndO6lJoV64ZgPM9Xj5odQNwze1nf6GF++1paMV4fveMBbk9M7ssjjcoc33Ez8MOE4kptLn91LYMJTGfyE+nqiiDisQ9U1oHBGGhAwh34YR1FwrZz4NTAFQVWTmx00G5w8T7T+Vxn92YTJ07TrTRrFsWx2bU8oA9brF3ysGDG9N478lcyh0mXn/Uwf7CDAB+StwzJTa6c7OZH4+WoBMXr48vGKG2ZYiPn84H4PPfRzl2rn9JnE8O5PNymR2AV5sHqXs8hwxJs2hcOBJj1+lOfh2eSU0EfnFNc+ibXsYC8rzrt3whKhu7+fS3EVr/mAbg6PYsGp7ZQvYcd9mQpuXUgYIk+Ta3n4+u3qaysZtbvtA8TI9fpvrrm6si/68LmVmvYd+WdBxmPQO+ED8MTBBOuIrTauDKC6VJW5SjMbpG48WqJMuY3OhjAZmKhk66R4MA6DUCewss3GvR456Zpblvgpk5FvyfPkoU2STOVDspc5iW7L8+4udIUx+dnsDafa0iCvDcVivV22wUZUoIQO94kLM3vDR1e5MbXn0vpB5oVAGqAFWAKkAVsD4ErPARGQV8bl0nKaTEKCQ4r6NNrKQozOG6zn72UODvNn8BIlFhfo0sujsAAAAASUVORK5CYII="
  },
  {
   "id": "Plex.Plex",
   "name": "Plex Desktop",
   "cat": "Selfhosted Tools",
   "desc": "Plex Desktop for Windows is the front end for Plex Media Server.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEAElEQVR42u2aW0wcVRiAv5nZGyy7LOzSdllgI9QCbU2AoKY0aX1oWmNibQlNWrWJUWNM0xiMsZAoNWp80r6YanwxQa0SK1HTUF+MttqqCU0aVBS0tha5yWW3ssOyuzM7Mz5s6bIFCU32oYvzv5055/zn//7LZOacI7CMTH2GwW0gJXsR/qtPuJ0NXwmIkAuGLwci5prxN9sqkuMi5pr3b45CzkdAyEXvL0ohE8AEMAFMABPABPjfA1was9LYGqSxNcjXP+abEVipWFYyaGDYBkDAm2RoykrfZTuiCA1VcWrLlWXnRuZEvunPJxQR8bp1tm2ao9CpMzhiwzBAEKA6oCAIkNTg0lhqLYsEd5Yq2QE4eMwPwOZggv4he0Zfc9Ms7ftCS84790seR0/4kGPpQDsdRXTsD3HxsoOT51wAtO8L07JV5sSZQo73eAB4YufMigBuKYX6h+xYJYNSbxLx+sxPvy+g+7xr0dirk1baOkuQYyIVJSq7753ljrUq0bjIix/42FkfpdyXBODNU0UMT1k4eV3PhoDCk7tmsl8D5T6VzzvGONUxyiftY3jdGsCNhRdK11kXiipQ7lPpOjLO0QMhPjoyTk2ZQlIT6P7OxUsPTyMKMJcQePVjL88+FMYqGbz8SAirZGQf4MB2mbWelNeCa1Sam2YBGJq0oiTFjK2CgeFUqg1PW9n6fAWNrUG2PFfB4Egqx3++aqeuMsH+7REALv7hIBSReOvQ5IpS55ZqYF7iauauhppc2E57LKEKIKTaPrdG5Tp1ka6iglT0ZqJpcFe+TlgWs/8WmpcPz7q5Z0OcmjKFvit2us8XALDer2KzpAF+G7FRV5ng17/sOGwGrz8+hdOhMx2R6Ol1AlBXmeDb/jxOX0jpuO+uOWKKyCtdxfiL/2ZTRSL7AKGIxKNv+HE6dKLxtKce2zFDsUtHFEA34IsLTt45PEFPbwEj0xb2vlbKer/KwLANOSbiztdpqp2grdMLgMep09YS5uAxP5oOL7zvo7N1HE+Bnt0a2FiuYLMaN4y3SgbP7L7GroYoXpfGni0yAP9EJcKyxNuHJgiuUQnLEr2/O5BjIgFvkuNPT/DeV25CEQmAtpYQJYUahx+8hiDAyLSFd7/0ZO+nvrE1CMBT98/Q3CTTdyVVoA1VCYpdWroKDPhhMA+PU2NjRaoQNR1++tPBaFhinUejriqBJBiMhVPBFwXwFycz0m80bGHb5hgW0chuCrnyNHxujR11c0t7Q4Cm2ljGM0mE+qo49VWZYwPe5JI6qssUqsuy/BayWQ1qAgoP3B0194XMr1ETwAQwAUwAE8AEWAiw3CEyOXDcujpSKBejMG/z6iniXIrCQltX12WPXLxu8y+JzmTgWg4wAwAAAABJRU5ErkJggg=="
  },
  {
   "id": "Plex.PlexMediaServer",
   "name": "Plex Media Server",
   "cat": "Selfhosted Tools",
   "desc": "Plex Media Server is a media server software that allows you to organize and stream your media library. It supports various media formats and offers a wide rang",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEAElEQVR42u2aW0wcVRiAv5nZGyy7LOzSdllgI9QCbU2AoKY0aX1oWmNibQlNWrWJUWNM0xiMsZAoNWp80r6YanwxQa0SK1HTUF+MttqqCU0aVBS0tha5yWW3ssOyuzM7Mz5s6bIFCU32oYvzv5055/zn//7LZOacI7CMTH2GwW0gJXsR/qtPuJ0NXwmIkAuGLwci5prxN9sqkuMi5pr3b45CzkdAyEXvL0ohE8AEMAFMABPABPjfA1was9LYGqSxNcjXP+abEVipWFYyaGDYBkDAm2RoykrfZTuiCA1VcWrLlWXnRuZEvunPJxQR8bp1tm2ao9CpMzhiwzBAEKA6oCAIkNTg0lhqLYsEd5Yq2QE4eMwPwOZggv4he0Zfc9Ms7ftCS84790seR0/4kGPpQDsdRXTsD3HxsoOT51wAtO8L07JV5sSZQo73eAB4YufMigBuKYX6h+xYJYNSbxLx+sxPvy+g+7xr0dirk1baOkuQYyIVJSq7753ljrUq0bjIix/42FkfpdyXBODNU0UMT1k4eV3PhoDCk7tmsl8D5T6VzzvGONUxyiftY3jdGsCNhRdK11kXiipQ7lPpOjLO0QMhPjoyTk2ZQlIT6P7OxUsPTyMKMJcQePVjL88+FMYqGbz8SAirZGQf4MB2mbWelNeCa1Sam2YBGJq0oiTFjK2CgeFUqg1PW9n6fAWNrUG2PFfB4Egqx3++aqeuMsH+7REALv7hIBSReOvQ5IpS55ZqYF7iauauhppc2E57LKEKIKTaPrdG5Tp1ka6iglT0ZqJpcFe+TlgWs/8WmpcPz7q5Z0OcmjKFvit2us8XALDer2KzpAF+G7FRV5ng17/sOGwGrz8+hdOhMx2R6Ol1AlBXmeDb/jxOX0jpuO+uOWKKyCtdxfiL/2ZTRSL7AKGIxKNv+HE6dKLxtKce2zFDsUtHFEA34IsLTt45PEFPbwEj0xb2vlbKer/KwLANOSbiztdpqp2grdMLgMep09YS5uAxP5oOL7zvo7N1HE+Bnt0a2FiuYLMaN4y3SgbP7L7GroYoXpfGni0yAP9EJcKyxNuHJgiuUQnLEr2/O5BjIgFvkuNPT/DeV25CEQmAtpYQJYUahx+8hiDAyLSFd7/0ZO+nvrE1CMBT98/Q3CTTdyVVoA1VCYpdWroKDPhhMA+PU2NjRaoQNR1++tPBaFhinUejriqBJBiMhVPBFwXwFycz0m80bGHb5hgW0chuCrnyNHxujR11c0t7Q4Cm2ljGM0mE+qo49VWZYwPe5JI6qssUqsuy/BayWQ1qAgoP3B0194XMr1ETwAQwAUwAE8AEWAiw3CEyOXDcujpSKBejMG/z6iniXIrCQltX12WPXLxu8y+JzmTgWg4wAwAAAABJRU5ErkJggg=="
  },
  {
   "id": "LizardByte.Sunshine",
   "name": "Sunshine/GameStream Server",
   "cat": "Selfhosted Tools",
   "desc": "Sunshine is a GameStream server that allows you to remotely play PC games on Android devices, offering low-latency streaming.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADBUlEQVR42u2aTUwTQRTH/7v9sJ/QpqVpaClVEAgI1EM5EIOgCRfTE4aDiVc9mHD14MWLBy8evHn0I9GTiQcTjaIJYkKEQjCWsiiltJQWSlvodtul9MMT1dK0amzCLNl32zeT2feb997sm52hUEMeXb9XBAFy8+kdqlobRbLhfwNCCcHwWiC00Iw/aisNgQsttNk/6gXBe4AS4uxXhJAIIAKIACLAsYm0noMpNEp0DPWhpbcNemsTTqkVQLGIfY5HNs2DS6SQ2IgivrGNMBPEXiRODoDN0Y7hGy4oNMqKNpVOA5VOA12zEZYeOwDA896Nz0/ekgFgtJsxOjEGWioRZgg5rw6XGZ/bP8DMi0kEFn4gk+QgU8ihsxhh62tDx4U+qPQacgBoqQSW7tYy3fyraSxNzpee86kMIkwQESaIuZdT6Bzqh7JBRQaAskFVETqpWLJq/0K+AO/HBXKW0UKuUKE7N+qEslEtjBzIJDlwCRZqvbakM7U149qDWwh5/AgzAez4txBdCyOb5slMYs+7OQyMj5TpJDIpbI522BztAIBisYhYYBu+L154Pyxgn8vUBUDi6r98938H2foeQoNJD4PNVH3jQVFQ6TSw9NjRfek8EqGdunzI6gIAAH43gx1/BGq9FlpDY5UfNr+8c9rZBf8cA55NkwEAAHuROFY+fYVn0o2obxOpeLL0JabociKapkFRQGBxlZxa6FB4Ng3f7DJ8s8ulGmlgfARdw46yfoZWszCqUT6VwfTjN8hlc+Uvl9BkAFy5fQ3W3jM1414ql1UYzCVYMpZRc2cLLD12sNFdrM4sIcwEEAtug2czkMplMNhMcI5drAAIfVsjaz+gbdLB4RqEwzX4x75sdBfM1CIZIXTAZ/+pf3wjitf3n1fkxLF54NnEQ5jPWmHusMJoN6PBpIdKr4VcIQdF0zjgs+ASLGKBLfjdK/C7GRTyBXJKiUIuj03vOja96+KmXgQQAUQAEUBgALUOkSGA49aTEUJC9MKhzScniYXkhd9tPVmXPYR43eYnZsoXXBWIWAoAAAAASUVORK5CYII="
  },
  {
   "id": "Syncthing.Syncthing",
   "name": "Syncthing (CLI / Web UI)",
   "cat": "Selfhosted Tools",
   "desc": "Syncthing is a decentralized, peer-to-peer file synchronization tool that securely syncs files directly across devices without cloud servers, managed via a loca",
   "icon": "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"
  },
  {
   "id": "GermanCoding.SyncTrayzor",
   "name": "SyncTrayzor",
   "cat": "Selfhosted Tools",
   "desc": "SyncTrayzor is a Windows tray utility that bundles and wraps Syncthing, making it behave like a native application to easily manage and monitor file synchroniza",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAC/0lEQVR42u2aS2tTQRSAv3uTJrcJiebRplXbWCXalrpoobYILhTEN+LChcWNggt/gLjVtRtxI+5ExK34WKgLwbZQRColbaRamzSahzVJm2fzTlyIwRhaFQu9t9yzuzOH4Xxzzpk5c2cE1pA7jw9XkYFcOfNKWK1PkLPhfwMiKMHwtUBEpRn/u60iChdRabP/uxcU7wFBibPfEEIqgAqgAqgAGyba9RxM0pnZ23GMTscgFtNO9E0moEq+kCJfzLCSj7KUXCCW9BKOuUlkgvIBcDqGOdR/DUlnbugzSDYMkg2LqZPt9gEAZnyPGZ++LQ+Alq17ODp4A1HUKjOE9ndfqjO+VM4x4bmLf3GCbD5Ok7YZi8lJZ+t+9nQcxSjZ5AMgilq22/vr2iY/PsCz8KT2XS4UCcemCcemeTt7j+7O4zTrt8oDoFlvaQiddPbbqvqVapn3/mfyWUYrlWJD276uszTrLcrIgWw+TiYXxSjZa22tlh4uHHlIIPKOcMxNNDFHJP6RfDEtzySe8T5iqPdyXZtG1OF0DON0DANQrVaJJeeZD73mvf8p+UJqXQA0p853Xf/fQRaXPZiN7djMu1c/eAgCBsnKjpYBep2nWE77SaQD8gAA8IXHiSTmMEo2TAbHan9sfrhdo2NX+0F84TFyhYQ8AAAS6QAfvrzA43vCt/gs6WykthMLQv16IQoaBAE+L76RTy1US+xCHG9oFG9otFYjDfVcpsd5ok7PvsWljGo0V0gy5r5FqZxv8IIsAE4fuElH6+Af4l7fsOFlclF5LKNt1n2cHB4gtfKVT8FXhGJulpJesoUETRoJm3k3g90XG2Y8EJmU13nAZGij3zVCv2vkj7qpla/Mfn4ujxAqlrL/pL+U8vF04mpDTmyYB+6/PEe7tY82ax/2LS7Mxm0YJTs6rQFBECmWsmRyUWLJeXzhcXzhcSrVsnxKiUqlRDA6RTA6pR7qVQAVQAVQARQGsNYlMgq4bt0cIaREL/y0efMksZK88Kutm+uxhxKf23wHw4EW0nxKaSMAAAAASUVORK5CYII="
  },
  {
   "id": "AgileBits.1Password",
   "name": "1Password",
   "cat": "Utilities",
   "desc": "1Password is a password manager that allows you to store and manage your passwords securely.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADcklEQVR42u2aSUwUQRSG/+7pHmCYhTVBRoHEgAMIyoElQYaDuCQmIBdAuUP0gMaEAwfjQaMXA+pBDZ4NS6JgPIJhMR4ABVwQBmIiMOMCYZgd7FnagzExoKSargF64rtOv673vfeqpv6qZrCFlTb0i9gD9qq9gvnXb8xeDpwEhFFC4FuBsEoLfmOsLBRurNKyv7EKiq8Ao8Tsb2ohJRtH60VqnkVxbiKKshNgytAjJTEa8To1RBFweAR8XVnHzGcXRj+uYGTKDn8gtDdaSB/Lo+5EGqrMRhhieSIfp9eP3iErOvoW4PEFdg/gVEkKmmqyiAPfaA63gLvdc+gb/bazAJyKQXO9CWdKU6m0wbNhG1o7LAiGxPBPYk7F4EZjPrXgAaDKbMT1hjxwKib8AM31Jhw7kkR9NTEXJOPKuUPhXYVOl+wjyvzDnk94/tKGkPirJViGQaXZiMazB7f0qywzYtyyiv6x7/QroI/l0VSTSfTs8MQSnF4/3L4A3L4AnF4/hieWiXwv12ZBq+HoA5w/mQb9NlcbABBFsgkap1OjriKNLkAUz6KyzLhj/67V5fvBcyw9gOLDibKyL9UMWh6FOQn0AIpyEiUFEKdTy4YoJhyTCMCUrpM0+K2L+TiaGScLIDtDTw8gNSlG0uA/hBB860FZAKlJ0fQApCxrANDy4C1mF92yAHSEcy4semDtL9nXRHPYNUEjd8ubdUCHmxfyJPm4vH56ALblNVkAmmgVotQqST5fCMckArAsyOvnyTkHWu6/k+QzPe+iBzAytSK7Vx1uQdLzo1N2ugCkPUnDHG4BY9MUAQR/CD1Dth0DeDpoJRb9xMtoZ988nB6yKjDMZmXFsmRqy+4S0P1ikf522u0L4E7XLLG6Mmh56DQcdBoOBi2P8oJkIt+2Tgs8a4HwifrmehOqzOHZWj8ZsKKt0xJeTdzaYSFWV1JsYHwJ97pnEXZRHwyJuNr+Hr3DNqqZv/bow7aOVba1QQmGRNx+PIPJ2VVcqs1C/Db3/3aXgLZOCwbeLGHXjha1Gg61x9NQXW4kFjKrbgE9g1Z09S/Cux7YG8frPMeiMDsBRbkJMKXrkZoUgzgtDxGA0+OHbXkNM/MujEyt4PW0HYGg+P9+IDLuyLa6RIYCrlsj45ZSiVX4HXNkVEBpVfgz1sj62EOJn9v8BENDRHvqgDqTAAAAAElFTkSuQmCC"
  },
  {
   "id": "7zip.7zip",
   "name": "7-Zip",
   "cat": "Utilities",
   "desc": "7-Zip is a free and open-source file archiver utility. It supports several compression formats and provides a high compression ratio, making it a popular choice",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACxUlEQVR42u2aPUgrQRDHf+sXJoEUKbQQC4+A2lj4hYVgmyaFlb1EsdBCMAmaxsI6BIyFipWWgqQRAlZiJUJArpF4omWiEoigRsG18nhHvBij914u7wYWhtv/DfPfmdnZPU5QWST1IeK7E/Xi+Jf+Cps4bup3kw2dN/jahM2lyYarb4iC7SMgbLr6NFwNOAQcAg4Bh8C/kZZqQJubm982vLu7y8nJyV9ryRVHLTIzMyOrsf3T8X/VQCKRwOfzmY7R0dH6rIEPeXp6olAomM4Xi0VdHxgYIBqN1uxYT08Pc3Nzv0vgK/H5fLq+trZGLper2VYoFPr9CCwuLhpW5ezsjGAwSKlUwuPxsLOzY8AfHBzQ3d1teLa9vU0+nycWi5FIJNjb2+P4+Bi32w3A/f098/Pz1u9Cj4+PUlEUHROPxw3znZ2dMpvNlr23uroqZ2dnpZRSLi0tSUA+PDwYMKlUSoZCIWt3oY2NDa6urgDo6+tjYWGhDDM5Ocnw8DDhcBiA5+dn9vf3P7X38vKC3+/n/PycsbEx6zvxn80tGo3S0lKejaqqoqqqns+RSARVVT+119raihACKSXNzc3W7EIfcnFxweXlJQBer5epqSlTbCQSobe3l8PDQ5LJpPnVUAiy2SwA6XTa2gicnp7qeiAQwOVylReWlPj9flZWVsjlckxPTyNl5dvr9fU1mUyG5eVlayOgaZquj4+Pm+KSySTt7e2Ew2E8Hg+KonB7e2uKHxwc1PvM0NCQdRHI5/O63t/fb4qbmJgAYH19HU3T0DStYrpZ3ok/xOVyoSgKAF1dXaa4TCZDW1ub4dnd3R2vr68cHR1xc3Ojp47b7ebt7a1+TqMdHR0/OmVa3gdsdaHZ2tr6tuGRkRFKpVLtX9yEcL7MOQQcAg4Bh4BDoCoCwsb+i4ZJITtGQTRcEQu7rX5D/uxhu99t3gE7nuMzRU1AIQAAAABJRU5ErkJggg=="
  },
  {
   "id": "amir1376.ABDownloadManager",
   "name": "AB Download Manager",
   "cat": "Utilities",
   "desc": "AB Download Manager is an open-source download accelerator and manager with multi-threaded downloads, queue scheduling, speed limiting, and browser integration.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACQElEQVR42u2aS08TURiG3zMXOlAaLCS1xELUUjolJoApsbSkEbDwD1xqYuKWsPR3kLh1Ydya+A/ABaGFRG0kJAKxE4y3JnIJKFDAcYVwZtqh4dI5pzlnNfOduXzPed9zmQuBQxmeemSCgTI98ZJUqiMsJ14NCOEhcScQibfkrblK4LxIvLW+VQXuFSA8tr7NQgJAAAgAAeBaUS77gj7Ni9dPpqDI9ks/fvUMXza+s63ASCRRNnkAGNNT7FtoPDZUsS6jp0AIYRegw98O/frtivWB5lb0h2LsAozrdOsf/j3C1u62xUZDbAIQEDyIDlKxhbWPmF7JUbF0OI5GVWMPoL8jhoCvjX5yWs7aADTVg3RXnD0AqzX2D0uY/fwei99WUNxZd7Sa6wCa6kE6TLdq1shj92APJkzMWFToDek2tVwFSIfj0FSPzT4n2zlbf7msOUG6irH/T2kPWSP/f/9TsYCvWz+vZFK7MECguRV9N+ixfbbwDqWjA4sitAqha0H0BLvcXwuVm10z0SQy0WQVyqWw9GPVXQUyF7DC/cg9qLLiHkAsGEanv/38K1ePF8lbd92zkLUjmjDx8MUkfv3eLH8zScabp8/R1NBIDQBvV+drr4AiKxiJJKjYctGomPzx2mhhbZGKDXTegb+ppfYAgzf74NO8VGyu8OHM87IGfYwsyRjtTtQeoNy6vxqAnJGHaZpVP0OIN3MCQAAIAAEgABwBnD4ig4PPrfVhIR5VOM65fjoxTyqczrW+fvbg8Xebf1Opq6zNcBe4AAAAAElFTkSuQmCC"
  },
  {
   "id": "AnyDesk.AnyDesk",
   "name": "AnyDesk",
   "cat": "Utilities",
   "desc": "AnyDesk is a remote desktop software that enables users to access and control computers remotely. It is known for its fast connection and low latency.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACUUlEQVR42u2aTWsTQRyHn9lm08QQwR6licVzKYLgW01IpB9DBYsXv4GXghoQBW8eFHyr2h76HQoFwWqlWHoUQdtYPSgYKzRm282uB21iu2RfZ2M27Bz3hX2e+c0y/5ldgU2rTYyb9EA7NP9SdDonehncjYiIAridiBI1+P2sChFvStR6f38KkU9ARLH3LUMoFogFYoFYAICB/IjzA3P53hRIXZwk++AZyfJEx2vUE6fI3p8mffmKvE67ejR/TQZ86sIkCIF6+izN9Y8Y1fW98CfPkLl+E6EmSYyOgSLQV1f+fwIt+N2WSJCZqliSML59xdyqt+87f0lKEoESsMC35neBOl7E+PyJ5toHAMzad/TlNySLZUQq9cd1dAwxOIj+drn7Ah3hHSWWSBbPSZPwJeAIbytRQ3+9iFooIdLpwBKeBVzD20ls/kBfWkQtlANLeBLwDG8n8XPzr0QJkT7gW8K1gG94R4lXgSRcCQSGd5DYCZCEq3nA1LRwV1UIyw6P2WjIm8i0uVl+PbwXnNQwqN+6wfbCfHsI5I6QuXMXZWiodazx9BGNmSdyZ+LAEiHAey4lfEuEBO+rFvIsESK872LOtUTI8IGqUUeJLsAHLqc7SnQJXsp6QJubpfH8cfuArrNVmdoDD6AM51AOZqXCS1uR6asrmNsa6rHj1G9X2HmxYA1lo0rz/TvUQgltZloKvPStxYH8CM3qmn3kh4cxvmz05q6EEzwgFT7eF4oFYoF+ELD7iEwEPrf2xxCKYgq7zP3zEkcphX9Z++tnjyj+bvMb/a5z6+BJtY8AAAAASUVORK5CYII="
  },
  {
   "id": "AutoHotkey.AutoHotkey",
   "name": "AutoHotkey",
   "cat": "Utilities",
   "desc": "AutoHotkey is a scripting language for Windows that allows users to create custom automation scripts and macros. It is often used for automating repetitive task",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADCUlEQVR42u2abUhTURjHf3fNPrgtZMNSU/G1NKUiCyPRLHtvUWSaYGJE5EvQO1hRWVgYSVFBRRiVfhBJDD9YUClZUUQRQhKJZrI0lRSLvahf3PqgLjUdgneza/f5tHu2M/6/8/zPvec55wo4iKg1STb+gfhQVSaM953wLwufCIggBeGOQBRSEz9aqwKJh0Jqoz86C5LPgCDF0f/LQlIO5UR/GBYaiK+3l0tEtbZ3UN/YLB7Arh1bOJSR5tKRvXKriJKHj8SZAzUV91Gr3Pn2vZ2TF67S0GTAarWKOxkFgQXzg8k/dRifOZ4YTWZWb98jzhxQq9wBuHm3lPrGZtHFA9hsNj7Vf+F20QMANGqV+JO4++cvp1unq/vn/3UXkgFkABlABpABZAAZQAaYaoD4mGVEhIWMKH7853rbr/18vAgPDcJNqUS/bqW9PSjAjy3r4sddXrsEwE2pJDN9JxlpSfa22OgoIocBRYaHErs8CreZbiRv3QBASKA/508c4OPnhqnNQNyKpTx5/hqNRo1O6zGhPoH+czlzNIucc5cxtLSNWx+IWhOPF5vXxFFw4x79/f2sXxVDSflAGZiesg39oD10Wg+qX74FwFOn5VLuMVraOmhp63BYoTkdQKf1YOniSE4fyUSjUSEg2AGKSit4XP0KgI0Jsfj5DGwIzFAo2J+Tx8F9aSTq11Je+WzqLLQpIZart4vJzskjLfs4RpOZ4AA/h306Orv40dVN/rVCUhP1hAT6T8pCkwJYFBFG1aA1ACqf1hC9ZCFGswVLb5+9vae3D6PZjM1qpbOrGwCzpYeL1++QkZ6MYgy7iGohm8025h8eO1sw4nrIMqPjxZv39s9Hc//0eVdbx7vaOtdZyNtrttMfTL7ec3DKzhzAgb2pmExmmgytThE/PziArN0p4gOYLD3MUqvQaT24kpfjkiWC0WwRz0KFxWUTvisg0iZXYXEZom6vzwsOGLG+cWYYWtto/GqQzwekAeDoEBkJHLdOj4JGilkY0jx9SkopZWG41un1socUX7f5DfyNAGPioW/WAAAAAElFTkSuQmCC"
  },
  {
   "id": "Bitwarden.Bitwarden",
   "name": "Bitwarden",
   "cat": "Utilities",
   "desc": "Bitwarden is an open-source password management solution. It allows users to store and manage their passwords in a secure and encrypted vault, accessible across",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAC/ElEQVR42u1aS0wTURQ9b6ZTdFo6kEJtA4lKiRsjaIyJ0URiDaDRRBNDIqAsBIyJhkRX6oJPYtyoIcEVokEiLN2oRNQq4MLE6AJ/KzEmLuQXlQ4wRcrMuDCUT4G8lue00/TuetvOnHPvfffd82YIVrENpwZ1JICN3M8nK31HEhk4DRFiBuCrEeHMBn4pVg4mN85s0V+aBdNngJgx+hElZGaz0P5Q4AlqSyVUFjmQ5xZACFsgug58HQ6hs1fGnecBzKo6uxISeIKOC274CkRDovryg4Kq5mEqElQlVFsqGQYeAHwFIqqLJXYlVFnkiPBNBDX0f1Kgr7EFEALs2yrCIXJL7pmO1p5xNgQ2u4UIX8uj37j1eJxJxM8ezEBjhXORz+uxsutC3DILNjjDrvsqf7QIH88x7kKx2rnDGct2rO9js3j4ZtK4NhqrXSlzLhvN3o8KEwLJMcylCKQIpAikCKQIGE7Awq1NEEwvGEUsFmI8gY2utW3ib79Mzw+LLsF4Ar4CMWZV9mtCRVe/HB6nfYViPDIgoGSHLer/qRpQ1zaKwNS/CfRAoQivW4jPIq4/4cR6K30aQqqOutsj8A8oAIB1VoLG8qz4dSGvW0BzjYuqlH5OqKi4MYQHryfDpXPztAv5HgFxHaeP7bZDDmq4dG8M2goap/vdFC53jGE0oIYF0rWqLBzfY08MPVC134FsB4/zraOYml6srsqv/8Crz8HwZzGNQ8uZbBzZZUdCbWSHdtrwtCkX2/PSFvkXgt+2KQ09jTnMwFMTUDW6i+V7BHTX5+LqySxItvlLSyKHpgonnjTkYEsOnVinPdiiKqFvIyHqxcZzQE2JhLK96bjrD0DTdFQXS8i081FFdnAoxI5AV5+MhnJnVAAkG4eLRzNjLo25jY5JCbU9C+DFe8WwAc0/oKDdL7M9XrfwBNXFEiqL0uH1WKnPbaLZoQeHZtDZJ6PdL7M93E3pgf9JYLWHyDDB49bkUGRmzMIc5uTRxGbKwkKsyfWyhxlft/kLTvjuhpfBRpcAAAAASUVORK5CYII="
  },
  {
   "id": "Blur009.BlurAutoClicker",
   "name": "BlurAutoClicker",
   "cat": "Utilities",
   "desc": "An Auto-clicker with a few advanced features and generally better performance than popular alternatives.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACEUlEQVR42u2az0sbQRTHv7vE7CaLB7GCgiGxhF70ZKCKKJVCT6UiakURiojVoyDiH+FB8KAiilDbHNtTb2IvbY8GkcRojD9D1VLjr82P3aywnmpdU6NgpfPCvOO8Yed95vtm3jIzAnLY4ECXCQZsdMwv3OQTWA78LiAChcBzgYjUgr8eqwjiJlKb/esqkFdAoDj7WSnEATgAB+AA/81s9/1Ae0cvamobb/SfnxvQdQ3Hx3Hs/dhBKBhAKBiAaZpsANw6gK0ANlsBFKUQ5eUePK15hp3tKGZnRpFInNFMIbfHi7b2HnYVmJ4awWp4GQDgcCrw+erQ3PIGgvDn772yqhoOp4J0Ksm2AulUEt++zmN7K2IdWBRRVFRMexdKJZPsL2JZdqLaVwdPxRNL++7uBk5O4mwCvO0fzuk/iv+Cf26CZiHTdQ2fPr7D4eFPmgCSJKO3bwivmjppbKOSJMPt8aK1rRuPSkov+zQ+f4loNIzwyhLbCui6hshaEP73k1m++oYXdFIoFttEJqNb2srKXNTWgPVgzeFU6AC4XI9ht9stbap6yn4hkyQZbrcXra+7s3zrkRDNQgYAhpHBl4XP7CvwN1PVU3yYG0f8HxSzBwcwTROGkUFCPcP+QQyrK8sILH6HpqX5yRw/leAAHIADcID7A+S6RAaB69b8SCGKKvyOOX8WMSUVrsaaX489KD63uQDX6bhpkbnh2AAAAABJRU5ErkJggg=="
  },
  {
   "id": "Klocman.BulkCrapUninstaller",
   "name": "Bulk Crap Uninstaller",
   "cat": "Utilities",
   "desc": "Bulk Crap Uninstaller is a free and open-source uninstaller utility for Windows. It helps users remove unwanted programs and clean up their system by uninstalli",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACDklEQVR42u2az2sTQRTHP7tkk6ZJRUx7KIiWxkQ9Co1etGj1oBdF8CYiaLHU/0BKT6LgRaJnPXoT6km8iYq9NBqtP9BYsRRtE5tgt900m93oevJHEhuFHtwX5h3fW5b3me97M8PMaLSwW8dPePjATk7c1taKaX5O/F9ANAmJtwLRpSXfmKuOcNOljX6jCuIV0CSOflMJKQAFoAAUwH+zwHp/sOf8KPFDQ2vGv7kubsWmXFzky4dZPk1l+DiVAc/zB8BfJTYMQoZBaEMXm/r7iR8copjL8eDyFarLyzJLqDuZZPfoiH8VuH/xEgvZZwAEoxH6BvcxcPYMaL9275tTAwSjERyr7G8FHKtM7u49Ft+8rd/D6DqR7h7Zs1DVWvF/ExudnfQN7qVnx/Y6f+ndDKvFkj8BDoyPtYxbhc9Mpq/JXMhqtk3mxk1WFvIyAQIdHewfu8Cu06dkTKNGOEwsmSB1bpiu3t6f3+w8dpTCy1fMP3nqbwXcSoX882km09ebYskjh+WUUGnmPTW7WufbuHWLsB5oOFcLRqJyAGLb4gRCoTqfbS4JWMjCYWKJBKmR4aZYfvqFzIUM4Kvj8Hrijv8V+JPZSyaPr6ax8gUBAJ5Hrepgmybm3Bzz2SyzDx/hrlbUyZw6lVAACkABKID1A7S6REbAdWt7lJBEFX7k3D5NLEmF33Ntr8ceEp/bfAdFtbZ5qjAKlwAAAABJRU5ErkJggg=="
  },
  {
   "id": "Cloudflare.Warp",
   "name": "Cloudflare WARP",
   "cat": "Utilities",
   "desc": "WARP is a freemium VPN service provided by Cloudflare. Includes usage of Cloudflare's DNS",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACcklEQVR42u2aTUhUURiGn3Pm3plxMGssNU2ajNGyKK2kfxLdZNBmKiFsYwhS1KqWQbipXbRqEYJBiyiM6G9VLVoEBhFSSpBBzUpDMQj/Zrx/LUQppxmsudbc4Xzbwz33fb7ve+89nHMEGWKia4NDDsSKrrhINyZyWfhSQIQXhGcCkV4Tv1irxOMhvZb9xVXwfAWEF7Of0kIKQAEoAAWgABSAV0Nbrol9Gw+g1bYg10RB8+N8H8b6/Apz4AmOMZ27Swm5qpJA7Dq+9Q2/HXcmx0g+vYT58XnutZAsjlDQ8SCteABRWELw5E30+tYcA5A+gq03EIUlSyk8gaNXkKU1/88DQg+h7TiBLKnBHh0Caxa5dusfmETH33SBxL0z/x5ABAopON2LLNuc3curmxF6KCtT/xWAvrs9a/Fzhh5Fqz+Ovq8DZzyOMfgY8/0jcKzlBZDlW1yxjdHfi1Z7GBmOQDiCL9qI1XCKxN1OnKlx900siyP4D51HlmaffftbHON1DyIc+dUalTspaLsFUnMXQN/TTujcC/xNF5Grq7JI+wzmwENmelpxkhMYfd0pHpAV29B3tbnXQlp1M4GWy+k28jDe3sGZHAMjgWMmwUzMDVgGzuw02CbO7NTCj8weHVp41uy/j/31A6KoHLmyAn1/JyJUjFZ3DOPNbXcA9INn04oHlpyt+Ug+u4rR1422PUbgSBciWJT6lS3b5F4FfOvq3F0nVe3FHhsiGLuWITHCPQBr+B1CC7gGYH16iRZtxB4ZTG/y8S9qX0gBKAAFoAAUgALIfYBMh8h44Lg1P1rIi1WY15w/JvZSFX7Wml+XPbx43eYHGHnHFtALO1sAAAAASUVORK5CYII="
  },
  {
   "id": "CrystalDewWorld.CrystalDiskInfo",
   "name": "Crystal Disk Info",
   "cat": "Utilities",
   "desc": "Crystal Disk Info is a disk health monitoring tool that provides information about the status and performance of hard drives. It helps users anticipate potentia",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAC+0lEQVR42u1aPU8qQRSdgegmFBaQQIIUhspEtoEfAAW1jaGFDnspSKwEP3aRUJGQEEo66LXYGAoqAg2NNlLQgGs0NhglAc+rJIKg+zGLLHknmWpn9p5z79zZOzNLyc8AWQ1QtQ9WhfivfKlJiC/kbTEh+SmuFmJyWEzo/akomD4C1KTeJ2uTA1ZCyAmrl6VSKVIoFMju7i7Z2Ngg/X6fDIfDpSSD7pZKpTCL0WiEVqsFURQRDoexubkJVva+NGPIz8NgMIAkSUgmkwgEAqCU/r2AdDoNrXh4eEClUkE8HofH41m+gLOzM7DCeDzG9vb28gTo8fwixGKx5QgwgjwAlMtl4wVcXFwomg7NZhOCIKBerysW0O/3tSS28s6np6cLjXc6HRSLRUQiETgcjsmYTqejKgo8zxsjYJb809PTZAXxer1zx+zs7KieRkdHR+wFCIKAt7e3qTXcYrH8Ou7w8FC1gKurK/YC7u7u4Pf7VSdYtVpVLWAwGIDjOLYCSqUSZFmGz+dT/GKr1Yrn52dNq1EoFFJsR1E1KkkScTqd5Obmhvh8PkUFlt/vJ3a7XVNxFg6H2RZzDocD4/EYABRH4vj4WPP3oNFosF+FWq3WxIASEbVaTbOA0WgEu93OVoAgCFNGfhJhs9nw/v6u66t8cHDALgc+8+ArPnOC5/lvfYPBIOE4TtcmRU0eKFLKcRxeX1+/eUqWZezt7U31zeVyuuui+/t79qXE9fX1XGOz06ndbusWIIoiewGJRGKhwcfHR/A8D5fLhY+PD13ks9msMcUcz/M/GpZlGaIo6iIvCIJx1SilFL1eD0ZBpee17QfK5bIh5C8vL5ezJ45Go6tEXr0At9s9KStY4Pz8fPnHKk6nE5FIBMViEd1u9688z+5gy+v1Ih6Po1Kp4OXlRRH5TCazOidzs/uAQCCAZDIJSZIwHA6NJM9ewGzb2trC/v4+8vk8bm9vkU6nmb7///3AKgigZr5hWptbSjNGga7VPbHZokDX9mcP0/1u8w9TCNYMxrL+6gAAAABJRU5ErkJggg=="
  },
  {
   "id": "CrystalDewWorld.CrystalDiskMark",
   "name": "Crystal Disk Mark",
   "cat": "Utilities",
   "desc": "Crystal Disk Mark is a disk benchmarking tool that measures the read and write speeds of storage devices. It helps users assess the performance of their hard dr",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAC+0lEQVR42u1aPU8qQRSdgegmFBaQQIIUhspEtoEfAAW1jaGFDnspSKwEP3aRUJGQEEo66LXYGAoqAg2NNlLQgGs0NhglAc+rJIKg+zGLLHknmWpn9p5z79zZOzNLyc8AWQ1QtQ9WhfivfKlJiC/kbTEh+SmuFmJyWEzo/akomD4C1KTeJ2uTA1ZCyAmrl6VSKVIoFMju7i7Z2Ngg/X6fDIfDpSSD7pZKpTCL0WiEVqsFURQRDoexubkJVva+NGPIz8NgMIAkSUgmkwgEAqCU/r2AdDoNrXh4eEClUkE8HofH41m+gLOzM7DCeDzG9vb28gTo8fwixGKx5QgwgjwAlMtl4wVcXFwomg7NZhOCIKBerysW0O/3tSS28s6np6cLjXc6HRSLRUQiETgcjsmYTqejKgo8zxsjYJb809PTZAXxer1zx+zs7KieRkdHR+wFCIKAt7e3qTXcYrH8Ou7w8FC1gKurK/YC7u7u4Pf7VSdYtVpVLWAwGIDjOLYCSqUSZFmGz+dT/GKr1Yrn52dNq1EoFFJsR1E1KkkScTqd5Obmhvh8PkUFlt/vJ3a7XVNxFg6H2RZzDocD4/EYABRH4vj4WPP3oNFosF+FWq3WxIASEbVaTbOA0WgEu93OVoAgCFNGfhJhs9nw/v6u66t8cHDALgc+8+ArPnOC5/lvfYPBIOE4TtcmRU0eKFLKcRxeX1+/eUqWZezt7U31zeVyuuui+/t79qXE9fX1XGOz06ndbusWIIoiewGJRGKhwcfHR/A8D5fLhY+PD13ks9msMcUcz/M/GpZlGaIo6iIvCIJx1SilFL1eD0ZBpee17QfK5bIh5C8vL5ezJ45Go6tEXr0At9s9KStY4Pz8fPnHKk6nE5FIBMViEd1u9688z+5gy+v1Ih6Po1Kp4OXlRRH5TCazOidzs/uAQCCAZDIJSZIwHA6NJM9ewGzb2trC/v4+8vk8bm9vkU6nmb7///3AKgigZr5hWptbSjNGga7VPbHZokDX9mcP0/1u8w9TCNYMxrL+6gAAAABJRU5ErkJggg=="
  },
  {
   "id": "Deskflow.Deskflow",
   "name": "Deskflow",
   "cat": "Utilities",
   "desc": "Deskflow is a free and open-source software KVM that lets you share a single keyboard and mouse across multiple computers.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACPUlEQVR42u2az2sTQRTHvzPZbZpo0ipKSyykKvaHBaFaEQlUVBAUKvTag4eAHnv3VHroP9Bjob0UWnoqepDiraIVoZEiNE1RYhRNlCQ0ddNm82vXg23pZmkopK3zwrzjd3fZ95n3Zt+bmWWoYs+mRk0IYBPBEXbQNSay44cBYRQcrwbCqTlf6SsHcePURr8yCuQjwCiOvi2FJIAEkAAS4L+ZUsvDTwIDCHT02vSyYaBklJEr6Mjq20hqG/ieTiAUC+P3ZlocgIPMwTkcnMOpqGh2e9B2tgW9/i48vn4XkXgUcx8WkMik6KUQA9Dtu4TnA09x82KPmBEYfz2D1Z9foDoUNLs9uNLqx/2eW2g707J3j1NREewfRDafw1o8KmYEiuUSktoGlj6vYOzFBN6sh6wv5hzB/kE4FVX8FDJME7PvXyGa/GHRva5TuNPVR2MOGKaJhU/vbPqN9qt0JnEkHoVhGBbNf85XUxqdKEC+VEQmp1m/TIzB6zpNpxLrxYJNczU00gFoVBts2nZBpwHwrzJ7LZppmtByWRoA3b7L4My6NxVLxZEvFcUH4Izh4bWATf8YC4vXzNmc5xxDtx+h/fwFi67pW1iMLIsJoDoUNLk96Gz1415FL7Rb2CYX52tKn2MBGH4wdKh6MP32Zc2N3Iml0H5bO+L1gHJcfU95Z0X2R99CWsvgWzqB0Ncwfm2mIHfm5K6EBJAAEkACHBlAtUNkEDhurY8UohiFXZ/rZxJTisJ+X+vrZw+Kv9v8BZm0z/EM7Z3NAAAAAElFTkSuQmCC"
  },
  {
   "id": "Dropbox.Dropbox",
   "name": "Dropbox",
   "cat": "Utilities",
   "desc": "Dropbox is a cloud storage client for syncing files, sharing content, and keeping documents available across devices.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAC/klEQVR42u2aW0gUURjHf7Pqim0RloWiyEalhQlK+hCIhUFZkYXYU5b24C2lB1Mywii6ID30EKWigRcUsiwqqDBQwp7C0ugGGZWa3YNNLLP1Mj2cJHXb68zqjuwHy+zsOf/l+5/vcr7zzUjYkn2yjCdIjSRZG5I8WnEHiEiaUNwGEZ3mlJ+mqw6Ni05zqz/NCpq3gKTJ1bdwIS8BL4HZIbBiKVxIF9eZxCoOYl8d5G+EU6lg8IdfZjhzB07fAvOo+7CqEIgJh+pMiDNajj15B9l18OCN+ljFBObp4WgKFCWDjw3HG5fhYjsUNcHgsHKsKgSSo6FiDxiDHF+Z9yYoaIThEdex1zsdcGdH/nCRQayiM+LnIzATH1ewqrpQoAHK0iArEawfL4Rc6YD8Bvg6qByrehAnRkBVJkQGW469/Qa5dXD3ufpYVdNogB4ObYHD20DvC6PjUN4GR67Cj9/uw6pezMWGw4lUKL0GXX0zh1VlJw7Qw45YSFoFmQkw339msKpYYH0kVGVARPBUH86rh5Zn7sMqJuBINrGWRZRgVSGwK14UX0sW2J9r+gklzVDdDrKsDKsKgYq9kLvBefNW3hNXV7F59SrtxIWXYGAIDiaLatKeTNQ0xU0wJruOVT0G1hpFNRkbbn1OVx9k1cLTfijZKn4ruw3RYY5jH/W4MQtN1PMnU6emv8l1fZxRZJqoUDH26jPk1MH9bvtYZ88ELm9ky4KgMgM2RUF7N2TXQr8JSrf/v2yWZRGYxZdhscES+/LTLLRVJAnijdDRAykxcD4dwgJtY/pNUNAANx//wypp7CjuC4UshHO7IS3OOVzzQzjQCB8HZrkrMWSGD99F9nBUZFn4vXnMgzpzCStFqbw6xPa8118gpx5aX3hga9HPBwo3w/Gd4D9thxkZg7MtcOyGOGbiyb3RNaHCGuuWi/vOXpHfO3vRTnNXJ8H+JPG9vM25GPF2p70EvAScIVBjr1ODRz9unSMupEUr/NV5DgWxlqwwSdc59rKHBl+3+QMuNWq70KOeXgAAAABJRU5ErkJggg=="
  },
  {
   "id": "ente-io.auth-desktop",
   "name": "Ente Auth",
   "cat": "Utilities",
   "desc": "Ente Auth is a free, cross-platform, end-to-end encrypted authenticator app.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAA1ElEQVR42mNkwAPcPBf+ZxgEYNf2eEZccoyD2eHEeIRxKDgcn0eYhprj0d3KxDDEAdNQC330WBjyMcA4FEMfIwmNemDUA6MeGPXAgAEWahhSmG/F4OGuQpKeTVtuMkyddnI0BkaTEC5QXbuX4czZp6MxMOqBEZsHWpud8cqHRaxk+Pjp52gMjCah0WJ01AOjHhj1wNCsyJ4//8yQkLx+NAZGR+ZGY2DUA6MeGPXAqAeGtgfwTSIzDIHp1uGRhIZiLMDcPHwy8VCKBWS3Dq/FHkNxuQ0A7LxFxofKH4EAAAAASUVORK5CYII="
  },
  {
   "id": "voidtools.Everything",
   "name": "Everything",
   "cat": "Utilities",
   "desc": "Everything is a search engine that locates files and folders by filename instantly for Windows. Unlike Windows search Everything initially displays every file a",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAA1ElEQVR42mNkwAPWRCz5zzAIQMiKGEZccoyD2eHEeIRxKDgcn0eYhprj0d3KxDDEAdNQC330WBjyMcA4FEMfIwmNemDUA6MeGPXAgAEWahhinGbBoOCoTJKeu7tuMVyYf3o0BkaTEC5wpGM/w8uLz0ZjYNQDIzYP2FQ44pXfkraG4efnn6MxMJqERovRUQ+MemDUA0OzIvv68gvDjoKNozEwOjI3GgOjHhj1wKgHRj0wtD2AbxKZYQhMtw6PJDQUYwHm5uGTiYdSLCC7dXgt9hiKy20AVmdG+vUBrnAAAAAASUVORK5CYII="
  },
  {
   "id": "flux.flux",
   "name": "F.lux",
   "cat": "Utilities",
   "desc": "f.lux adjusts the color temperature of your screen to reduce eye strain during nighttime use.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEP0lEQVR42u2aa1CUZRTHf+9ylxVCkA0dZUpQFlxQwnYU8zLhjM44WARTJJRNF7UPTZ+aamrCLh8abUo/NELNpIbojBiYdsGgAiUlDEFuAqZR0wUpEQLZBXH7cGqWXdidJmH3fcnz6X2e58z7nstz/uec53kV3FDmFpsNFVDxbkVxtaaoWfB/o4iiBcHdKaLTmvDOsurQOOm0Zn1nL2jeA4oWrT9mC2mZfCfrxTHRsDlHnvML4UKnRraQvx9krYf0NND97V+bDSqqYU8xWK0q9kBcDGzNgVkGJyspkLYcTHGQvx8az6vMA0GB8FA6rFslwrojmw1OfAsfHIL+ARV4IHkhPPUwhIeNXTteJQqtucfRGyvMkDAf3jsA3zV6SYHgaZBzv2yN8ai3DwpLxOIpiRAW6rgeHgbPPw2n6uD9A9DX70EYTYyDXdtcCw+wvxQGLWCxQtER13xLk+HtVyQ+PKbAogQI0bte/74Tvj5tH1eedg+jIXpIMnpQgcIS2HcYrEPjrx+rkK0zOnA/qRif1zok73LnpUlDIcNM2JIDC+c7zg9fh8u/w7PbZLwzD2aGg59TxDW1w+5C6Or2Egp1dcOr7wiqbMoEfbDM+/lCZISdz1n4QQscPAqffeXoKa/AqM0me/xcKzz+IJgXu+eva4KCIvijR2WZuKcXdhQIqjyRLcltNA1ck9gpP6nyYu5UHTS3Q26Gfa66Fj786L9j/a1+4H+nQIgeQqfbx49muk98qlMgdQm8+YJ9XFQKt0eOzQOqC+LNG+HKVThyHGrO2udfekYC29cHOn6A4eGJ+6ZPfEpe3k2hgALLl0BPHzR3QGoKbMqCGzeg9YLw/NIFhghYvRQeyQCTEXQKdP7sZQ8EBUq1aYiA7S/CwY/h3X2ShVeY7XwrzdB2UXJA/zUwxki+uHsR7D3spVLCzxfeeE4wvqRMGpPsDdKZVZ+BM+ccq9Mko/QPV/vgZK3ExfUR6eIGrVBWKV7zSB5YuxJq6uWDW3MhYgYUfwq1DdKoLLtL6vvXdgp/+hpoaoNLP8G8aNlK5sVwrByOlsucMVZixyMKJMZB7gNixbPNYt31aXDHHBk3tEjQ9vQKf/YGSDGBvz98cQLKqiA4CJ7MhgB/2J4PQ8MwMuLBTDxdD49lwYzb4PNKqGuEaUGQbALTAul5LRZoOC+I1NwOc6JEUdMCyC8SRVcvg9p6+HPAS6VEkhHWrpLA7LgEjW3Q0gEXf4SoSEiKl4ANC4XSMvjyG7hzrtRKbxXcfH00YbVQQAAkxIrl42MFmRpaoaoG6lsgejZsvA8CA+H1Xa67Oa8Xc3NnQfcV8PGR04h7U+UEY88h6RmiIuHXyyoup3/rhox1MNsgAfvyDkEkY4ycyE2k8JNaTs+LlgOvlnZJVty6H5iq/YC7S2Q0cN06NToyLXrhH5mnTk+sJS+MlnVq/eyhxd9t/gLhG4NpH5gcrgAAAABJRU5ErkJggg=="
  },
  {
   "id": "FilesCommunity.Files",
   "name": "Files",
   "cat": "Utilities",
   "desc": "Alternative file explorer.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACc0lEQVR42u2ay2sTURSHvzuTl9o2Uk2rxQdWIlYUEaEYKUJrS10oLgqiQncuivhYunBd3Lhw48J/wYVoQXCj0AciKNUuahpFGquJWluNfQSTzMx1EUNqmzYmJM1MO3c7zOH33d85Z+7cewUrjLbeOYkJxrObVWK5Z8LMwv8HRFhB+EogitXEL9aqYPGhWG32F7tgeQeEFWd/SQrZADbAOgZwlDP4ri0KAb/KhePOgt77OSe58yTJyIReOYDTRxwYElQFqj2ioHerPYIbZ9xcvBsvHUC9V+DdkF9INCZpPaBypcPN7ccJjCKbdL1XlC6FzgecXGp1kS/kUEhnZELncoeL4XGdw7tVPk0blS/i7pbCxAvg+XudgF8t2oGSAnjy1OBgSGM4nBUvJcz+lmzeKJDS5G10MKTxOmxwtTPr0mhEp6khHdowM0Au8Zl0atmXLq9yO1B0Gx0Y03jzcal4gKlZia9GmNeBgTGN0c+5xX+YNGisy4Y1XQ1kxPe05+5MD1+laD+YNdYoM4GjYPGR3OK/xCT3X6Q4tFOlrkYsADBJDfQHNd5GDXpOZsWPTxoMvdMJTxls9wq6mh3sqP3XVFMUcX9QIxg16GlzEYwYDIU0vs1IGn0KJ/ardG/N/aGIxSWb3KLyAA9eavi3KfQ+StDUoHD2qDPvWiWelNx7muTcMWflAfbWK8i/C6wf85K+4RQA8wm5bIoIAV3NTvb4lMoDXOt02X9kNoANYANUEOD7zOrvPn79JUvXRm/1Jbh+ykVtlVgV8dOz6W0V7M1dG8AGWAcAKx0iY4Hj1rWRQlZ0IaN57RSxlVxYqHVtXfaw4nWbP15h+LB21/HlAAAAAElFTkSuQmCC"
  },
  {
   "id": "glzr-io.glazewm",
   "name": "GlazeWM",
   "cat": "Utilities",
   "desc": "GlazeWM is a tiling window manager for Windows inspired by i3 and Polybar.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACsklEQVR42u2aXUhTYRzGn7Pt7By35Zq2D6dtsxk6saaEColaSBBRQRCFEdRFRN106U0XVnTRRRfdBUGxoC4i6iqki2KKF6FQrlAbpO4jpU0P6tS549nm6apoOylJ0TmvnP/lc3hfnt/7fz/O+0Fhk+htD4hQQNwcvEht9I1SsvE/AaFIML4ZiIY088VeNSA8NKS1fnEWiM8ARWLrS7qQCqACqAAqgGyh+6eV0Vr4Ol3wNDlQVW+FsYxFiYmBCBHZTA5L3Crmp5cx85lD5P03zIQ5ZQBQFNB6uh7t5/fBaGE3hCspZWDfY4GvwwUAGAtG8bx3QF4AfYkOZ28fhrfZueWyjFEvbwY0Wgpnbh2SmM/n1jHSN4HRN1NITi1CWM2C3aGH1W2Gp6kC/qNeWCpM8o+B5lN1qGmtLND4FQFPe97i6+hsgZ5e4JFe4BENJTEQCMHX6Yan0SEfgI7WovOCX6K/uvtOYr44RBEY749hvD8m3zTq9tthMDMFGhdPYSwYJWMdcDfaJdrE0AxEkZB1oNRqkGhcfEmiOfaW4crDExvW03dvCMMvw/8/A6xJOgUKmSw5vxL8ivCbNYEm51dimctItPKqUomW+DKPGx2PAQDOunJcfnBcGRmIhhISzdviJKcLxT4msZpaK9Bs1TtR27abDICckMfgk08S/WTPQdi9FjL2A8MvwoiMFHYlo4XFpfvHcOTqAVTW7QJjpKGlNTDbjKhpqVTWfiCfW8ez60Gcu9MF137bT51mdWjrbkBbd4Pyd2T8ioDAtdcIPgqBTwtbKjsbWURyckE5B1uMgUZDVzU8TQ44a8thMDNgTHrkhTzWMlmkEmlw8RSmx+cQ/ZDAXCylnsyppxIqgAqgAqgAfwew2SUyCLhu3R5diMQs/PC8fQYxSVn41ev2euxB4nOb77VY4u2UOe78AAAAAElFTkSuQmCC"
  },
  {
   "id": "Google.GoogleDrive",
   "name": "Google Drive",
   "cat": "Utilities",
   "desc": "File syncing across devices all tied to your Google account.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADeklEQVR42u1aS08TURg9dzqdAqFAIiCPIDsQKOjKgIkiBYxbE0PAjSGICfgTTNy51JWPQAwbI2LEuJIEUV6KbxO0yCskRMVQYhCa0JrO67poKbS0MyOdPgY527n3zne+x7nfvTMECrBf26BIAgxfSSeRnpFkNlwLEWIEw5WIMEYzPtRWBgYHYzTvh0bB8BEgRvT+jhTaJ5BAsHoulpVGkMopj+FFYFXHrNWVwJFiE66etSiO8YpAa5cHKy6afCk0NiPiy3dJcYyFBdpOcclVA+WFDGrLfMG8NcSDqjjXXsHCVmRKDgIEwOVGCzrqOVjMwMKKjEGHqGEOB0KSgMDpKhaHCxjkZBCcO2YGANwd4eHxKoehJI9BQwWbWAJpHAnK55YaMw6kE6y5KfreCqrz2+o4pJgTSKDluM/gTaRuI9T/TlBVmhwrQXMNlxgCeVlbKROUUpUsSvMZeEWge4RXXaep2oyDmST+BC7VceDCpDAhQGcDBwJgbFrE1FJsZXVXBCqLTAHZDAeb/zkFcFujrJYXMvEhQAjQ2ajusapDvqXnlmUMTanLamejBSQeBM5UsSjJU572h6e4P7GlQt3D6rJaVsCg3sbGlkAqR9Baq+793tdCUMO25qZ4qEFW23chq/9E4HyIbIaD00XR/36nsY80yGq2laCp2hwbApFkMxRdL3jwYvguVIusNtdwyM0g+hOIJJvb8XVJwsvZyAU7Oq1/t8pqlc2TZcpDKQVuPuOh1uVfH+BxtFjZb6IEMASQqU4EOvwbkxIGHSLmnTJYk69FiARJpvi0KKm+MzeDwKnh0KOJwOIvGaX5kb3m4Sl6RvlAoV84Ef2B5emkiBsDXn1qoGeUh4eP7I0HftnMsRI0V0dvvNtL0TPG61fEqxsUvRPhddy5viWb7XbfoSZa3HslYN1N9VWhxx8EONd3Lto94pPN8kIGdh0OKD/XZDz5KEB3GeVFoGs4OKyOHxLGZ8Soeplw+4goITY78fisiM9+HacUuPPcJ5sNNhZlBdHfD0x+kzAxLyGmzdxmezzoEDG3LCPFDFysi75wZb9DYn6xtbDiy9G+N0Jg68+2Rp88A5MiFlbk+NxOEyCw42amEaTpcE/1203hFRCfq8XtjF0eCpcH2L+d/m8JKH1EhgE+t+6NFDJiFDZt3jtFbKQobLd1b/3sYcTfbf4CzMRalThsHT8AAAAASUVORK5CYII="
  },
  {
   "id": "Hugo.Hugo.Extended",
   "name": "Hugo",
   "cat": "Utilities",
   "desc": "The world's fastest framework for building websites.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADlklEQVR42u2aW0hUURSGvzMzOpqXLmOlFmV3MxMqLQhDzUQqqCAMCiq6QFe7vvgQPVcPFYRRRNFVeoiCqB4qu2CZXSSKioq0JCtLU1NmzGmc6WFpx1Gbxuo4c2QWDHPWPvvsWf/ea81e/9pHwYO40ne58ANRbuUpv73nz4Z7A0TRg+GegBj0ZnxHWw3oXAx6m/2Oq6D7FVD0OPudXEjPYvr/Ixph4RSYPRGGWaDJDqUVcPoevK7ycxdKGgpbsyEuqouoA649h0M3oc7qZwD69YF1GZCVKFtjnRWOFsGDcrCEQ04KZIyXe9ZmOHEXLpSCw+ljAApi9PqZ0DdUneX8Qmhocu8bHwO5syAhVvTKOulXUuYjACMHwrZsmDBE9LIvsO8qPP/g4dcUyJoAa9Ohf5i0lb6DA4VQUdNDAMxBsCIVFiaDyQA2Oxy/A+dLocVLlwg3w/JUWDBZxnC0wLlHcKpYxtMMQLgZ9i6GMYNFL3oNB66Lzw+MVPvVNMKPFvdng4wQFaHq1Q0wpD9szITkEdL2sR62n4WqbxoByJsL2YlQb4PdV1T/HWaBE6vVfutOwstP7s8mxEL+UlVfdgTe18r19NGwKQsGR8KzSsg9o8FGNiBM/NcF7Dj/z8HnJsVvYEsB2B2QOBRGDdIAQEIsGBQo/+I5UP9Wqr7Bq9aNbrhFAwChwfJdb9MuL2iLG6MhkAv9m8THQJjZva0bbuF7AJuzAum0b1fAZu+8KxsN0CdYJwC2n/3zRhZwoQAAvQFoC8ogo3bWBLeO3Q2m5j2AtsxxbDREhv5/4y3hMCZarrtBbrwH8OazsK6QINg5DyJC1HtOJzR+Vz9dEZuWDn2c7bL4UYNgzyIwm+DFRyiv1ogPjIuG/UsEREMTHCuCS0+8Z2JdzfrKGVKCURQhRpsKoLJWQ0oZHwN5c2B4a+nkbTXk3xBu6zUtNcGiqbB4mmS5LuD2SxmnprEHSL3RALOTYNUMKan8IufXoeKr5ypGWjysSYfovtL2qgoOFsLTSh+UVSJCZBZzUqQi53DCxcfiWtbmziu3MVOtYlQ3wsliuPwEXC4fF7biomBDJiTHiV5rleLV/TIh8jkpkDZOzZMKSuDcQ2h2+FlpcUoc5Gaq8dFeXC649gIO3xSA+Gt53WSE+ZNgTpKQGJtdSowFJd36ewycD+gGgKdDZHRw3No7slE9rkKbzb2HD+hpFdrb2rte9tDj6zY/Aed8VXxtTMxxAAAAAElFTkSuQmCC"
  },
  {
   "id": "MHNexus.HxD",
   "name": "HxD Hex Editor",
   "cat": "Utilities",
   "desc": "HxD is a free hex editor that allows you to edit, view, search, and analyze binary files.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAA0klEQVR42mNkwAPCKlf9ZxgEYFV7GCMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALJZrTg0wYnEwUUcTaFxxmuHDrBVb14a46DEGOmihi09ecZjhw7sFoEhr1wKgHRj0wEotRbKAywXY0BkaTECWA1Jp4NAmNemDUA6MeGPXAqAcYRkfmRj0w6oFRD4x6YNQD5HoA3yQywxCYbh0eSWgoxgLMzcMnEw+lWEB26/Ba7DEUl9sAAFejP3aJMIkeAAAAAElFTkSuQmCC"
  },
  {
   "id": "Tonec.InternetDownloadManager",
   "name": "Internet Download Manager",
   "cat": "Utilities",
   "desc": "Internet Download Manager is a download manager for accelerating, resuming, and scheduling file downloads.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAs0lEQVR42mNkwAMiyhb+ZxgEYEVXPCMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALLQxNC7FicDRVQRHrmLeX4eLNp6MxMOqBUQ+MemDUA6MeGPXAqAdGPTDqgVEPjHpg1APDxgOjI3OjHhj1wKgHRj0wwj2AbxKZYQhMtw6PJDQUYwHm5uGTiYdSLCC7dXgt9hiKy20AU3UyXASzA80AAAAASUVORK5CYII="
  },
  {
   "id": "sylikc.JPEGView",
   "name": "JPEG View",
   "cat": "Utilities",
   "desc": "JPEGView is a lean, fast and highly configurable viewer/editor for JPEG, BMP, PNG, WEBP, TGA, GIF, JXL, HEIC, HEIF, AVIF, and TIFF images with a minimal GUI.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAC90lEQVR42u2ay0rrUBSGv0hjqDGatpZAR0UHJghVnInoWBwIIujAgTjxEXwIX8FHKOpQnAgK6qQIiuAFFSvFC8G2Ei8RIz2DwwlW21rPsZ5G8kMG2WsnWf/+99prryQCFTA3N1egDjA7OyuUswn17Hg1RAQvOF6JSIPXnH/rawMeR4PXRv+tCp5XQPDi6L+bQl5G4LMXtLW1MT09/c8PPj4+ZmlpybsKFAoFfwr5BHwCPgGfgE/g+zPxZ7C6usrd3V1JW7n2uiJwdnbGzc1NWXtHRwddXV0lbcvLyzw/P/9fAh8hHA7T2dlZ0raysuIHsU/AJ1CLVejl5YV8Pl9130p4enoqe69q6wW/JvZkJu7t7QVge3sbAF3XaW1tBcC2bS4uLjBNE4BoNEp7e/u7e+zs7GDbNgCqqmIYBoqi4DgOR0dHZDKZ2ikQCoXo6+tzzxOJBLFYDEmSiEajjI2NMTg4CICmaSQSCSRJKjoE4ffrTcMwmJqaQpZlMpkMDw8PZbPzlymwu7uLrutFbQcHB+zv7wOwtbXFzMyMq1A2m2V9fb1kJh4aGmJxcZF0Ol0/MXB/f49t2yiKUrFfT08PJycnf+18zfZCkUiEYDBILpcjEonQ3NxctOfJZrOYpommaa5qAIIgIEkSAI7j4DjO9xHQdR1VVV1nNzY23CBVFIXu7u6i6WaaJoFAoGjH2dLSwvj4OMFgkFQqxebmZu0IlEo0oiiSz+dJJpNcX1+77ZeXlywsLLzrb1kWoVDIPb+9vWV+ft5dAL5sCqmqiiAI5HI519G38r4O4mpxenpKf38/qVTKVasmQaxpGqOjo8iyjCAIGIZRNMIfQRRFVFUtOkRRZG9vD8uymJiYIB6P09TURCwWIx6Pf60Ch4eHhMNhJicnkSSJq6urqguOx8dHGhsbGRkZKWpfW1sjnU6TTCYZGBhgeHgYWZaxLIvz8/OqVyZ/L/TfCVT6iIwHPrf+jIrMiyr88fnn1MReUuG1rz/rZw8v/m7zC0aXKVUmPr7eAAAAAElFTkSuQmCC"
  },
  {
   "id": "KeePassXCTeam.KeePassXC",
   "name": "KeePassXC",
   "cat": "Utilities",
   "desc": "KeePassXC is a modern, secure, and open-source password manager that stores and manages your most sensitive information. You can run KeePassXC on Windows, macOS",
   "icon": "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"
  },
  {
   "id": "MiniTool.PartitionWizard.Free",
   "name": "MiniTool Partition Wizard",
   "cat": "Utilities",
   "desc": "Comprehensive free partition manager that performs advanced operations Windows natively cannot, such as merging partitions, converting file systems, and organiz",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAB7ElEQVR42u2aS0tCQRTH/yO+oTISa5GBQREZdXWhBUW1yGzTB2gbfYDa1C76BC2C+gBF0LZNJS2kB6jhIxBJzKQX9hKkRViBt1VDeFMiImdkzmr+Z7jc85szM3fmzhBUsMXlKRkM2NLsJilXR1gO/CcghIfAK4GoeAu+NFYVODcVb61fmgXuM0B4bH1FFxIAAkAACICqmfo3D02OzcBpH1H475+usbaxUP5lag3mpldgNNQp6vaPt3B0sl3dDDSbrbBZ7WXre7sGvw2eqS7U7/D+qo4ZgE6bA40NFoW/va0HlqZW9gEIIXBL4//S+n8KcJM9p2WHfRg6rZ7qJlMLOmwS1dfZFHsAgegOLeu0Bkjdw1S7HV6QL5u/QHSXPYCzdBj550eqXZIHBAR6nRFS9xD1X94mkX3IsAdQlIsInfoU3cbZMwqtRv9tppgbxJG4H2/vBaoHnBNw9Xmozj8/IpkOswtQeH1BLHFItc1qh6neTHXo1IeiXGR7Gg1GdyFDucl7ey8gEvez/x3I5e+QysQU/ljiAIXXFz5Wo6XTpAwZwegeP8vpi6s4HnI3VKcyMeTyd+wsp39iq+vzYkMjACD+zIkMCAABIAAEAOsAlQ6RwcFxa210IR6z8Blz7QxinrLwNdbauuzB43WbDzvKnex8BiAOAAAAAElFTkSuQmCC"
  },
  {
   "id": "rcmaehl.MSEdgeRedirect",
   "name": "MSEdgeRedirect",
   "cat": "Utilities",
   "desc": "A Tool to Redirect News, Search, Widgets, Weather, and More to your default browser.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABz0lEQVR42u2azU7CQBDH/0Us4SBChCNW0hPfCvgGHvQ5POnJmz6C3nwCvOiDaGJCYq1AgIOkQQ2gBEyBW8uhHowtoS0hXtglO6fdmTad387MdttdDnPk6vrSAAFyfnbBudk4kh1fBISjwfF5IB7anJ/11QPKxUPb6M9GgfoIcDSOvi2FGAADYAAMYGni/c9NhwdHyCQzNn1/0MfNXdH9YWtenByfwu/322wPj/coSaXlRiASjkCICq72RDzp6DxRKZTfLbjaCrt58mtAjIkIbgZtemF7B+GtCPkAHMchl807jH6B7Fmo+9U125lkGjzPm/1QMAQxJlrXfnbIA5BeJLPN8z6k4mnXupi+lhiApvKK0Xg05fRvGvl8PqQSKVPf7rTR6/fIAzAMA3JFtqVNNpkFv26lk1R+IreIq/UK9IluFe7ePnJTU+doPEJTaZILoGkaao2aNXVGBQQ2AmZfrsgwDIPsafS57Fyg+kRHtV4h/z2gDlUoLcWmrzVq0DSNjtWo5BAFt8gQCfD+8YbBd9/sKy0F6lAlZzm9iBRvi+yDhgGA/ZljEWAADIABMADSAeZtIoOC7dbVSCEao/Dn8+oUMU1RmPZ1tQ570Hjc5gfEWpohhSOnZQAAAABJRU5ErkJggg=="
  },
  {
   "id": "Guru3D.Afterburner",
   "name": "MSI Afterburner",
   "cat": "Utilities",
   "desc": "MSI Afterburner is a graphics card overclocking utility with advanced features.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAFAUlEQVR42u1aW0hUURRdd8ZRMbUSZ6ohsQlHLIdBakIqJcjGgiIoogcVVPQR9VEG1YdSHxZBH6X0+KiQ6iPMIrOssUhRIkGj9KeXmVaSvVQ0nznk6mMT10ynHKfRKx24zJ0z99y799lr7b3OPaPAQyNAjIGmAIqH38au4X/jiKIFwz05otOa8QNt1UHjTae12R8YBc1HQNHi7P8Gof8O/Kk5HBp1QKcDwsOBri5g/XoNOtDXByQnA4mJQEcHkJ0NTJ6sQRJv3Qo4ncDTp8CGDcD9+0B9PTBpEpCVBbS1jSyf+vxQFNJuJw8fJmtqOGjr6yNPnyb37BnRs7xzICSEtFpJvf7XfpOJ3LWLLCgg37wh3W7+VauqIjMzyaCgf+xAcDAZHS3nhYXkokVkaioZHk5mZZE9PZ4NbW8nL10iu7vle3m5OFpcTLa1kQ7HsB0YPgfmzQPmzgXsdsFwZiawYgVw5AhgMADd3UBeHuByCea7ugC9HoiKAkJDgbNngSlT5F6nTgGPHwMlJcDUqXL+/fuwzAkYNmmePAFSUoCEBGDiRMBqBdLTxXiXC8jJAVpaxKj+7dUr+eztlZRaWgpMmABs3AgkJQmxKyv9SOLZs8lDh8j6eoHD5cvkzp3k1at/HjtnjsBRUcglSwR+27f7kcQ/j5MnxfgXL8h16wTHyclkQMDg18fHC8ktFjIiQu0PDPTahgDvK4gi8Pn2DTh6VPJ5cDBw44bAJTcXaGoSbJvNcl1lJVBUBMTEAOXl6r16e702w3sH9Hrg2jUhc2ioGAoAERHA8+eAySQOtbQAnz8LiWfOFFKXlQE9PWOgEt+6BXz5AhiNkom+fgVu3hSCl5YCdXVAba3MsF4vY969A0JCpPq+fOmblY1XR2Ag2dlJpqWpRC4qItesIVevJmNiyJQU0ukkFywgw8LUIqjTCWfy8+X7CHjovZiLi5OZbG0VCAEy206nzPzixSLcmpuBjx+FAwCwcKHAbtkyoKJCxN6oqFG9HvjwQYpZa6v0bdkC3Lkj+v/cOeFIXR3Q2CgwioqSOpKQADQ0SNGz2QSK2dlAZKRIcL9ASKcjly8nL14kr19X5cKzZ+SMGaTNJrl+4LilS8kDB0SKJCaK/jEYRE54UQt0I9L6t29LJB48kL6KCqCqCti8WWZ4sExz965IiIwM4PVrgZbbDRQWqpnMrwua/fuB9nYxpLoaSE0FDh4Edu9W60XAgGzd2SnXNjWpfZGRQE2NyBO/OtDYKBjeu1cwvWkT8PChLFiio4ELF4DYWGDlSpXsQ4nEvLxhL258s6T89AkoKBBRFhcnTtntAg2zGdixQ4je0TG08f2jMSorsvR08vhxlcw5OWR1NVlbS65aRe7bJzrJYPh9bHY2aTT6uQ70byYTEBYG3Lun9sXGAvn5Epn4eODRIyG72/3r2JQUiWBaGhAUNEoRUBS1ypaUSAR6e2WJ6WmcxUI2NJBms5/XxJ6OtWslp5Nkbu7gkJk2jczIEPldVjai5/n2tcqsWcC2bVIfzp8HLBapB8XFIvoiIqQKJyQAV65IpXa5RiSnfRsBnU49t9nIY8fktYrbTTY3S1TevyeTksgzZ3zyzH/zXuhnVpo/X1ZeVit54gQ5fbqqPo3GoVduowah/s1gUDOOwyEQevv2//7A+Nsf8LSJrIXt1vGxQ6PFKPy0efzskWkpCv1tVcbVnz20+HebH5blUCWhTkgaAAAAAElFTkSuQmCC"
  },
  {
   "id": "M2Team.NanaZip",
   "name": "NanaZip",
   "cat": "Utilities",
   "desc": "NanaZip is a fast and efficient file compression and decompression tool.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABpElEQVR42mNkwAPCy1f9ZxgEYGVnGCMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALJZrTg00YHE0VUcT+/P3HUNS7g+HVu68Y6nVVxBmqU+xQxKavPs1w8OyDwRMDLMxMDKEu2kM7CdkYyjHIivMPXQ8wMjIyRLjrDO1MbKwlxaAmJzy0S6EID92h54GLt17A2VpKogz6ahJDywMrdl5h+I/Uvo1w12FgZBxCHnj0/APDsYuP4HxFaUEGC13ZoZUHVu66wvD37z84P8xNm4GZiXHoeODVu68M+07fh/MlRXgZHEwUh1YptHbvNYafv//C+cHOWgysrExDxwMfPv9g2H7kNpwvxM/J4G6pMrTqgc2HbjB8/f4LzqdFkUpTD3z9/pth44GbQ7s/sOPYbYb3n74PXQ/8+v2XYd3e60O7R7bv9D2GF2+/DF0P/P33n2HVrisMoyNzo6MSox4Y9cCoB0Y9QHUP4JtEZhgC063DIwkNxViAuXn4ZOKhFAvIbh1eiz2G4nIbAC2YhVbxNAluAAAAAElFTkSuQmCC"
  },
  {
   "id": "Nilesoft.Shell",
   "name": "Nilesoft Shell",
   "cat": "Utilities",
   "desc": "Shell is an expanded context menu tool that adds extra functionality and customization options to the Windows context menu.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAGuElEQVR42u2afXAU5R3HP7t7u/eS3F3ukpKElxIrYhmgQCOtIxS1tqN1TEtxGByVFq04to6W8d3BUtsBRscZGCcFbQ1aMa0TqSCV1qqonVFedDoWopiBJD0TyMuFmOS43Gt29+kfe9nLGc1QegSO4fnr9tm95/l9f9/v7/f8nmdXYowmDiE4C5o0E+lL753Nhp8MEKkQDB8LiFxoxn/eVpkCb3Khef/zLBQ8A1Ihen+UhM4DOIPNkbegEvCvT5zsOeDmo2aNT7scDMYt/xR7TKoqdWZflGbhvATVM1JI0lkSA4YB23YXs6nBz9Huk/PHVyt0frEswtLvDaIoZxDAngMuHn06SHO7Ouqet8gkkZRRFIFDEcQSo9U6feoQj97Rx2VzkuMPYMsrPtbXBTDMbN/MC9PcdUOERdUJPC7B8kfKmXVhmgdv6Scak3nrAzcbXiihfQRTigyrV/Zz649OjF8MrNkcZOsur329cF4SpyooL9W5ZkHc7nc7TZyasBlZfGWM+r95mfG1NPGkzLsfujBM+O3vA7R1OvjNz/tOfxZ6ZrvPNt6lCWof6qV+XZhbF5+gsdmZ82yRW+DUzJx4aQpp/GxxlBfWhtlwby+qwwL4/Ktent3pO70A3v3QxWPPBuzr1bf1U7MoBsD8mSmOdjtIpbPpxeMycWlZhYY6VWRZ8M0ZKQCWXBXjgRUD9v31dQH2HnSdHgC6AWueCtqaryg1OHAk63FNFcyfleKT/2gjAAhcziyAj1s0FsxN4lCyfY3NGh6XsOf41eYgunEaALz0hpdQh5Vtrl0YZ1dtF+984KajJxtGV1QnaGzWciQ0koGPWzSuuCRhX7d3O3h9r4eGx7uZM91ipfWoyl92F+cXgBCwqcGXMcpk7Z2fUVZicMfSCHU7srq9vDqREwdup5nLQKvG5dXZlFm33ceyqweZfVGaJx/oRc6ob1ODHyHyCOBQq2Z7umZRnKDf0tGKH0bZ1+ikL2INM6VCJxqTciWUYUAI0HWJyjIdgL6Iwhv7PNxzsxUDVRN1Lv2GBe5ot4OmkJY/ALvf99i/m0KqHaiaKlh1Y4Stu3w5q+xwCeFxZxn4tNNhBy/A1l1ebr8+QsBnOSOZkjgRy5rz5n53/gDsa8zKIhqXWf27oH19zYI4TSGVWMICtag6yUct2igGDrU6bf3HkxJ7Drj4Sc2gPc7DtaUMRLPm7G905Q9AW6cVvNOmDLFjQzdNIY0//jW7kN11Q4SG163A+/asJEfa1GwQZxgIdTiYPzOVSQjF3LksYmejuh0+WtpVXn2yi7ISw2YsbwD6M56ZPnUIf7HJi4+F2fnPIvZlvDRrWpr+qMKQLuHUhJ0W3U4TV2Yh8xaZqA6BYUCoQ7XZeO/fLna+U8TWtWECPpPpU4cAGIgq+QOg65Y85MzTviKTLb/uofZFP53HLU/dfG3U1m3AZ4xgwPrPsGf/sdfD8uuidhrd/JLfNh6wq9P0kJQ/AG6XNXhzm4puWAMH/Sa1D/XyxPMlJFMS5aUGkgSmaUmtL6JYtZBqcizsYO7FaQASKZlpU4aIJSQ21pew6eHjtvGxhERLprIdnjMvAKomWqnvcJvK9fdV0NZleb3Ub/DIyn62vGJloSsvSdAU0qiaqBMZlPC4BG6XIJ6UmFyuc/CIk6u+FUcI+MPLflbf1m8bf6RN5cf3VNLVa1FwQWbOvAB48JYBgn5LAgcPa9TcXcnf3/PYIJZ+f5C33nfjcgqKPWZGRibFHoFTFbZ8ij0mAZ/Jm/s9/LQmSlmJgRDw3E4v191daQd/0G9w/4gaKS/7gfBnCr98oiwnvd34gyhrbu/H5RQc71dIpSUmTdBJD0moDoEkYctqSJdQFEFHjwOvRxD0GwxEZe7fWJaT8y+bk2Tjfb2Ulxr5rYXKSw3+tC7MqpsiKJl//fk1L9vfttLnVwIGpRlPOzWBLGPve2U50ydBedCw2Xxtj8c23qHAvcsHqF8XPmnj/+cNjaLAqpsGmHtxihVrJmSWfWVE7TM2mbJMTm10LJydvn59mEtnJ8fnWOU78xI4MhuRjuOnfrAxDKDILU7J+FMGoCgwscyiuSP8/wOYPEFn3M+FplTotHc7aD2m8tS20VvBCUGTJd+1ap3tbxfR0zd6ZW09ZmWdSeVnAMDkzKQDUZnHnwt84TNPb/MhS9b6MeZYZ4KBSScx6RedF43ljHE9F+qLKHT0fHnBdbhN45mXfQhg5ZITfL0qPSaA4RX5/PH6eQDjDWCsl8gUwOvWc0NChcjCsM3nThAXEgsjbT23PvYoxM9t/gsolrAmItomNAAAAABJRU5ErkJggg=="
  },
  {
   "id": "TechPowerUp.NVCleanstall",
   "name": "NVCleanstall",
   "cat": "Utilities",
   "desc": "NVCleanstall is a tool designed to customize NVIDIA driver installations, allowing advanced users to control more aspects of the installation process.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABo0lEQVR42mNkwANSl9j+ZxgEYHbMYUZccoyD2eHEeIRxKDgcn0eYhprj0d3KxDDEAdNQC330WBjyMcA4FEMfIwmNemDUA6MeGPXAgAEWSjTHWZQz2Ch7o4j9+feboW5zDMObL88x1GtKmDAUOvehiC043s5w7N72wRMDLEysDH56SUM7CZkruDJICygOXQ8wMjIxBOinDe1MrC9jzaAkoj20S6FAg7Sh54Grz0/B2erihgzakmZDywPrL8xi+M/wHyUWGBkYh44Hnry/y3D6wV44X05IjcFY3mFo5YGNF+cw/P33B87310thYGJkHjoeeP3lGcORu1vgfHE+WQZrZa+hVQptvryA4defH3C+j24CAysz29DxwKfv7xj23lwD5wtyiTI4qgUOrXpg57VlDN9+fYbztaXMh5YHvv36wrDj6rKh3R/Ye3MNw4fvb4auB37//cmw9fLCod0jO3xnC8Orz0+Hrgf+/f/LsPHiHIbRkbnRUYlRD4x6YNQDox6gugfwTSIzDIHp1uGRhIZiLMDcPHwy8VCKBWS3Dq/FHkNxuQ0AEMOFVpr4AewAAAAASUVORK5CYII="
  },
  {
   "id": "xM4ddy.OFGB",
   "name": "OFGB (Oh Frick Go Back)",
   "cat": "Utilities",
   "desc": "GUI Tool to remove ads from various places around Windows 11",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADCklEQVR42u2aS0wTURSG/9vy6osSRFpbaoAgb2kRtdLoohK3LDQxboii0eDChcENLLSGRIOJr8SoMWrQlXFjXCtGEglVUCkESw0V8dnaB215tKW148JoGKZQLLVlyNzlP+fcnO/ec+ae3BmCJcahAw0UVsHoetBNFntGVnPgywEhbAh8KRAe24JfGCsPLB88tq3+wl1g/Q4QNq4+I4U4AA6AA+AAUjbSEjmZfEMBtDo9yipqIJMXQCzOBggwM+2D02GHxTyEfmMPPk1YV9c5IBJL0NR8Atvr9SCExLQ3vX2Je7cvY9LtTH0KyeRKGM7dgFa3e1nBA4C6VgvD+ZsoLCpN7Q4IhCKc7rgGuUJF0z9YR/HoYResY2ZEIhEUFm1C494mVFbX0uw8ky6cbT8Oj8cdNwBfU11siNd53/5maOp0NM1iHsKFjlbYvn9BOBTCz3AYLqcdfS+eokBVDIVy41/bLIEQkuwcvBnoTX4KCQRC6Pc00jSKonD31kWEw2GGPUVRuH/nCoLBAE2v39mAdXn5yQcor9IgMzOLpo2+M+GH7euiPj6fB4Ov++gB8HjYrN6WfICS0iqGNvZ+JKZfNJtoc/13AKk0l6E5HfaYftFspDm5KagBoZChhULBmH5zc4Eo9SRKPoB/dpahpadnxvTLyMhizuWfST6A18t8d+etl8X0i2bjXcE5EDdAvMUYb/EnHGB0ZBBzQXrOl1eqkS9XLuojyZZCU1dP0yKRCIZNAymoAf8snj15TO9LCMHhY61IS2M2uYQQHDxyknF2GHu74XLakZJWYtxqwVbtrt9t87wcr66pg9vlgM/nAZ/PR0lpJZqPtkK9RUvvhTxuXL/agUDAn7p2Wq5Q4VRb5z+3A9NTXlzqbMe41ZLadtr27TMMbS14ZewBRS1vLYZN/TjT1rLi4BN+sSVXqLBDp0dZhRoyuRIisQSEEMxMT8HpsMFiHka/8TkmPo5xN3PcrQQHwAFwABxAYgCW+ogMFnxuXRspxMZd+BPz2iliNu3C/FjX1s8ebPzd5hfZ1RRl5Zt8OgAAAABJRU5ErkJggg=="
  },
  {
   "id": "OPAutoClicker.OPAutoClicker",
   "name": "OPAutoClicker",
   "cat": "Utilities",
   "desc": "A full-fledged autoclicker with two modes of autoclicking, at your dynamic cursor location or at a prespecified location.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAC/klEQVR42u2aS0wTYRDH/1+RvoE+thdEaCkFbCyCiR48CInowUjEGE8EJRI1yEXj0XgyHn1cAOMjkXDylYDGAySgHjzoxWAbpJRHKUVMKC22pbQldD1JXHahq1K2S3aO05nJ/L6Zr/vNt0uwidy4eZ1GFsjtW3fIRr+RbE6cDwgRQ+KbgcjElvz6XGUQucjEtvrrqyD6ChAxrj6rhSQACUACkAAEk11bGYwymuBwVMNitsJopKBWawAAy8sxhEJBeKcn4XINY+7H9+wCUKnUaDh5Go591SCEfcDNzS1Afn4BSkosqD1yFO6xb+h7/RLh8E/hW8hopHCl7SqqHDWcyXNJRfletLddQ2FhkbAVUCqVaG5qhV5nYOj9fh8Gh/ox459GKkVjd2ER6urqYS21rdloNFo0N11A54P7iETCwlSgrrYeFGVi6Ka8E3j0pAOecTfi8TiSyQSmvBN42v0QIyNOhm1eXj6OHzshTAspFEocOniYoaNpGr29L7C6usqyp2kafW9eIZlMMvT7qw5AV6DbfoBSixVyuZy1+gvBwIY+S0tRjLpHmAnIZLDZKrcfoLjYzNL5fN60fr4ZL69YGQfQavNYusXFUFq/xVCQV6yMAygVSpZuZWUlrR+XDVesjAPEE3GOB1ZuWj8uG65YGQeIRiMsnU6nT+un0xt4xco4ANeG5bMZi/f82+bfcoDJqQlWP1vMVhgN1IY+Go0WlRV2hi6VSsEz7t5+gEQijk+fPzJvCAhBY+NZ5OTksG8PCMGphjOsZ8dX5xde/14ZOUq8/zCIhYUAqwoXW9tRVlYOhUIBuVwOs7kULecuwW53MGwjkTD6B94Ke61CUSa0nL/818eBWGwJ3T2PMTs7I+xxOhCYR2fXXThdw6Bpfmvh8Yyio+vefye/ZQNNLBbDs+c9GKRMqHLUrE1kKpUahBDGROZ0DWNubjY7R8pAYB5D7wakoV4CkAAkAAlARACbvUSGCF637owWEmMVfue8czaxmKrwZ64762MPMX5u8wvI+A6EnDYkegAAAABJRU5ErkJggg=="
  },
  {
   "id": "OpenRGB.OpenRGB",
   "name": "OpenRGB",
   "cat": "Utilities",
   "desc": "OpenRGB is an open-source RGB lighting control software designed to manage and control RGB lighting for various components and peripherals.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAC80lEQVR42u2aX0hTcRTHv7/p/rjpdFug5q5biWZtoUSF9bAolYiIEHwwKutl9lYQ/XmMXgpSCHqcEJIRQfQQRdA//BOJWA8u02VqqfPPkpx/cs5tutuLRtvv6hbZvbtyz+PZOZfz+Z1zfr/z270Ea8j12gMsEkCuXW4hq/1GEjnweECIGAJfC0QmtuCjY5VB5CIT2+pHZ0H0GSBiXH2qhCQACUACkAAEk+T1fJhBx8BSeAgmpggGnREpKi0IIZj3z2J61oPhESd6epvhmehPrHMgRaXFkbILsGw7CEJiJ7XvazuevazDz7kfwpeQXmeE/bQD1sLSuIIHgPytJaiprkd2ZoGwJaRUanCi4iYy0rMi9KPjLjS/u4uR8R6w4TCyswpg23cGW3J3/bbRqHWoqriB+sZzmPNNCpMBW0k1DHomQjfkdqLh4XkMDL5HIOBDMOTHkNuJ+48uwdXXGmGblroJZbYaYUpIqdBgd/HxCB3LhvH0xS0sLYUoe5YN4/mr2wiFFiL0O3eUI12byT+AObcYcrmKWn3v9OiqPr75KXwZaIvcRYgMeea9/AMwm62Uzj32KaYflw2TY+EfIFWjp3TTM56Yflw2qRoD/wAKpYbSLS4GY/pF98DKbsY7QDDgo/fkZEVMv+i+AYAAx7P+O8Ccz0vpos8DLuGyEeQc4GxGjsaOq/lHu/kHGBzupOrZxBRBn5Gzqo9anYGCvP3U+TAw2ME/QCDow4fOJ9SefuzwFSQlyempkchwtPwi1QNdrteYmf0uzCjxtr0R3qkRKgtnq+4gz7wHCoUacrkKJmMRTlbWYnu+jar9N60OYcdpg57Bqcq6vx4H5v0zePD4KsY8n4Udpye9bjga7ejpbQLLhuPy6f/WAcc9+z8Hv+5/bBn0DKyFpTAxxcs3sjQABP6F5RuZ+yO6e5vgmehLzCvlpNeNlrYG6VIvAUgAEoAEICKAtV4iQwSvWzdGCYkxCysxb5wmFlMW/ox1Y33sIcbPbX4BJvAMOSyt7KcAAAAASUVORK5CYII="
  },
  {
   "id": "Oracle.VirtualBox",
   "name": "Oracle VirtualBox",
   "cat": "Utilities",
   "desc": "Oracle VirtualBox is a powerful and free open-source virtualization tool for x86 and AMD64/Intel64 architectures.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACn0lEQVR42u1aTUvrQBS9k6S2VP+AUcSFIPYHKOIH4k7cKVZ04V7RlfgvRCmIUgS3gm78D2Jp3YoNIi7tXqttOp3kvMVD6rRPaZrJ05RcmEVbwj1n7r09Z5Iw+iZsItAviAQR++o39puBt0OEhQH4d0S0sIFvxqpRyEML2+43VyH0FWBh3P2WFooIRAQiAhGBHwvD19V9faRNTxMbHSVKJDwqkU2wLHJvboje3/0pmtdVGx6GODsDqlX4jkoF4vQUtaEhdILFM4H6xgbw9gblUS6Dr697JuBJifWdHTIyGSLWZMs5J5RKRK7bvgUYGCCKx+UvARLb2+QcH6tvIT4/DziOtGnu3R340hLsRMJ7+Q0DfGEBTi4nV0II8NlZxS0Ui8F9fJTyOOfnsOPxjvpWWpoGcXgob4xlwTYMdQR4Oi2Dz+dhx2L+wX8sxuBcXUk5+PJyW9e2pQP6yor02dnbI6rX1f2ZAyR2d6UZas7pS8jY+Hgj1/MzudfXygUJT0/kFgqNnBMTCgn09zcSWVZgqopisZHTNBVaCcb+0/GKBeOFUCo1cqRSgRFiqZTUquoI3N5KpdVmZtSDHxkh7fOs5fPqCDiXl7ID3N8nisWUto5xcECkaV/m9KfEhgH34UHWgouLzhS4eek6RCYjC9n9PWxdV2vm+NwcIESLYvLVVdjJpHfgPT3gi4twCwXZStTr4FNTAZm5rS0yjo5ah1iIv4MuRNstw0zz32Zuc5OcbDa48wBfWwNeX9Xb6ZcX8HQ6+POATYTa4CBENqvmXFAuQ5ycoGaaHc2QvztzySRpk5PExsaIenu9XVupEIpFcnM5omo1urUYEYgIRAQiAj9E4LuHyBSCx63d0UJhrMIH5u4Z4jBV4TPW7nrZI4yv2/wB7+rZAbyIBiEAAAAASUVORK5CYII="
  },
  {
   "id": "Parsec.Parsec",
   "name": "Parsec",
   "cat": "Utilities",
   "desc": "Parsec is a low-latency, high-quality remote desktop sharing application for collaborating and gaming across devices.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABkklEQVR42mNkwAMaZnn+ZxgEoCFtOyMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALpQb42eUzGKq745T///8/w6/f3xg+f3vH8Oz1bYar9w4x3H58muH///+DwwMEKxpGRgZ2Nm4GdjZuBhEBWQY9VSeGJy+vM6ze28Hw6evroZmEZMQ1GeJ92hlYWTgGZwws3VHLcOfxWQYGBgYGLg5+BlU5UwZPy3QGdjZuuBohPikGS91AhkPnlw/uGPj24yPDxVt7GHafnIchp6loNXSS0N2n5zDEBHklRotRunlAWdoIQ+z95xeDvxjl4uBjUJUzY3A1T8KQu/7g2OD0QLRHM0E17z+/YDhxecPgjwFs4Onrmwyr97Qz/Pr9fSh44D/Dr98/GD5/ewttShxmuPXo5OBuSiBXZKOt0VEPjHpg1APD2wOjI3OjHhj1wKgHRj0wwj2AbxKZYQhMtw6TWcohGAswNw+fTDyUYgHZrcNrscdQXG4DAOoKiguM2FR1AAAAAElFTkSuQmCC"
  },
  {
   "id": "Giorgiotani.Peazip",
   "name": "PeaZip",
   "cat": "Utilities",
   "desc": "PeaZip is a free, open-source file archiver utility that supports multiple archive formats and provides encryption features.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABlElEQVR42mNkwAOyJ/v9ZxgEYGruJkZccoyD2eHEeIRxKDgcn0eYhprj0d3KxDDEAdNQC330WBjyMcA4FEMfIwmNemDUA6MeGPXAgAEWSg2IdsphsNRyxSn///9/hh+/vzN8/PqO4dGr2wznbh9luPrwDMP///8HhwcIVjSMjAycbFwMnGxcDBKCMgxm6o4M91/cYJi3o5vh/Zc3QzMJKUpoMOQFtjCwsXIMzhiYtqmR4dqjcwwMDAwMPJz8DNryxgwhdqkMnGxccDWi/JIMTgZ+DDtOrxrcMfDl+0eGkzf2MWw4ugBDzkDJcugkoRuPz2OICfNLjBajdPOAhqwhhtjbjy8GfzHKw8HHoK1gwhBgnYAhd/HeicHpgSy/eoJq3nx6wbDvwsbBHwPYwMOXtxnm7uhi+Pn7x+D3wH+G/ww/f/2ANiXuMJy/c5Th8oNTg7spgVyRjbZGRz0w6oFRDwxvD4yOzI16YNQDox4Y9cAI9wC+SWSGITDdOjyS0FCMBZibh08mHkqxgOzW4bXYYygutwEA2wOK2pLI/DQAAAAASUVORK5CYII="
  },
  {
   "id": "Fleex255.PolicyPlus",
   "name": "Policy Plus",
   "cat": "Utilities",
   "desc": "Local Group Policy Editor plus more, for all Windows editions.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABi0lEQVR42mNkwANyXMv+MwwCMGV3FyMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALpQZEFYUwWHqY4pT///8/w49vPxk+vv3E8OjWE4bzBy8xXD11g+H///+DwwMEKxpGRgZObg4GTm4OBgk5MQYzFyOG+9ceMsxvXcbw/vWHoZmEFLXkGXK70xjYONgGZwxMr57HcO30TQYGBgYGHn5uBm0zDYbgLD8GTm4OuBpRKWEGxyBbhp3L9g7uGPjy8SvDyd1nGTbO3oYhZ2CjM3SS0PWztzDEhCWFRotRunlA01gNQ+zt83eDvxiFZWL/VC8MuYtHrwxOD2S2JhFU8+b5O4b96w4P/hjABh7efMwwr2Upw8/vvwa/B/7//8/w68cvRFPi0CWGy8evD+6mBHJFNtoaHfXAqAdGPTC8PTA6MjfqgVEPjHpg1AMj3AP4JpEZhsB06/BIQkMxFmBuHj6ZeCjFArJbh9dij6G43AYA50+LkInU+WUAAAAASUVORK5CYII="
  },
  {
   "id": "BitSum.ProcessLasso",
   "name": "Process Lasso",
   "cat": "Utilities",
   "desc": "Process Lasso is a system optimization and automation tool that improves system responsiveness and stability by adjusting process priorities and CPU affinities.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABkUlEQVR42mNkwAMC2wv+MwwCsL5yAiMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALpQZkeYYzuOhb4JT///8/w/dfPxneffnIcPf5Y4ajNy4wnL17jeH///+DwwMEKxpGRgYudg4GLnYOBhlhcQZ7HROGm08fMPRuXMjw5tOHoZmE1KUVGBojsxk4WNkGZww0r5rJcP7eDQYGBgYGPi4eBmNlTYZklyAGLnYOuBpJQREGX1MHhtXHdg3uGPj07QvD/sunGRbt34QhZ6GuN3SS0IX7NzHExAWER4tRunnAQFEdQ+zlh7eDvxjl4+RmMFbRYohz9MOQO3Hr0uD0QG1YOkE1Lz+8Zdh8+uDgjwFs4PbzRww9GxYw/Pj1c/B74D/Df4Yfv37BmxLHblxgOH3n6uBuSiBXZKOt0VEPjHpg1APD2wOjI3OjHhj1wKgHRj0wwj2AbxKZYQhMtw6PJDQUYwHm5uGTiYdSLCC7dXgt9hiKy20A1veK0QaHqNcAAAAASUVORK5CYII="
  },
  {
   "id": "Proton.ProtonAuthenticator",
   "name": "Proton Authenticator",
   "cat": "Utilities",
   "desc": "2FA app from Proton to securely sync and backup 2FA codes.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACRElEQVR42u2a30sUURTHP7NuWoLZVmugIYQoSC4EkSn1UoGEILI9mL2J2lPZP+CrQY+hRBBEUFoIET2UD4Lgg1mgkLkV4SLiLxRxYUOobHWmhyFQZ3Zyd21mzjoH9uXemdnzueecO9977yhYWEe9puEC6xlQlGR9ipsd3w2IIsFxKxCfNOd3+upDuPmkjf7OKIiPgCJx9A0pJNn8qd7Q1QuHA6n/kboJ8RjMRWFyFCbewUbCAYC0Q50DR4v035kL0NACrx7Bp1GhKRQIQlsnhNshuVAQUAOXwtDYKryIL1+DqmoHa2B8GN4+s5irFQgch1AtXKwH/wHjNeGb8HUcVNUBgF8/ILZsfc3qEkQjMDYEt+5CfsH2/mAxVJ6FL2MuT6H5aeh/YN4XqhFSAxMj8D1mbD9ZZkMNTH82hn9lIbVnaBoszkDhse3tBUdsAHhyb2+ikJtnAqYKSaGD+VBaYWyPrwoBuHrDPAIz31yshQBy/FDXpL99zezjiEMAwWI4VWmtUgNFcPqcLubMLBqBuSmbAUrLobENykOZDUDiN7x8aLOUqK2D67d1mZyJaRq86IalWRsBQjXQfCczGQyw/hOe308v99MGyDsEzR2ZOa9pEPkArx/rGsnWFVn1leRvzLV48rk8sa4vKWenYPL9v8XffwOoOm/ePtgPA3362tfVi/oTJeYK881TIdsq/lwTgKjwfSFV9Ta2PAAPwAPYrwDe+YDjAFaHyAg4bs2OIpYYhb8+Z880KikKW33Nro89JH5u8weR7aSoYo0s6AAAAABJRU5ErkJggg=="
  },
  {
   "id": "Proton.ProtonDrive",
   "name": "Proton Drive",
   "cat": "Utilities",
   "desc": "Proton Drive is an end-to-end encrypted Swiss vault for your files that protects your data.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACQUlEQVR42u2az0sUYRjHv+87js26ue0qIoy6EAUpsqJCtwg1pAgPSUc7FP0JnuvYKbtbBB36A/QiKLjWpUvQD0UDEVFJxEyt3R2d3Zl53w4i1e7Ousm7Nu/yPjCHYd6X+X6e53mfed93XoIStnNnjCMA1jQxSvyekSALLweEyCC8FAiVTXy+VgrJjcrm/fwoSB8BIqP3C1JIASiA01tN2S01Cr2jBTQSKvqY/TyAs7QJcB48ANpUjwuP70JrbSjZzl3ZRvrZFLyt/WClUPjeNdBoHXjGProcr7g3LjcjOjYC40YnQEiAyygl0LviOP+w3zcqLHUI9j39bylFCHjOhT0zj+zckrgUij4d+eueH2RxOPkBP0ZfI3z/Ooxb3QXzWhoJ+Y6Xk0xvN0FCtbCnPokBqLnUXPiSRBz29DysV2+Re7+KcwOdAPVJGw5wy84rChr0dhNaS6xol7rhq+IA/My42QU90Qbr5RtYL5Lg7He6EEMH0fyHGHcZ2F4aoaFehB/0FUawsV5wGfWrrmYMkUfDp+rrLGwg9WQSWlsjjMFEGUutgH3I9EQcxu0eZJOL8n6JNTMGtm+puZACUAAKQAEoAAWgABRAxQBcr7Iqiiw7ueOKA8h9Xj9zzzof18UBZMZn4W3snpl4d20HmedJwbsSlEC/YoLGwkLFet9S8L7uorb34tFuxl4GzvIWwLjgJSXjcL5sVszr2XfLqgopgP8CUOonMiT43VodKSRjFI41V88glikKf2qtrsMeMh63+QUz9sFWzJgB1AAAAABJRU5ErkJggg=="
  },
  {
   "id": "Proton.ProtonPass",
   "name": "Proton Pass",
   "cat": "Utilities",
   "desc": "Proton Pass is a cloud-based password manager with end-to-end encryption and unique email aliases.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACRElEQVR42u2a30sUURTHP7NuWoLZVmugIYQoSC4EkSn1UoGEILI9mL2J2lPZP+CrQY+hRBBEUFoIET2UD4Lgg1mgkLkV4SLiLxRxYUOobHWmhyFQZ3Zyd21mzjoH9uXemdnzueecO9977yhYWEe9puEC6xlQlGR9ipsd3w2IIsFxKxCfNOd3+upDuPmkjf7OKIiPgCJx9A0pJNn8qd7Q1QuHA6n/kboJ8RjMRWFyFCbewUbCAYC0Q50DR4v035kL0NACrx7Bp1GhKRQIQlsnhNshuVAQUAOXwtDYKryIL1+DqmoHa2B8GN4+s5irFQgch1AtXKwH/wHjNeGb8HUcVNUBgF8/ILZsfc3qEkQjMDYEt+5CfsH2/mAxVJ6FL2MuT6H5aeh/YN4XqhFSAxMj8D1mbD9ZZkMNTH82hn9lIbVnaBoszkDhse3tBUdsAHhyb2+ikJtnAqYKSaGD+VBaYWyPrwoBuHrDPAIz31yshQBy/FDXpL99zezjiEMAwWI4VWmtUgNFcPqcLubMLBqBuSmbAUrLobENykOZDUDiN7x8aLOUqK2D67d1mZyJaRq86IalWRsBQjXQfCczGQyw/hOe308v99MGyDsEzR2ZOa9pEPkArx/rGsnWFVn1leRvzLV48rk8sa4vKWenYPL9v8XffwOoOm/ePtgPA3362tfVi/oTJeYK881TIdsq/lwTgKjwfSFV9Ta2PAAPwAPYrwDe+YDjAFaHyAg4bs2OIpYYhb8+Z880KikKW33Nro89JH5u8weR7aSoYo0s6AAAAABJRU5ErkJggg=="
  },
  {
   "id": "qBittorrent.qBittorrent",
   "name": "qBittorrent",
   "cat": "Utilities",
   "desc": "qBittorrent is a free and open-source BitTorrent client that aims to provide a feature-rich and lightweight alternative to other torrent clients.",
   "icon": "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"
  },
  {
   "id": "RevoUninstaller.RevoUninstaller",
   "name": "Revo Uninstaller",
   "cat": "Utilities",
   "desc": "Revo Uninstaller is an advanced uninstaller tool that helps you remove unwanted software and clean up your system.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACGklEQVR42u2az0sbQRTHv7NJTDCpxWoSrRSJ1aSk4g/8QRGstIrgxYIXj9JTr/bf6KlXeysFwbNQUVEh0YO/UGutCVitByX+wki6mmQ3m560rkuitKLzwrzjvGV5n/m+93Z2Zhiy2Of+oTQ4sL6PvSyTj/Ec+E1AGIXAs4FI1IK/GqsE4iZRm/2rKpBXgFGcfUMKCQABIAAEwL2Z+X9f0NLbhMoXnoz+lKpBiSuIHcSwv3WEn/O/EI2c8ANwnZnMEkwOK2wOK5yeYvhfebE6vo7lke80U4gxhppOPyoay/lVYGIggJ1QBCazhAJXARq6a/DYV6J7xt/mxebCNt8KpFQNx7tRBL/MQktpOt+jskIwidFIoYScgHx8aviVsljNdNuomlSRPFNoANgcVtgL83Vje5uH/LfR8yJufFMLyfR3rtJaGt/GfvAL0P7uZUZfMq5gZnAOB1uHND5kly12JGPyUwAn+zGaa6EHRXZ0ve9AqdfN91JiYiCAnXAE9of5eNZaheevfRe+PJsFbW9bMPxh1NhauVIgDcjRUywOryAU3NC58mwWNPfU00mhpa+rSMgJ3diT6jI4y4toAChxBWtTYcN4XVc1nSIOBTcQ/61XodTnhstTTANATapYmwrdugp32kbD00YVSqpccD91ip05ASAABIAAEAD/BpDtEBkEjltzI4UoqnAec+4UMSUVLseaW5c9KF63+QMKy7ObcBLUSgAAAABJRU5ErkJggg=="
  },
  {
   "id": "Rufus.Rufus",
   "name": "Rufus Imager",
   "cat": "Utilities",
   "desc": "Rufus is a utility that helps format and create bootable USB drives, such as USB keys or pen drives.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACLElEQVR42mNkwAOyK+r+MwwCMLWjiRGXHONgdjgxHmEcCg7H5xGmoeZ4dLcyMQxxwDTUQh89FoZ8DDAOxdDHSEKjHhj1wKgHRj0wYICFUgOig/0ZLE2McMr/+fOH4fuPnwyv375juPfwEcPJcxcYnr98NXg8QNACFhYGXh4WBl4ebgYleVkGZ1srhh37DzFs3b1vaCYhRkZGBk8newYzQ/3BGwPT5i9muHbrDgMLCwuDuIgwQ4CXO4OmqjKKGkcbS4ZT5y8O7hj48+cPw9MXLxkWrlzD8PfvXxQ5GUkJBiYmpqGRhL58/cbw7sNHjKTEzsY2dPIAel/w169fDN9//BgaHuDl4WYQFOBHEbvz4NHgL0ZhmTjI24OBmZkZLv7v3z+GHfsODF4PZCXG4pT7/uMHw+LV6xnuPXw8NCoyZPDm3XuG6QuWMLx8/WZotoVEhAQZSrJSGdSVlQZ3U2La/MUM12/fZRDg42OwtzJncLGzhstxcnAwpMSEM7RPnM7w7sOHwRsD////Z3j/8SPDhu27GA4eP4kix8nBwRDi6zl0ktDmnXsZvnz9hiKmp6XBoCgnMzQ88OPnT4a9h49iiHu7OA2dTHzw+CmGL1+/oohpqCozKMnLDQ0P/Pr1i2HPIcxY8HF1GjrF6KHjpxg+f0GNBTVlRQZVRYXRkblRD4x6YNQDox4Y9QB5HsA3icwwBKZbh0cSGoqxAHPz8MnEQykWkN06vBZ7DMXlNgB3FrVidxOAngAAAABJRU5ErkJggg=="
  },
  {
   "id": "WhirlwindFX.SignalRgb",
   "name": "SignalRGB",
   "cat": "Utilities",
   "desc": "SignalRGB lets you control and sync your favorite RGB devices with one free application.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADA0lEQVR42u2abUhTURjH//dlm86cm9vMiZk4NfEFNC0r7Q0qp2ViEUKC9EZ+DfwmBEEf+iYIUQTRh4LqU2GWGkG4ZhplvrGQUufKzXdrc85tbnN9CEdzbBlGniv3+XbPfe7h/zvPc8557rmXQhir1Rz0gQC706alQt2jSBa+FhCKC8LDgdBcE79aKw2OG8210V8dBc5HgOLi6AelEA/AA/AAPMCGGfsvO4uSSLDvaCmyCgqRsD0Z4i3R8Pl8WFywwWFfgGVuDuNGA8zGUQzp+zFtNpGzD+Ts3oNzdfWIkkjW5N/e/BSPbzWSEYGktHTUXr0OlhVwM4Uqai4FiHc5nXhy9zYG3nfBZvkBUWQkVEnJyC4oxN4jJYiRK8gBYFkBduTmBbS1ProP7Ysm/7XH7cawfgDD+gE8e3APRcfKEC2VkgEQLZUGpc73memQ/steL3StzeQsox6PJ6jtcMVpSGSy/zIHmILU5Gvr6WDJ6URx6QlEiMX+NplCiUPlp5CSkQmZMg5CkQiLNhvc7iUyy+mSM2dReeFyWB+fbxkmwwg+6tqha2mG3TZPRgQAwDD4Ccp4FRJT1KFHiqIQEytHRm4+9peVY+KrEVPmMTIAAB/6OnX4NvwFMXIFYuO2gqJCHuVAIBQir+gAet/qsGC1kADwy6bMY+h61YY3z5tg/DzoX42ksXJQdOB6QTMMKArQf3hHTi20YjarBT0dWvR0aP01UuX5WhRrjgf4bVOncaMatc/P4+HNBriXXIHhZ1kyAK7caEBm/q6weS8URYBhAgVbZmfJqIVSs3KQkbsTs5MT6Na+xpC+H6ZRA+xWK4QiERJT1DhZcxE0wwQ8N9jbTdb7gCJeBU1VNTRV1X/0nZ2cwNuXLWSkkMvh+Cv/ceMoGuvrgubEhu3ELCuAOisb6sxsJKWmQ6lKgFSuhEgcCZpm4HI4YJmbgckwgr5OHXo7dVj2evmTOf5UggfgAXgAHmD9AOE+IoMDn1s3RwpxMQormjfPJOZSFH7Xurl+9uDi7zY/Ab9/CowJb7KyAAAAAElFTkSuQmCC"
  },
  {
   "id": "GlennDelahoy.SnappyDriverInstallerOrigin",
   "name": "Snappy Driver Installer Origin",
   "cat": "Utilities",
   "desc": "Snappy Driver Installer Origin is a free and open-source driver updater with a vast driver database for Windows.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADD0lEQVR42u2aS08TURSAv5lOS6EtbaEYoNb6wEcRa9AYEh/EV2KiLkT9AyYsNHFl/AH+AOPahYmJMS6MiTHqUkFFjUohPkAsCgqFgtYW7MOOLa0LI7E0RY0k3iFzdnPuyc35zjn3zn1JzCPt54/lEUAuHL8olWqTRHb8T0AkLTg+H4isNefn+iqjcZG1Fv25WdB8BiQtRr+ohHQAHUAH0AH+mygL2ZnVbGXb2u2s9zRR73RjKbOQJ09KTZFSU0ylYoxHxwhFQwTDQT5OT4oD4F/m59iudqxma1GbvcKOvcJOnbMOn7sRgI6+u1zpuiwGgLdmOSf2nUSRFW2W0KEtbQXOq1mVa4+v8mLkOV++fsFsNFPnrKfJs4Gta7bhsDjEAVBkhXVuX4HuduAmnf0ds9+JmQSD4SCD4SA3uq+zfe0ObOWVYgDYym1FpRNNREva53I57r++J840ms3NFOn2bNhL5QJF+Hdi2HSw+cy/dPAtq9Lqa8VsKp/VOS1OdjftYeWSVVRZqzAaTKTUJJmZjJiD+M6rOxxpOVqgMxqM+L0b8Xs3ApDP5xn9PEpg6Bn3+jtJqkkxMgDwbvItLlsNnmpP6Y2HJGGvsONzN9LauJNwbJzJ6QkxAAB63/cwEvmAw+KgylaNRMmjHIwGI5tWbKZ3OEA8HRcDAGByeoJHbx7S2dfB8Kdhoskfs5GjwoEkFQLJsowEvBx5Ic5a6KfE03ECQ90Ehrpn10iHW46yY11rgZ3H5dXGajSRTnD5wSUy2W+F6ZcNYgCcOnia9Z6meeu+TCnDMOeHN5WMiTGNrq5dg8/dSCQe4enbJwyGg4SioyS+JjApJpZWezi0pQ1ZLoxXf6hPrP2Ay+Zif/MBaD7wW9tIPELXmy4xSiidSf+V/Vh0jHO3zhaNCf7XwZYiKzTUNrCqdjVel5eayhocFidmkxlZklEzKrFkjNDnUXqHe+h5HyCXy4mzlMjmsgyMDzAwPqBv6nUAHUAH0AE0BjDfJTIauG5dHCWkxSz89HnxDGItZeFXXxfXYw8tPrf5DnkhDrponwxlAAAAAElFTkSuQmCC"
  },
  {
   "id": "StartIsBack.StartAllBack",
   "name": "StartAllBack",
   "cat": "Utilities",
   "desc": "StartAllBack restores and improves Windows taskbar, Start menu, File Explorer, and shell UI behavior.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADA0lEQVR42u2aTUwTQRTHf7stH90CrZbvQhUwQPiIaAQiKNGL0RgxJMaDJ0/izZOJRw/evHnCuzEmJl6M8WCMQUE5kFpFBFpooJaW2kKpbWkLpfVgREsDaiRhl+y77ezL7P83773JzM4IbGN3r99PIwO7OdAvbPVOkLPwvwERlCB8OxBRaeI3axVRuIlKG/3NUVB8BAQljn5WCqkAKoAKoALsmml3sjOdPp+WrnpqmqoxVe4jX8ojnYbESoJ4bJXocpSAJ4jfs4Tb4SX4NSQfgNoWC+eunkKnz8/+iEFCb5AwlRuxNJoBeD84zstHw/IAKLMUc7H/DBqtqMwUOtHbniF+LZFk8MkIM2MuVsIxcvNyMFUYqWm20Hy8ngKDJB8AjVbE0mDOaBt5bsX2+vPGcyy5jnt6Aff0AsNPR2npakAq1MkDQCrUZaXOt6XIlv6pVIqPQxPymUbXk6mstqOnW5CKdMqogZVwjMhylAKjfqOtoqaUa3euMDc5z/y0F58rwMKcn0RsVZ5FbH01Tk9fR2bHORrqWi3UtVoASKfT+N2LTFmdfHgzQTya2BEAzZljF27/bycepw9jcRElVaatNx6CgN4gcaDRzOGTTSx6gwR9IXkAADhss/i+BCgw6jHsL9zih82v6NQfqcFhmyUWicsDACDoCzH+zo5tcBzvnJ9w8MdspDdICEImkSiKCAg4P7nksxbaKOxIHLvVid3q3Fgj9fR10NrdmOFXWm1Sxmo0Fo3z4uEQybVk5sc1ojwALt84z8Gmqu3zPlebJTiyHJXHNGo+VM6lRjOhQJjJ0Rnc01787kVi0TjaHC2lVSa6e9sRxUyAuYl5ee0HDMWFdJ5to5O2P/qGAmHG3k7JI4VWE2v/5B/wLPH43rOsmti1CAzceoC5tpzKunLKLMUYS4ooMErk5uUiigKriTUiy1H87kUctlkctllSqZR8lhLryRQuuweX3aNu6lUAFUAFUAEUBrDdITIKOG7dGymkxCj81Lx3ilhJUfhd69667KHE6zbfAZrIF2zjm4WxAAAAAElFTkSuQmCC"
  },
  {
   "id": "Tailscale.Tailscale",
   "name": "Tailscale",
   "cat": "Utilities",
   "desc": "The Tailscale client allows you to connect all your devices using WireGuard®, without the hassle. Tailscale makes it as easy as installing an app and signing in",
   "icon": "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"
  },
  {
   "id": "TeamViewer.TeamViewer",
   "name": "TeamViewer",
   "cat": "Utilities",
   "desc": "TeamViewer is a popular remote access and support software that allows you to connect to and control remote devices.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAEbElEQVR42u1ae0xTZxT/9cWlLdTFwBbIRsPGotJCUXRxm4/xFOIecXPW7CFmw7CHGxt2pVWIW0RAkUpR/9jEIc5pC9nDx+YMDMVqljlGKSD7Y1MQXEikcRsUiuVx99ca5dL2ttwWLtn587vn+/L7nXO+853zfZcDNyIQvUhiFsjo8NccV984sxk4HSIcNgB3R4TLNvCTsXLBcuGyzfqTvcB6D3DYaH1KCLFZ+HQVJaFCFGxXQvny04iImO8XMH19d3Cy1oTdxXUYtNmZC6F5EhEuNBRBLpMGxKqWti4kpxXSIkErhHZoN/gEfmDQjoFBu9fzFPHR0GrWM+eBm38cphU25tYbMNZexsVLHej8rQcjI6MAgOBgAWSxUXhmlRwblSuhiI/2uNatW1Y8uiCHGQKOoa88ulytqcGFpnZaVktNVmBvaZZbr5IkCSJkvf+zkE5/Ck+tyqcNHgAaGi1YvkKNyoNnXVuWw/F/GlXlV0Oz/RhGR8e9nutwjEGVX418bc3MnAM6/Sm3FqQr+ytP48Ch7wJLwNLWhcKdXzKWNrUFx3CtsydwBNSaGp/Cxl04qTVHA0PA3HrD44YNCQmmNXav1P9oQVt7t/8JGIwml99iYiJgOK5CakoC5VtaagIMx1WIiYlwOd9Ye9n/BC5e6qCMhYdJUFGeDUuzHpkZiahvMFMt3NCKzIxEWJr1qCjPRniYhKLjTSr26SAjSRIPhL8Cu90BABCJCORufRbb8tZBEioEANzu/wenz1ydcp3nn3sCD4bPc5YZuv3fouLAGQwP33Wu93f/Cad+kPglZgnYbCOY/9Cr4PG4yHo9GTsLlNOuTPv67uCTIiNqvmjE+PgE/rp9AmIxQZvAjPcDJAlMTEz4vx8AALGYgFAYBLvdgc+PNsBQa5pWCO0r/waVh846Q0gsJpzW98seAIDlK9RoMV+nbOId2g3Y8mY6xsbGESndjKGhu5Q0+md3Nfh8Hj6rOo/i0jr0Wwfu01m29HFcaSr1ag94HUJJq+WUsX7rAD7YVgXF0lyc++FXpKUupuikpy3G9+eaEZ/4Pj5UHaGAd7U24x6wtHVh2ZMqjweZzTbicWyytFzV3Vdi+8UDivhopCTFu9WZCqgn8BnpS3zq+nzKQmV7NiMoiM9YJiIIAfaUZAWumJPLpCgp2sQYgb0lWVi08OHA9gPvvbsWebkvTBv8R3nr8HZO5sxcbJUWb4Ku7A2fwokgBNDrsrF712szezO39Z21+PlKGdJTE2jPyUhfgl9+2ufW8iRJMpdGu38/jMhIzzVPe8dNGIwmNJk6cK2zx3mYicUEZLFRSFodh43KlZDFRnlcq7fXiscW5jBTShjqTLTiPU4uRZxcSkmdnpqZqeRkrYk5D4SGCNFYv4vWhRQT0mK+jpQ1hZRyZCrh8QSLPqbTsxqMJvD4XEQ9EgaJROQX4L29VnxadR5b3jpIC/z/7wOzgoC7R2Sw4Ll1brxSstEL/2GeGx5gmxfuxTq3fvZg4+82/wJmd7eoD2RQFAAAAABJRU5ErkJggg=="
  },
  {
   "id": "GlavSoft.TightVNC",
   "name": "TightVNC",
   "cat": "Utilities",
   "desc": "TightVNC is a free and open-source remote desktop software that lets you access and control a computer over the network. With its intuitive interface, you can i",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAzElEQVR42mNkwANaO6b+ZxgEoLoimxGXHONgdjgxHmEcCg7H5xGmoeZ4dLcyMQxxwDTUQh89FoZ8DDAOxdDHSEKjHhj1wKgHRj0wYICFEs3ZmbEM/Hy8FDng/IWrDNt3HhxNQiMzCU2dvhiruLurHYOxkQ6K2Jp12xlu3b4/GgOjHhj1wKgHRj0w6oFRD4x6YNQDox4Y9QDD6MjcaAyMemDUA6MeGPXA4PAAvklkhiEw3To8ktBQjAWYm4dPJh5KsYDs1uG12GMoLrcBAPBgOi2pPqjnAAAAAElFTkSuQmCC"
  },
  {
   "id": "Ghisler.TotalCommander",
   "name": "Total Commander",
   "cat": "Utilities",
   "desc": "Total Commander is a file manager for Windows that provides a powerful and intuitive interface for file management.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAzElEQVR42mNkwAOaJ/j8ZxgEoLZgCyMuOcbB7HBiPMI4FByOzyNMQ83x6G5lYhjigGmohT56LAz5GGAciqGPkYRGPTDqgVEPjHpgwAALJZpzk+Yy8POKUeSAc5d3MGzbN3U0CY3MJDR5XjJWcQ+HDAYTfW8UsdVbWhlu3j0xGgOjHhj1wKgHRj0w6oFRD4x6YNQDox4Y9QDD6MjcaAyMemDUA6MeGPXA4PAAvklkhiEw3To8ktBQjAWYm4dPJh5KsYDs1uG12GMoLrcBAOFzOfKCRgzeAAAAAElFTkSuQmCC"
  },
  {
   "id": "CharlesMilette.TranslucentTB",
   "name": "TranslucentTB",
   "cat": "Utilities",
   "desc": "TranslucentTB is a tool that allows you to customize the transparency of the Windows Taskbar.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAzElEQVR42mNkwAOCp6/7zzAIwNrMIEZccoyD2eHEeIRxKDgcn0eYhprj0d3KxDDEAdNQC330WBjyMcA4FEMfIwmNemDUA6MeGPXAgAEWSjRPj3ZnEOXlosgBu6/dZ5h56MJoEhqZSShz6U6s4ik2+gweOkooYl07TzCcuv98NAZGPTDqgVEPjHpg1AOjHhj1wKgHRj0w6gGG0ZG50RgY9cCoB0Y9MOqBweEBfJPIDENgunV4JKGhGAswNw+fTDyUYgHZrcNrscdQXG4DACLsOiVpAvL9AAAAAElFTkSuQmCC"
  },
  {
   "id": "JAMSoftware.TreeSize.Free",
   "name": "TreeSize Free",
   "cat": "Utilities",
   "desc": "TreeSize Free is a disk space manager that helps you analyze and visualize the space usage on your drives.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAAAxUlEQVR42u3aMQrCQBCF4ZkltWWu4RlsY05hpaV30NpGS/EQitpYa2+ds2glxIiLkMJ9yz9lQuB9OxMC2XWLVF2tHpZAHY5z/3bPUw7+C8QVgscgQS18N2sw8Qpqq9/tgnwHXHH1P0YIAAAAAP5WRZ+Ht7uJleWgV4Dz6W6b9YUR4kvcrulsZON6+HZtudjb7drQAQAAAAAAAAAAAAAA+DNHBwAAAAAgEUBsE9kEtlvzGCHFLrwy5/MSK3WhnTWvwx6Kx22e2vM6f5/dQOoAAAAASUVORK5CYII="
  },
  {
   "id": "Devolutions.UniGetUI",
   "name": "UniGetUI",
   "cat": "Utilities",
   "desc": "UniGetUI is a GUI for WinGet, Chocolatey, and other Windows CLI package managers.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAABs0lEQVR42u2az0oCURTGvxl1JKZCCxQNrCBI2kyB7jKCdq5atAyCgh7CB6hNrnoC27kIWtYLKLQrp0WbITSihqxU0Pw7rQrHmYaBwPHaOcsz34Hzu+femTn3Xg4WdnG0p2EEbDuV4X57xo1y4nZAOBYStwLhWUt+MFcejBvP2ugPVoH5CnAsjr5hChEAARAAAThm7r8Eryb3MS9t6Hz5bBqqUjBoJ2dD2Do81vlUpYB8Nk1TiAAIgAAIgAAI4J8CaPabOc5kC0rTNGcB2s268efK4zXVugSvrfihAjSqbwaf6A+aakV/wFb8UAHKpXuDLxyNmWrDyzFb8UMFqLwU8f6k6Hy+0CLWkgcQ/QFwvAsTUzNY2dxBOBrX6eqVV6iK7Gw/AAC3V2dY303B5RF+fBEpgYiUsFj7PdxcZqD1us6/Rj+eH5DPnqBRLdvStxo1XJ+fmjY9cHJji3d7MBeNI7gkwRdcgCBOwy140W230KzXUFWLUBUZj3d5dFqfo9FS9luv00ZJzqEk5+hLTAAEQAAEwBCA1SEyGDhuHY8pxGIVvnMen0XMUhX6cx2vyx4sXrf5Akoqkr/CbGelAAAAAElFTkSuQmCC"
  },
  {
   "id": "RARLab.WinRAR",
   "name": "WinRAR",
   "cat": "Utilities",
   "desc": "WinRAR is a powerful archive manager that allows you to create, manage, and extract compressed files.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACx0lEQVR42u2aS28SURiG3zPcsVAKtNqqIYSWW6P/woWxbk38F+67du1KF93VjYlbXWiiC924NSYgUwqtqYgt10IbGcKAC8M458zFCTi0Q+asON+czHzP+13mDDMEOmPr5cMRLsF4/eAF0TpGLrPjRkCIFRzXA+Gs5jzrKweLD85q6rNRsHwEiBXVV6SQDWAD2AA2wIUNp9GFYd8SdreeUrZXxTfY+fxcsXZ14Sp27j6hbKXWAR6921Y99+79Zwh7Q9L8y0kO2x8e/98INH+18PP8hLJtLqdV12ajKYUtHorB5/SqwsqdB4B8nTcnhdgTxxdj8Lt8hgA4wiEdSRpamzMLIFcr0LdxQpAx6JSWfTNKR3E4GqLQKJoEUC+oOEU7EPQEcD2wKs17A0EfgEnDcvsbeoOeOQCVbhWnQodxIKVQmciek96W30u/U5EEnJxDmi96glhbuDZx/k/URtkLbCwl4OJcqiofn9fw8eiTNPc4PEiE4rpNwHQAtsDcDhfWw3FVgHy9gFLrUDON2Py/kAjIHXE73JTCuToPcSSCbxY1AOj0q54do9VrmwtQZhSVA6Qj61SOj2FzNV4B4HN6EQ/FplJ/IgBWUQDIRJMghFDqdvtn+N75oeheQU8ANwJryEST4Aj3zy5nyl5IrigAXHH5EQveZPKfxwh/Hvb4xj4GQ5GKglpLnUkEtJS6tZJFKryhWuyCKKDUPqAA2AI+FTqodKuzAeAb+xBHImW7l7hDbSvyzF1bPr+9kkUynKCOf63vzW47LYgCSq1Dyia/+/bFPqU4G5FlfxRuh3vq/J/qeUDvgnyTznm2Joy2Z1MB9C7IFvm4Kx11KoYjOhMALUW14Njd7N+aKilqynSAjtCV+rxyO7xnaBsybfrY/8zZADaADWAD2ACc3ktkWOB163ykkBWjMPZ5forYSlGQ+zpfH3tY8XOb34TeQjCD1UaZAAAAAElFTkSuQmCC"
  },
  {
   "id": "WiseCleaner.WiseProgramUninstaller",
   "name": "Wise Program Uninstaller (WiseCleaner)",
   "cat": "Utilities",
   "desc": "Wise Program Uninstaller is the perfect solution for uninstalling Windows programs, allowing you to uninstall applications quickly and completely using its simp",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAADhElEQVR42u1aS0wTURQ9b6a15U/4VH4FQQKl/Io/En8IhsgnJu5cuNHoAhMXxGhcKIkLN26MMe5JjL8FiXEhHzWRIEES0IQigVIDhho+LSFQIi1l2nFhMJQ3LZ3CTBniXZ7Oe73n3XvnnvfeEASx1tlmHrvArqQ9JoF+I7vZ8VCIECU4HowIozTnN/vKQOHGKG31N0dB8REgSlx9KoWUbCqxA6bHFuF2eqRPDZYg93DqzhOYsy7h7YNvkhM4WKkLiYDoFDI1ZiOzOElyAuUN2dLUAGEI6ppLQYh0zu+LYmE4nS5dEevLkmA8myUZAWNNJvZFq6Qp4nWrvVEMS88MOI/XD889kopkfWxIc1g+z2B53k3hZXV66d5C65aYHo3jl/LR02rxwzmPF413TFummMfFwdxpo/C4FC0OhFC8O9IHTl0uRLxO64fZzAsY+fhry7Gj3dPwuDjB4mVYIg8BtZZFzfViCn//5LugcxttqN0miJeey5K3E+eYUqgVc9pd6HtuDThmed6Nn4MOCk8rSMD+/AT5CHhWOLy+3Q+f119OsSoG2abkgOOGu2zw+WgJVl6fDdm0kM/Lo61lAHM/lvz7BAHO361A3lFdwLHmDjp9GIaITp9tEeh4ZMZ47yyFV101wBSki9onnJi1LlF4XqUOsclaeQj0vbBioG2Cwktqs1B1rSh48b6bEpYO9XrIokZHu6fx4ekILTEIsLbKoe3ewKZ6ILjQcgiMigHv4zHcRb9iNdEqGKoypCcwY1nEm/uD4AUKkOcBSw+dUkVnMsCo/gZ6ctABp8NFP1OdAbWWlXZD47S78OpWPzwur6g/KNuQGkKdV4zyDJuAZ4XDy5tf4LS7RE0eFadGwYk0AMCa24vRT9PUM/GpUcipSJF2R9b7bBwMS5BhSBQ1ecHJdLBq5l/trK5wghESIx3CIlDTZERNk3FbHXuofWpHpENENvW/F1YxKSAd0gsTRUuHiBAwd9ooubHd4pWVwFAHnT4MS1BSm7n7CTgmnZgdXxI8dQhHOshOIJDuD0d5yk6A9/Ewd9Lpo4lRoTDEU4eIEpj86oDTTm/ajdWZYUsHWQkESp+yBj12/eHumtuLse4A0sGUgogd7oa8Y+N8uPiwksJjkjTbkg6yEdDEqpF3TIf/9wNbEQh2iQwFXLfujVtKJUZh3ee9EQGlRWGjr3vrYw8lfm7zB34kH2iJXlPKAAAAAElFTkSuQmCC"
  },
  {
   "id": "AntibodySoftware.WizTree",
   "name": "WizTree",
   "cat": "Utilities",
   "desc": "WizTree is a fast disk space analyzer that helps you quickly find the files and folders consuming the most space on your hard drive.",
   "icon": "iVBORw0KGgoAAAANSUhEUgAAADAAAAAwCAYAAABXAvmHAAACvklEQVR42u1azY7SQBz/DS3QLB9d2rIxGFkg+xQ+gHGzN+OTePSyb6BHX8IYX8CYqAdvRs9rqxvWRLYtXaAbWil4AjrTjwXW4pZ0Tsy0dP6/j/9/ZigEMe3Z6zcz3IH24ukTEnWN3OXAVwFC0hB4HJBc2oJnY80h5S2XNvZZFVKvAEkj+wELZQAyABmADMB/a/yqN1YFAacnx9TYx7PvePv1W+BeuVTC88ePqLGuZeHlu/ehzz49OUZVEBb9s8tLvPrw6d8qMBiPYdg2NdZR5NB7w8Yboogiz4eC9QcPAKpuJGMhjXlwQxQh5INBteUggBwhaMnSSmC1pACoBv1gQghaUjCAdoQyYcA6ikL1p7MZfppmUgroNzJYKhZQr1QWfXfixQJjv//LuoIzmSQDoDccYeQ4DNtKgGX/Kemzpi0+NyUJXG45ZblYhFIu0yQZBhIto+wEzdo+eF9QfpZN+xpfut1Fv8BxuL8vxvp/nQTeCAA7Ac9xeFCrLYOSFR9YHd2+RdnIf531/3YUCGFoznqeYVjVjUBS+hVic8KwbQzH42QBXFg0o34rHDIen4NVfck/r0RFnkdDFG9ln40AhJW5tiyDEEIxarsuesNhILBSsYCDSgUtWUaOkBurXCJ7IZWZSMjnca9apeq8phuYH/XOTRPedEpZJ6ykruv/WwAITnRUV3AoSaHBuJ6HC+uKUqzDLGojx0FvONoOgHPTxHRGH6UfdjrUtoJVyd8/qitoSjXq+g/DxNa2067nodu3qLGDynJB+sMwzqpW29tDnuNibZn4eUA19BiF+pTn55aarbFAJg4gbscYxua16+L3YLCyoskDiGE0is2oOh+WU4kDsJ1lnWfXiaiEjFJN0w1kv8xlADIAGYAMQAZgIwBxL5GRgtetu2GhNKowj3l3kjhNKvhj3a0/e6Tx7zZ/AcvmQG2+6is+AAAAAElFTkSuQmCC"
  }
 ],
 "panels": [
  {
   "name": "Computer Management",
   "cmd": "compmgmt.msc"
  },
  {
   "name": "Control Panel",
   "cmd": "control"
  },
  {
   "name": "Mouse Properties",
   "cmd": "main.cpl"
  },
  {
   "name": "Network Connections",
   "cmd": "ncpa.cpl"
  },
  {
   "name": "Power Panel",
   "cmd": "powercfg.cpl"
  },
  {
   "name": "Printer Panel",
   "cmd": "Start-Process 'shell:::{A8A91A66-3A7D-4424-8D24-04E180695C7A}'"
  },
  {
   "name": "Programs and Features",
   "cmd": "appwiz.cpl"
  },
  {
   "name": "Region",
   "cmd": "intl.cpl"
  },
  {
   "name": "Security and Maintenance",
   "cmd": "wscui.cpl"
  },
  {
   "name": "Sound Settings",
   "cmd": "mmsys.cpl"
  },
  {
   "name": "System Properties",
   "cmd": "sysdm.cpl"
  },
  {
   "name": "Time and Date",
   "cmd": "timedate.cpl"
  },
  {
   "name": "Windows Defender Firewall",
   "cmd": "firewall.cpl"
  },
  {
   "name": "Windows Restore",
   "cmd": "rstrui.exe"
  }
 ],
 "presets": {
  "Standard": [
   "WPFTweaksActivity",
   "WPFTweaksConsumerFeatures",
   "WPFTweaksDisableExplorerAutoDiscovery",
   "WPFTweaksWPBT",
   "WPFTweaksLocation",
   "WPFTweaksServices",
   "WPFTweaksTelemetry",
   "WPFTweaksDeliveryOptimization",
   "WPFTweaksDiskCleanup",
   "WPFTweaksDeleteTempFiles",
   "WPFTweaksEndTaskOnTaskbar",
   "WPFTweaksRestorePoint"
  ],
  "Minimal": [
   "WPFTweaksConsumerFeatures",
   "WPFTweaksWPBT",
   "WPFTweaksServices",
   "WPFTweaksTelemetry"
  ],
  "Advanced": [
   "WPFTweaksRestorePoint",
   "WPFTweaksActivity",
   "WPFTweaksConsumerFeatures",
   "WPFTweaksDisableExplorerAutoDiscovery",
   "WPFTweaksWPBT",
   "WPFTweaksLocation",
   "WPFTweaksServices",
   "WPFTweaksTelemetry",
   "WPFTweaksDeliveryOptimization",
   "WPFTweaksDeleteTempFiles",
   "WPFTweaksEndTaskOnTaskbar",
   "WPFTweaksDisableStoreSearch",
   "WPFTweaksRevertStartMenu",
   "WPFTweaksWidget",
   "WPFTweaksRemoveOneDrive",
   "WPFTweaksWindowsAI",
   "WPFTweaksRightClickMenu"
  ]
 },
 "dns": [
  {
   "name": "Google",
   "p": "8.8.8.8",
   "s": "8.8.4.4",
   "p6": "2001:4860:4860::8888",
   "s6": "2001:4860:4860::8844"
  },
  {
   "name": "Cloudflare",
   "p": "1.1.1.1",
   "s": "1.0.0.1",
   "p6": "2606:4700:4700::1111",
   "s6": "2606:4700:4700::1001"
  },
  {
   "name": "Cloudflare Malware",
   "p": "1.1.1.2",
   "s": "1.0.0.2",
   "p6": "2606:4700:4700::1112",
   "s6": "2606:4700:4700::1002"
  },
  {
   "name": "Cloudflare Malware Adult",
   "p": "1.1.1.3",
   "s": "1.0.0.3",
   "p6": "2606:4700:4700::1113",
   "s6": "2606:4700:4700::1003"
  },
  {
   "name": "Open DNS",
   "p": "208.67.222.222",
   "s": "208.67.220.220",
   "p6": "2620:119:35::35",
   "s6": "2620:119:53::53"
  },
  {
   "name": "Quad9",
   "p": "9.9.9.9",
   "s": "149.112.112.112",
   "p6": "2620:fe::fe",
   "s6": "2620:fe::9"
  },
  {
   "name": "AdGuard Ads Trackers",
   "p": "94.140.14.14",
   "s": "94.140.15.15",
   "p6": "2a10:50c0::ad1:ff",
   "s6": "2a10:50c0::ad2:ff"
  },
  {
   "name": "AdGuard Ads Trackers Malware Adult",
   "p": "94.140.14.15",
   "s": "94.140.15.16",
   "p6": "2a10:50c0::bad1:ff",
   "s6": "2a10:50c0::bad2:ff"
  }
 ]
}
'@

$script:LangJsonB64 = 'WwogewogICJlIjogIkhFTFAgREVTSyIsCiAgImEiOiAi2YXZg9iq2Kgg2KfZhNmF2LPYp9i52K/YqSIKIH0sCiB7CiAgImUiOiAiUXVpY2sgRml4ZXMiLAogICJhIjogItit2YTZiNmEINiz2LHZiti52KkiCiB9LAogewogICJlIjogIlNlcnZpY2UgTG9nIiwKICAiYSI6ICLYs9is2YQg2KfZhNiu2K/ZhdipIgogfSwKIHsKICAiZSI6ICJSZW1vdGUgQ29tcHV0ZXJzIiwKICAiYSI6ICLYp9mE2KPYrNmH2LLYqSDYp9mE2KjYudmK2K/YqSIKIH0sCiB7CiAgImUiOiAiT1ZFUlZJRVciLAogICJhIjogItmG2LjYsdipINi52KfZhdipIgogfSwKIHsKICAiZSI6ICJEYXNoYm9hcmQiLAogICJhIjogItmE2YjYrdipINin2YTYqtit2YPZhSIKIH0sCiB7CiAgImUiOiAiU3lzdGVtIERpYWdub3N0aWNzIiwKICAiYSI6ICLYqti02K7Ziti1INin2YTZhti42KfZhSIKIH0sCiB7CiAgImUiOiAiVFJPVUJMRVNIT09UIiwKICAiYSI6ICLYp9iz2KrZg9i02KfZgSDYp9mE2KPYudi32KfZhCIKIH0sCiB7CiAgImUiOiAiTmV0d29yayBUb29scyIsCiAgImEiOiAi2KPYr9mI2KfYqiDYp9mE2LTYqNmD2KkiCiB9LAogewogICJlIjogIk5ldHdvcmsgU2Nhbm5lciIsCiAgImEiOiAi2YXYp9iz2K0g2KfZhNi02KjZg9ipIgogfSwKIHsKICAiZSI6ICJQcmludGVyIE1hbmFnZW1lbnQiLAogICJhIjogItil2K/Yp9ix2Kkg2KfZhNi32KfYqNi52KfYqiIKIH0sCiB7CiAgImUiOiAiSGFyZHdhcmUgJiBEcml2ZXJzIiwKICAiYSI6ICLYp9mE2KPYrNmH2LLYqSDZiNin2YTYqti52LHZitmB2KfYqiIKIH0sCiB7CiAgImUiOiAiQWNjb3VudHMgJiBBY3RpdmUgRGlyZWN0b3J5IiwKICAiYSI6ICLYp9mE2K3Ys9in2KjYp9iqINmIIEFjdGl2ZSBEaXJlY3RvcnkiCiB9LAogewogICJlIjogIk1BSU5UQUlOICYgUFJPVEVDVCIsCiAgImEiOiAi2KfZhNi12YrYp9mG2Kkg2YjYp9mE2K3Zhdin2YrYqSIKIH0sCiB7CiAgImUiOiAiV2luZG93cyBNYWludGVuYW5jZSIsCiAgImEiOiAi2LXZitin2YbYqSBXaW5kb3dzIgogfSwKIHsKICAiZSI6ICJTZWN1cml0eSAmIEZpcmV3YWxsIiwKICAiYSI6ICLYp9mE2KPZhdin2YYg2YjYp9mE2KzYr9in2LEg2KfZhNmG2KfYsdmKIgogfSwKIHsKICAiZSI6ICJDVVNUT01JWkUgJiBJTlNUQUxMIiwKICAiYSI6ICLYp9mE2KrYrti12YrYtSDZiNin2YTYqtir2KjZitiqIgogfSwKIHsKICAiZSI6ICJXaW5kb3dzIFR3ZWFrcyIsCiAgImEiOiAi2KrYudiv2YrZhNin2KogV2luZG93cyIKIH0sCiB7CiAgImUiOiAiV2luZG93cyBPcHRpbWl6ZXIiLAogICJhIjogItmF2K3Ys9mR2YYgV2luZG93cyIKIH0sCiB7CiAgImUiOiAiSW5zdGFsbCBQcm9ncmFtcyIsCiAgImEiOiAi2KrYq9io2YrYqiDYp9mE2KjYsdin2YXYrCIKIH0sCiB7CiAgImUiOiAiQ3VzdG9tIENvbW1hbmRzIiwKICAiYSI6ICLYp9mE2KPZiNin2YXYsSDYp9mE2YXYrti12LXYqSIKIH0sCiB7CiAgImUiOiAiU1lTVEVNIiwKICAiYSI6ICLYp9mE2YbYuNin2YUiCiB9LAogewogICJlIjogIlJlcG9ydHMgJiBMb2dzIiwKICAiYSI6ICLYp9mE2KrZgtin2LHZitixINmI2KfZhNiz2KzZhNin2KoiCiB9LAogewogICJlIjogIlNldHRpbmdzIiwKICAiYSI6ICLYp9mE2KXYudiv2KfYr9in2KoiCiB9LAogewogICJlIjogIklUIFN1cHBvcnQgJiBNYWludGVuYW5jZSBDZW50ZXIiLAogICJhIjogItmF2LHZg9iyINin2YTYr9i52YUg2KfZhNmB2YbZiiDZiNin2YTYtdmK2KfZhtipIgogfSwKIHsKICAiZSI6ICJSZXN0YXJ0IGFzIEFkbWluaXN0cmF0b3IiLAogICJhIjogItil2LnYp9iv2Kkg2KfZhNiq2LTYutmK2YQg2YPZhdiz2KTZiNmEIgogfSwKIHsKICAiZSI6ICJMaW1pdGVkIG1vZGU6IG1haW50ZW5hbmNlLCBmaXJld2FsbCwgcHJpbnRlci1zcG9vbGVyIGFuZCBhY2NvdW50IGFjdGlvbnMgbmVlZCBBZG1pbmlzdHJhdG9yIHJpZ2h0cy4gUmVhZC1vbmx5IHRvb2xzIHN0aWxsIHdvcmsuIiwKICAiYSI6ICLZiNi22Lkg2YXYrdiv2YjYrzog2KPZiNin2YXYsSDYp9mE2LXZitin2YbYqSDZiNin2YTYrNiv2KfYsSDYp9mE2YbYp9ix2Yog2YjYp9mE2LfYp9io2LnYp9iqINmI2KfZhNit2LPYp9io2KfYqiDYqtit2KrYp9isINi12YTYp9it2YrYp9iqINin2YTZhdiz2KTZiNmELiDYo9iv2YjYp9iqINin2YTZgtix2KfYodipINmB2YLYtyDYqti52YXZhC4iCiB9LAogewogICJlIjogIldlbGNvbWUgdG8gSVQgSGVscCBEZXNrIFBybyIsCiAgImEiOiAi2YXYsdit2KjZi9inINio2YMg2YHZiiBJVCBIZWxwIERlc2sgUHJvIgogfSwKIHsKICAiZSI6ICJZb3VyIGNlbnRyYWxpemVkIElUIHN1cHBvcnQgYW5kIG1haW50ZW5hbmNlIHdvcmtzcGFjZS4iLAogICJhIjogItmF2LPYp9it2Kkg2LnZhdmE2YMg2KfZhNmF2LHZg9iy2YrYqSDZhNmE2K/YudmFINin2YTZgdmG2Yog2YjYp9mE2LXZitin2YbYqS4iCiB9LAogewogICJlIjogIkNPTVBVVEVSIiwKICAiYSI6ICLYp9mE2KzZh9in2LIiCiB9LAogewogICJlIjogIk5vdCBzY2FubmVkIiwKICAiYSI6ICLZhNmFINmK2KrZhSDYp9mE2YHYrdi1IgogfSwKIHsKICAiZSI6ICJXSU5ET1dTIiwKICAiYSI6ICLZiNmK2YbYr9mI2LIiCiB9LAogewogICJlIjogIklOU1RBTExFRCBSQU0iLAogICJhIjogItin2YTYsNin2YPYsdipIChSQU0pIgogfSwKIHsKICAiZSI6ICJTRVJJQUwgTlVNQkVSIiwKICAiYSI6ICLYp9mE2LHZgtmFINin2YTYqtiz2YTYs9mE2YoiCiB9LAogewogICJlIjogIlBST0NFU1NPUiIsCiAgImEiOiAi2KfZhNmF2LnYp9mE2KwiCiB9LAogewogICJlIjogIlVQVElNRSIsCiAgImEiOiAi2YXYr9ipINin2YTYqti02LrZitmEIgogfSwKIHsKICAiZSI6ICJTWVNURU0gRFJJVkUiLAogICJhIjogItmC2LHYtSDYp9mE2YbYuNin2YUiCiB9LAogewogICJlIjogIklQdjQgQUREUkVTUyIsCiAgImEiOiAi2LnZhtmI2KfZhiBJUHY0IgogfSwKIHsKICAiZSI6ICJQUklWSUxFR0VTIiwKICAiYSI6ICLYp9mE2LXZhNin2K3Zitin2KoiCiB9LAogewogICJlIjogIlN5c3RlbSBPdmVydmlldyIsCiAgImEiOiAi2YXZhNiu2LUg2KfZhNmG2LjYp9mFIgogfSwKIHsKICAiZSI6ICJSdW4gYSBkaWFnbm9zdGljIHNjYW4gdG8gY29sbGVjdCBzeXN0ZW0sIGhhcmR3YXJlLCBkaXNrLCBuZXR3b3JrIGFuZCBoZWFsdGgtZmluZGluZyBpbmZvcm1hdGlvbi4gVGhlIHNjYW4gcnVucyBpbiB0aGUgYmFja2dyb3VuZC4iLAogICJhIjogIti02LrZkdmEINmB2K3YtSDYp9mE2KrYtNiu2YrYtSDZhNis2YXYuSDZhdi52YTZiNmF2KfYqiDYp9mE2YbYuNin2YUg2YjYp9mE2LnYqtin2K8g2YjYp9mE2KPZgtix2KfYtSDZiNin2YTYtNio2YPYqSDZiNmG2KrYp9im2Kwg2KfZhNmB2K3YtSDYp9mE2LXYrdmKLiDYp9mE2YHYrdi1INmK2LnZhdmEINmB2Yog2KfZhNiu2YTZgdmK2KkuIgogfSwKIHsKICAiZSI6ICJSdW4gU3lzdGVtIERpYWdub3N0aWNzIiwKICAiYSI6ICLYqti02LrZitmEINiq2LTYrtmK2LUg2KfZhNmG2LjYp9mFIgogfSwKIHsKICAiZSI6ICJSZWZyZXNoIFN1bW1hcnkiLAogICJhIjogItiq2K3Yr9mK2Ksg2KfZhNmF2YTYrti1IgogfSwKIHsKICAiZSI6ICJSZXBvcnRzIEZvbGRlciIsCiAgImEiOiAi2YXYrNmE2K8g2KfZhNiq2YLYp9ix2YrYsSIKIH0sCiB7CiAgImUiOiAiQ29weSIsCiAgImEiOiAi2YbYs9iuIgogfSwKIHsKICAiZSI6ICJSdW4gRGlhZ25vc3RpY3MiLAogICJhIjogItiq2LTYutmK2YQg2KfZhNiq2LTYrtmK2LUiCiB9LAogewogICJlIjogIkRpYWdub3N0aWNzIHJlc3VsdHMgd2lsbCBhcHBlYXIgaGVyZS4uLiIsCiAgImEiOiAi2LPYqti42YfYsSDZhtiq2KfYptisINin2YTYqti02K7Ziti1INmH2YbYpy4uLiIKIH0sCiB7CiAgImUiOiAiUGljayB0aGUgcHJvYmxlbSB0aGUgdXNlciByZXBvcnRzIGFuZCBwcmVzcyBSdW4gRml4LiBFYWNoIGZpeCBydW5zIHRoZSB1c3VhbCB0cm91Ymxlc2hvb3Rpbmcgc3RlcHMgZm9yIHlvdSBhbmQgc2hvd3Mgd2hhdCBpdCBmb3VuZC4iLAogICJhIjogItin2K7YqtixINin2YTZhdi02YPZhNipINin2YTYqtmKINmK2LTYqtmD2Yog2YXZhtmH2Kcg2KfZhNmF2LPYqtiu2K/ZhSDZiNin2LbYuti3INiq2LTYutmK2YQg2KfZhNit2YQuINmD2YQg2K3ZhCDZitmG2YHYsCDYrti32YjYp9iqINin2YTZgdit2LUg2KfZhNmF2LnYqtin2K/YqSDZiNmK2LnYsdi2INmF2Kcg2YjYrNiv2YcuIgogfSwKIHsKICAiZSI6ICJQcm9ibGVtIiwKICAiYSI6ICLYp9mE2YXYtNmD2YTYqSIKIH0sCiB7CiAgImUiOiAiV2hhdCB0aGUgZml4IGRvZXMiLAogICJhIjogItmF2KfYsNinINmK2YHYudmEINin2YTYrdmEIgogfSwKIHsKICAiZSI6ICJSdW4gRml4IiwKICAiYSI6ICLYqti02LrZitmEINin2YTYrdmEIgogfSwKIHsKICAiZSI6ICJBZGQgUmVzdWx0IHRvIFNlcnZpY2UgTG9nIiwKICAiYSI6ICLYpdi22KfZgdipINin2YTZhtiq2YrYrNipINil2YTZiSDYs9is2YQg2KfZhNiu2K/ZhdipIgogfSwKIHsKICAiZSI6ICJDbGVhciBPdXRwdXQiLAogICJhIjogItmF2LPYrSDYp9mE2YbYqtin2KbYrCIKIH0sCiB7CiAgImUiOiAiRml4IHJlc3VsdHMgd2lsbCBhcHBlYXIgaGVyZS4uLiIsCiAgImEiOiAi2LPYqti42YfYsSDZhtiq2KfYptisINin2YTYrdmEINmH2YbYpy4uLiIKIH0sCiB7CiAgImUiOiAiQ2xpZW50IC8gdXNlciIsCiAgImEiOiAi2KfZhNi52YXZitmEIC8g2KfZhNmF2LPYqtiu2K/ZhSIKIH0sCiB7CiAgImUiOiAiRGV2aWNlIiwKICAiYSI6ICLYp9mE2KzZh9in2LIiCiB9LAogewogICJlIjogIlRlY2huaWNpYW4iLAogICJhIjogItin2YTZgdmG2YoiCiB9LAogewogICJlIjogIklzc3VlICh3aGF0IHRoZSB1c2VyIHJlcG9ydGVkKSIsCiAgImEiOiAi2KfZhNmF2LTZg9mE2KkgKNmD2YXYpyDYo9io2YTYuiDYp9mE2YXYs9iq2K7Yr9mFKSIKIH0sCiB7CiAgImUiOiAiQWN0aW9uIHRha2VuIiwKICAiYSI6ICLYp9mE2KXYrNix2KfYoSDYp9mE2YXYqtiu2LAiCiB9LAogewogICJlIjogIlN0YXR1czoiLAogICJhIjogItin2YTYrdin2YTYqToiCiB9LAogewogICJlIjogIkRvbmUiLAogICJhIjogItiq2YUiCiB9LAogewogICJlIjogIlBlbmRpbmciLAogICJhIjogItmF2LnZhNmR2YIiCiB9LAogewogICJlIjogIkVzY2FsYXRlZCIsCiAgImEiOiAi2KrZhSDYp9mE2KrYtdi52YrYryIKIH0sCiB7CiAgImUiOiAiQWRkIEVudHJ5IiwKICAiYSI6ICLYpdi22KfZgdipINiz2KzZhCIKIH0sCiB7CiAgImUiOiAiVXBkYXRlIFNlbGVjdGVkIiwKICAiYSI6ICLYqtit2K/ZitirINin2YTZhdit2K/YryIKIH0sCiB7CiAgImUiOiAiQ2xlYXIgRm9ybSIsCiAgImEiOiAi2YXYs9itINin2YTZhtmF2YjYsNisIgogfSwKIHsKICAiZSI6ICJEZXZpY2UgSGVhbHRoIFJlcG9ydCIsCiAgImEiOiAi2KrZgtix2YrYsSDYtdit2Kkg2KfZhNis2YfYp9iyIgogfSwKIHsKICAiZSI6ICJTZWFyY2g6IiwKICAiYSI6ICLYqNit2Ks6IgogfSwKIHsKICAiZSI6ICJEYXRlIiwKICAiYSI6ICLYp9mE2KrYp9ix2YrYriIKIH0sCiB7CiAgImUiOiAiQ2xpZW50IiwKICAiYSI6ICLYp9mE2LnZhdmK2YQiCiB9LAogewogICJlIjogIklzc3VlIiwKICAiYSI6ICLYp9mE2YXYtNmD2YTYqSIKIH0sCiB7CiAgImUiOiAiQWN0aW9uIiwKICAiYSI6ICLYp9mE2KXYrNix2KfYoSIKIH0sCiB7CiAgImUiOiAiU3RhdHVzIiwKICAiYSI6ICLYp9mE2K3Yp9mE2KkiCiB9LAogewogICJlIjogIlRlY2giLAogICJhIjogItin2YTZgdmG2YoiCiB9LAogewogICJlIjogIkxvYWQgU2VsZWN0ZWQgdG8gRm9ybSIsCiAgImEiOiAi2KrYrdmF2YrZhCDYp9mE2YXYrdiv2K8g2YHZiiDYp9mE2YbZhdmI2LDYrCIKIH0sCiB7CiAgImUiOiAiRGVsZXRlIFNlbGVjdGVkIiwKICAiYSI6ICLYrdiw2YEg2KfZhNmF2K3Yr9ivIgogfSwKIHsKICAiZSI6ICJFeHBvcnQgdG8gQ1NWIiwKICAiYSI6ICLYqti12K/ZitixIENTViIKIH0sCiB7CiAgImUiOiAiUmVwb3J0IGFuZCBleHBvcnQgcmVzdWx0cyB3aWxsIGFwcGVhciBoZXJlLi4uIiwKICAiYSI6ICLYs9iq2LjZh9ixINmG2KrYp9im2Kwg2KfZhNiq2YLYsdmK2LEg2YjYp9mE2KrYtdiv2YrYsSDZh9mG2KcuLi4iCiB9LAogewogICJlIjogIlNjYW4gdGhlIGxvY2FsIG5ldHdvcmsiLAogICJhIjogItmB2K3YtSDYp9mE2LTYqNmD2Kkg2KfZhNmF2K3ZhNmK2KkiCiB9LAogewogICJlIjogIk5ldHdvcmsgcmFuZ2UgKHRoZSBmaXJzdCB0aHJlZSBudW1iZXJzIG9mIHRoZSBJUCBhZGRyZXNzOyB0aGUgcmFuZ2UgaXMgZmlsbGVkIGluIGF1dG9tYXRpY2FsbHkpLiIsCiAgImEiOiAi2YbYt9in2YIg2KfZhNi02KjZg9ipICjYo9mI2YQg2KvZhNin2KvYqSDYo9ix2YLYp9mFINmF2YYg2LnZhtmI2KfZhiBJUNibINmK2Y/ZhdmE2KMg2KrZhNmC2KfYptmK2YvYpykuIgogfSwKIHsKICAiZSI6ICJTY2FuIE5ldHdvcmsiLAogICJhIjogItmB2K3YtSDYp9mE2LTYqNmD2KkiCiB9LAogewogICJlIjogIlBvcnQgY2hlY2siLAogICJhIjogItmB2K3YtSDYp9mE2YXZhtin2YHYsCIKIH0sCiB7CiAgImUiOiAiSG9zdCBuYW1lIG9yIElQLCBhbmQgdGhlIHBvcnRzIHRvIHRlc3Qgc2VwYXJhdGVkIGJ5IGNvbW1hcyAoODAgd2ViLCA0NDUgZmlsZSBzaGFyaW5nLCAzMzg5IHJlbW90ZSBkZXNrdG9wLCA5MTAwIG5ldHdvcmsgcHJpbnRlcikuIiwKICAiYSI6ICLYp9iz2YUg2KfZhNis2YfYp9iyINij2YggSVDYjCDZiNin2YTZhdmG2KfZgdiwINin2YTZhdix2KfYryDYp9iu2KrYqNin2LHZh9inINmF2YHYtdmI2YTYqSDYqNmB2YjYp9i12YQgKDgwINmI2YrYqNiMIDQ0NSDZhdi02KfYsdmD2Kkg2YXZhNmB2KfYqtiMIDMzODkg2LPYt9itINin2YTZhdmD2KrYqCDYp9mE2KjYudmK2K/YjCA5MTAwINi32KfYqNi52Kkg2LTYqNmD2KkpLiIKIH0sCiB7CiAgImUiOiAiSG9zdDoiLAogICJhIjogItin2YTYrNmH2KfYsjoiCiB9LAogewogICJlIjogIlBvcnRzOiIsCiAgImEiOiAi2KfZhNmF2YbYp9mB2LA6IgogfSwKIHsKICAiZSI6ICJDaGVjayBQb3J0cyIsCiAgImEiOiAi2YHYrdi1INin2YTZhdmG2KfZgdiwIgogfSwKIHsKICAiZSI6ICJJbnRlcm5ldCBzcGVlZCIsCiAgImEiOiAi2LPYsdi52Kkg2KfZhNil2YbYqtix2YbYqiIKIH0sCiB7CiAgImUiOiAiTWVhc3VyZXMgdGhlIGxhdGVuY3kgYW5kIHRoZSBkb3dubG9hZCBzcGVlZCAoZG93bmxvYWRzIGEgMjUgTUIgdGVzdCBmaWxlKS4iLAogICJhIjogItmK2YLZitizINiy2YXZhiDYp9mE2KfYs9iq2KzYp9io2Kkg2YjYs9ix2LnYqSDYp9mE2KrYrdmF2YrZhCAo2YrYrdmF2ZHZhCDZhdmE2YEg2KfYrtiq2KjYp9ixIDI1INmF2YrYrNinKS4iCiB9LAogewogICJlIjogIlJ1biBTcGVlZCBUZXN0IiwKICAiYSI6ICLYp9iu2KrYqNin2LEg2KfZhNiz2LHYudipIgogfSwKIHsKICAiZSI6ICJSZXN1bHRzIiwKICAiYSI6ICLYp9mE2YbYqtin2KbYrCIKIH0sCiB7CiAgImUiOiAiQ2xlYXIiLAogICJhIjogItmF2LPYrSIKIH0sCiB7CiAgImUiOiAiU2NhbiByZXN1bHRzIHdpbGwgYXBwZWFyIGhlcmUuLi4iLAogICJhIjogItiz2KrYuNmH2LEg2YbYqtin2KbYrCDYp9mE2YHYrdi1INmH2YbYpy4uLiIKIH0sCiB7CiAgImUiOiAiRHJpdmVycyIsCiAgImEiOiAi2KfZhNiq2LnYsdmK2YHYp9iqIgogfSwKIHsKICAiZSI6ICJGaW5kIFByb2JsZW0gRGV2aWNlcyIsCiAgImEiOiAi2KfZhNio2K3YqyDYudmGINij2KzZh9iy2Kkg2KjZh9inINmF2LTYp9mD2YQiCiB9LAogewogICJlIjogIkJhY2sgVXAgQWxsIERyaXZlcnMiLAogICJhIjogItmG2LPYriDYp9it2KrZitin2LfZiiDZhNmD2YQg2KfZhNiq2LnYsdmK2YHYp9iqIgogfSwKIHsKICAiZSI6ICJPcGVuIEJhY2t1cHMgRm9sZGVyIiwKICAiYSI6ICLZgdiq2K0g2YXYrNmE2K8g2KfZhNmG2LPYriDYp9mE2KfYrdiq2YrYp9i32YrYqSIKIH0sCiB7CiAgImUiOiAiUmVwb3J0cyIsCiAgImEiOiAi2KfZhNiq2YLYp9ix2YrYsSIKIH0sCiB7CiAgImUiOiAiQmF0dGVyeSBSZXBvcnQiLAogICJhIjogItiq2YLYsdmK2LEg2KfZhNio2LfYp9ix2YrYqSIKIH0sCiB7CiAgImUiOiAiSW5zdGFsbGVkIFByb2dyYW1zIChDU1YpIiwKICAiYSI6ICLYp9mE2KjYsdin2YXYrCDYp9mE2YXYq9io2KrYqSAoQ1NWKSIKIH0sCiB7CiAgImUiOiAiUmVjZW50IFN5c3RlbSBFcnJvcnMiLAogICJhIjogItij2K3Yr9irINij2K7Yt9in2KEg2KfZhNmG2LjYp9mFIgogfSwKIHsKICAiZSI6ICJSZXN1bHRzIHdpbGwgYXBwZWFyIGhlcmUuLi4iLAogICJhIjogItiz2KrYuNmH2LEg2KfZhNmG2KrYp9im2Kwg2YfZhtinLi4uIgogfSwKIHsKICAiZSI6ICJUZXN0IENvbm5lY3Rpb24iLAogICJhIjogItin2K7Yqtio2KfYsSDYp9mE2KfYqti12KfZhCIKIH0sCiB7CiAgImUiOiAiU3lzdGVtIEluZm8iLAogICJhIjogItmF2LnZhNmI2YXYp9iqINin2YTZhti42KfZhSIKIH0sCiB7CiAgImUiOiAiU2lnbmVkLWluIFVzZXJzIiwKICAiYSI6ICLYp9mE2YXYs9iq2K7Yr9mF2YjZhiDYp9mE2YXYqti12YTZiNmGIgogfSwKIHsKICAiZSI6ICJVcGRhdGUgR3JvdXAgUG9saWN5IiwKICAiYSI6ICLYqtit2K/ZitirINiz2YrYp9iz2KfYqiDYp9mE2YXYrNmF2YjYudipIgogfSwKIHsKICAiZSI6ICJPcGVuIiwKICAiYSI6ICLZgdiq2K0iCiB9LAogewogICJlIjogIlJlbW90ZSBEZXNrdG9wIiwKICAiYSI6ICLYs9i32K0g2KfZhNmF2YPYqtioINin2YTYqNi52YrYryIKIH0sCiB7CiAgImUiOiAiUmVtb3RlIEFzc2lzdGFuY2UiLAogICJhIjogItin2YTZhdiz2KfYudiv2Kkg2LnZhiDYqNi52K8iCiB9LAogewogICJlIjogIk9wZW4gQyQgU2hhcmUiLAogICJhIjogItmB2KrYrSDYp9mE2YXYtNin2LHZg9ipIEMkIgogfSwKIHsKICAiZSI6ICJQb3dlciIsCiAgImEiOiAi2KfZhNi32KfZgtipIgogfSwKIHsKICAiZSI6ICJSZXN0YXJ0IGFuZCBzaHV0ZG93biBzdGFydCBhIDMwIHNlY29uZCBjb3VudGRvd24sIHNvIHRoZSB1c2VyIHNlZXMgYSB3YXJuaW5nLiBZb3UgY2FuIGNhbmNlbCBpdC4iLAogICJhIjogItil2LnYp9iv2Kkg2KfZhNiq2LTYutmK2YQg2YjYp9mE2KXZitmC2KfZgSDZitio2K/YotmGINi52K/Zi9mR2Kcg2KrZhtin2LLZhNmK2YvYpyAzMCDYq9in2YbZitipINmE2YrYsdmJINin2YTZhdiz2KrYrtiv2YUg2KrYrdiw2YrYsdmL2KcuINmK2YXZg9mG2YMg2KXZhNi62KfYpNmHLiIKIH0sCiB7CiAgImUiOiAiUmVzdGFydCIsCiAgImEiOiAi2KXYudin2K/YqSDYp9mE2KrYtNi62YrZhCIKIH0sCiB7CiAgImUiOiAiU2h1dCBEb3duIiwKICAiYSI6ICLYpdmK2YLYp9mBINin2YTYqti02LrZitmEIgogfSwKIHsKICAiZSI6ICJDYW5jZWwgU2h1dGRvd24iLAogICJhIjogItil2YTYutin2KEg2KfZhNil2YrZgtin2YEiCiB9LAogewogICJlIjogIlJ1biBhIFBvd2VyU2hlbGwgY29tbWFuZCBvbiB0aGUgcmVtb3RlIFBDIiwKICAiYSI6ICLYqti02LrZitmEINij2YXYsSBQb3dlclNoZWxsINi52YTZiSDYp9mE2KzZh9in2LIg2KfZhNio2LnZitivIgogfSwKIHsKICAiZSI6ICJSdW4gQ29tbWFuZCIsCiAgImEiOiAi2KrYtNi62YrZhCDYp9mE2KPZhdixIgogfSwKIHsKICAiZSI6ICJSZW1vdGluZyBzZXR1cCIsCiAgImEiOiAi2KXYudiv2KfYryDYp9mE2KrYrdmD2YUg2LnZhiDYqNi52K8iCiB9LAogewogICJlIjogIkVuYWJsZSBSZW1vdGluZyBvbiBUaGlzIFBDIiwKICAiYSI6ICLYqtmB2LnZitmEINin2YTYqtit2YPZhSDYudmGINio2LnYryDYudmE2Ykg2YfYsNinINin2YTYrNmH2KfYsiIKIH0sCiB7CiAgImUiOiAiQWRkIENvbXB1dGVyIHRvIFRydXN0ZWRIb3N0cyIsCiAgImEiOiAi2KXYttin2YHYqSDYp9mE2KzZh9in2LIg2KXZhNmJIFRydXN0ZWRIb3N0cyIKIH0sCiB7CiAgImUiOiAiTmV0d29yayBhZGFwdGVyIGluZm9ybWF0aW9uIGFuZCBjb25uZWN0aXZpdHkgdHJvdWJsZXNob290aW5nLiIsCiAgImEiOiAi2YXYudmE2YjZhdin2Kog2YPYsdmI2Kog2KfZhNi02KjZg9ipINmI2KfYs9iq2YPYtNin2YEg2YXYtNin2YPZhCDYp9mE2KfYqti12KfZhC4iCiB9LAogewogICJlIjogIk5ldHdvcmsgQWRhcHRlcnMiLAogICJhIjogItmD2LHZiNiqINin2YTYtNio2YPYqSIKIH0sCiB7CiAgImUiOiAiUmVmcmVzaCBBZGFwdGVycyIsCiAgImEiOiAi2KrYrdiv2YrYqyDYp9mE2YPYsdmI2KoiCiB9LAogewogICJlIjogIkNsaWNrIFJlZnJlc2ggQWRhcHRlcnMgdG8gbG9hZCBuZXR3b3JrIGluZm9ybWF0aW9uLiIsCiAgImEiOiAi2KfYtti62Lcg2KrYrdiv2YrYqyDYp9mE2YPYsdmI2Kog2YTYudix2LYg2YXYudmE2YjZhdin2Kog2KfZhNi02KjZg9ipLiIKIH0sCiB7CiAgImUiOiAiQ29ubmVjdGl2aXR5IFRlc3QiLAogICJhIjogItin2K7Yqtio2KfYsSDYp9mE2KfYqti12KfZhCIKIH0sCiB7CiAgImUiOiAiUnVuIFRlc3QiLAogICJhIjogItiq2LTYutmK2YQg2KfZhNin2K7Yqtio2KfYsSIKIH0sCiB7CiAgImUiOiAiQ2hlY2tzIHN0ZXAgYnkgc3RlcDogZGVmYXVsdCBnYXRld2F5LCBETlMgcmVzb2x1dGlvbiwgdGhlbiBpbnRlcm5ldCBhY2Nlc3MuIiwKICAiYSI6ICLZitmB2K3YtSDYrti32YjYqSDYqNiu2LfZiNipOiDYp9mE2KjZiNin2KjYqSDYp9mE2KfZgdiq2LHYp9i22YrYqdiMINir2YUgRE5T2Iwg2KvZhSDYp9mE2KXZhtiq2LHZhtiqLiIKIH0sCiB7CiAgImUiOiAiUGluZyBUZXN0IiwKICAiYSI6ICLYp9iu2KrYqNin2LEgUGluZyIKIH0sCiB7CiAgImUiOiAiRW50ZXIgYSBob3N0bmFtZSBvciBJUCBhZGRyZXNzOiIsCiAgImEiOiAi2KPYr9iu2YQg2KfYs9mFINin2YTYrNmH2KfYsiDYo9mIINi52YbZiNin2YYgSVA6IgogfSwKIHsKICAiZSI6ICJSdW4gUGluZyIsCiAgImEiOiAi2KrYtNi62YrZhCBQaW5nIgogfSwKIHsKICAiZSI6ICJETlMgTG9va3VwIiwKICAiYSI6ICLYp9iz2KrYudmE2KfZhSBETlMiCiB9LAogewogICJlIjogIkVudGVyIGEgaG9zdG5hbWU6IiwKICAiYSI6ICLYo9iv2K7ZhCDYp9iz2YUg2KfZhNmF2YjZgti5OiIKIH0sCiB7CiAgImUiOiAiTG9va3VwIEROUyIsCiAgImEiOiAi2KfYs9iq2LnZhNin2YUiCiB9LAogewogICJlIjogIkROUyBTZXR0aW5ncyIsCiAgImEiOiAi2KXYudiv2KfYr9in2KogRE5TIgogfSwKIHsKICAiZSI6ICJDaGFuZ2UgdGhlIEROUyBzZXJ2ZXJzIG9mIGFsbCBjb25uZWN0ZWQgcGh5c2ljYWwgYWRhcHRlcnMsIG9yIGNsZWFyIHRoZSBsb2NhbCByZXNvbHZlciBjYWNoZS4gUmVxdWlyZXMgQWRtaW5pc3RyYXRvci4iLAogICJhIjogIti62YrZkdixINiu2YjYp9iv2YUgRE5TINmE2YPZhCDZg9ix2YjYqiDYp9mE2LTYqNmD2Kkg2KfZhNmF2KrYtdmE2KnYjCDYo9mIINin2YXYs9itINiw2KfZg9ix2KkgRE5TINin2YTZhdik2YLYqtipLiDZitiq2LfZhNioINi12YTYp9it2YrYp9iqINin2YTZhdiz2KTZiNmELiIKIH0sCiB7CiAgImUiOiAiVXNlIENsb3VkZmxhcmUgKDEuMS4xLjEpIiwKICAiYSI6ICLYp9iz2KrYrtiv2KfZhSBDbG91ZGZsYXJlICgxLjEuMS4xKSIKIH0sCiB7CiAgImUiOiAiVXNlIEdvb2dsZSAoOC44LjguOCkiLAogICJhIjogItin2LPYqtiu2K/Yp9mFIEdvb2dsZSAoOC44LjguOCkiCiB9LAogewogICJlIjogIkF1dG9tYXRpYyAoREhDUCkiLAogICJhIjogItiq2YTZgtin2KbZiiAoREhDUCkiCiB9LAogewogICJlIjogIkZsdXNoIEROUyBDYWNoZSIsCiAgImEiOiAi2YXYs9itINiw2KfZg9ix2KkgRE5TIgogfSwKIHsKICAiZSI6ICJETlMgUHJvdmlkZXJzIiwKICAiYSI6ICLZhdiy2YjYr9mIIEROUyIKIH0sCiB7CiAgImUiOiAiU2VsZWN0IGEgcHJvdmlkZXIgYW5kIHByZXNzIEFwcGx5LiBBcHBsaWVzIHRvIGFsbCBjb25uZWN0ZWQgcGh5c2ljYWwgYWRhcHRlcnMuIFJlcXVpcmVzIEFkbWluaXN0cmF0b3IuIiwKICAiYSI6ICLYp9iu2KrYsSDYp9mE2YXYstmI2K8g2YjYp9i22LrYtyDYqti32KjZitmCLiDZitmP2LfYqNmO2ZHZgiDYudmE2Ykg2YPZhCDZg9ix2YjYqiDYp9mE2LTYqNmD2Kkg2KfZhNmF2KrYtdmE2KkuINmK2KrYt9mE2Kgg2LXZhNin2K3Zitin2Kog2KfZhNmF2LPYpNmI2YQuIgogfSwKIHsKICAiZSI6ICJQcm92aWRlciIsCiAgImEiOiAi2KfZhNmF2LLZiNivIgogfSwKIHsKICAiZSI6ICJQcmltYXJ5IiwKICAiYSI6ICLYp9mE2KPYs9in2LPZiiIKIH0sCiB7CiAgImUiOiAiU2Vjb25kYXJ5IiwKICAiYSI6ICLYp9mE2KvYp9mG2YjZiiIKIH0sCiB7CiAgImUiOiAiQXBwbHkgU2VsZWN0ZWQgUHJvdmlkZXIiLAogICJhIjogItiq2LfYqNmK2YIg2KfZhNmF2LLZiNivINin2YTZhdit2K/YryIKIH0sCiB7CiAgImUiOiAiUXVpY2sgTmV0d29yayBDb21tYW5kcyIsCiAgImEiOiAi2KPZiNin2YXYsSDYtNio2YPYqSDYs9ix2YrYudipIgogfSwKIHsKICAiZSI6ICJFYWNoIGNvbW1hbmQgcnVucyBvbiBpdHMgb3duIGFuZCBpdHMgcmVzdWx0IGFwcGVhcnMgaW4gdGhlIHJlc3VsdHMgYm94IGJlbG93LiIsCiAgImEiOiAi2YPZhCDYo9mF2LEg2YrYudmF2YQg2KjZhdmB2LHYr9mHINmI2KrYuNmH2LEg2YbYqtmK2KzYqtmHINmB2Yog2KfZhNmF2LHYqNi5INio2KfZhNij2LPZgdmELiIKIH0sCiB7CiAgImUiOiAiTmV0d29yayBPcGVyYXRpb24gUmVzdWx0cyIsCiAgImEiOiAi2YbYqtin2KbYrCDYudmF2YTZitin2Kog2KfZhNi02KjZg9ipIgogfSwKIHsKICAiZSI6ICJOZXR3b3JrIHRvb2wgcmVzdWx0cyB3aWxsIGFwcGVhciBoZXJlLi4uIiwKICAiYSI6ICLYs9iq2LjZh9ixINmG2KrYp9im2Kwg2KPYr9mI2KfYqiDYp9mE2LTYqNmD2Kkg2YfZhtinLi4uIgogfSwKIHsKICAiZSI6ICJDbGVhbnVwIiwKICAiYSI6ICLYp9mE2KrZhti42YrZgSIKIH0sCiB7CiAgImUiOiAiUHJldmlldyBvbmx5IChkbyBub3QgZGVsZXRlIGFueXRoaW5nKSIsCiAgImEiOiAi2YXYudin2YrZhtipINmB2YLYtyAo2KjYr9mI2YYg2K3YsNmBINij2Yog2LTZitihKSIKIH0sCiB7CiAgImUiOiAiQ2xlYW4gVGVtcCBGaWxlcyIsCiAgImEiOiAi2K3YsNmBINin2YTZhdmE2YHYp9iqINin2YTZhdik2YLYqtipIgogfSwKIHsKICAiZSI6ICJFbXB0eSBSZWN5Y2xlIEJpbiIsCiAgImEiOiAi2KXZgdix2KfYuiDYs9mE2Kkg2KfZhNmF2K3YsNmI2YHYp9iqIgogfSwKIHsKICAiZSI6ICJDbGVhciBCcm93c2VyIENhY2hlIiwKICAiYSI6ICLZhdiz2K0g2LDYp9mD2LHYqSDYp9mE2YXYqti12YHYrdin2KoiCiB9LAogewogICJlIjogIkNsZWFyIFdpbmRvd3MgVXBkYXRlIENhY2hlIiwKICAiYSI6ICLZhdiz2K0g2LDYp9mD2LHYqSBXaW5kb3dzIFVwZGF0ZSIKIH0sCiB7CiAgImUiOiAiUmVwYWlyIiwKICAiYSI6ICLYp9mE2KXYtdmE2KfYrSIKIH0sCiB7CiAgImUiOiAiRnVsbCBSZXBhaXIgKERJU00gKyBTRkMpIiwKICAiYSI6ICLYpdi12YTYp9itINi02KfZhdmEIChESVNNICsgU0ZDKSIKIH0sCiB7CiAgImUiOiAiRElTTSBSZXN0b3JlSGVhbHRoIiwKICAiYSI6ICJESVNNIFJlc3RvcmVIZWFsdGgiCiB9LAogewogICJlIjogIlNGQyBTY2FuIiwKICAiYSI6ICLZgdit2LUgU0ZDIgogfSwKIHsKICAiZSI6ICJSZXNldCBXaW5zb2NrIiwKICAiYSI6ICLYpdi52KfYr9ipINi22KjYtyBXaW5zb2NrIgogfSwKIHsKICAiZSI6ICJSZXNldCBUQ1AvSVAiLAogICJhIjogItil2LnYp9iv2Kkg2LbYqNi3IFRDUC9JUCIKIH0sCiB7CiAgImUiOiAiUmVzZXQgV2luZG93cyBVcGRhdGUiLAogICJhIjogItil2LnYp9iv2Kkg2LbYqNi3IFdpbmRvd3MgVXBkYXRlIgogfSwKIHsKICAiZSI6ICJJbmZvcm1hdGlvbiIsCiAgImEiOiAi2YXYudmE2YjZhdin2KoiCiB9LAogewogICJlIjogIkRpc2sgU3BhY2UgUmVwb3J0IiwKICAiYSI6ICLYqtmC2LHZitixINmF2LPYp9it2Kkg2KfZhNij2YLYsdin2LUiCiB9LAogewogICJlIjogIlN0YXJ0dXAgUHJvZ3JhbXMiLAogICJhIjogItio2LHYp9mF2Kwg2KjYr9ihINin2YTYqti02LrZitmEIgogfSwKIHsKICAiZSI6ICJDcmVhdGUgUmVzdG9yZSBQb2ludCIsCiAgImEiOiAi2KXZhti02KfYoSDZhtmC2LfYqSDYp9iz2KrYudin2K/YqSIKIH0sCiB7CiAgImUiOiAiTWFpbnRlbmFuY2UgT3V0cHV0IiwKICAiYSI6ICLZhtiq2KfYptisINin2YTYtdmK2KfZhtipIgogfSwKIHsKICAiZSI6ICJNYWludGVuYW5jZSByZXN1bHRzIHdpbGwgYXBwZWFyIGhlcmUuLi4iLAogICJhIjogItiz2KrYuNmH2LEg2YbYqtin2KbYrCDYp9mE2LXZitin2YbYqSDZh9mG2KcuLi4iCiB9LAogewogICJlIjogIkZpcmV3YWxsIHN0YXR1cywgRGVmZW5kZXIsIHNlY3VyaXR5IGhlYWx0aCBjaGVjayBhbmQgcGVyLWFwcGxpY2F0aW9uIGludGVybmV0IGJsb2NraW5nLiIsCiAgImEiOiAi2K3Yp9mE2Kkg2KfZhNis2K/Yp9ixINin2YTZhtin2LHZiiDZiCBEZWZlbmRlciDZiNmB2K3YtSDYp9mE2KPZhdin2YYg2YjYrdi42LEg2KfZhNil2YbYqtix2YbYqiDZhNmD2YQg2KjYsdmG2KfZhdisLiIKIH0sCiB7CiAgImUiOiAiU2VjdXJpdHkgT3ZlcnZpZXciLAogICJhIjogItmF2YTYrti1INin2YTYo9mF2KfZhiIKIH0sCiB7CiAgImUiOiAiUnVuIFNlY3VyaXR5IENoZWNrIiwKICAiYSI6ICLYqti02LrZitmEINmB2K3YtSDYp9mE2KPZhdin2YYiCiB9LAogewogICJlIjogIkVuYWJsZSBGaXJld2FsbCAoYWxsIHByb2ZpbGVzKSIsCiAgImEiOiAi2KrZgdi52YrZhCDYp9mE2KzYr9in2LEg2KfZhNmG2KfYsdmKICjZg9mEINin2YTZhdmE2YHYp9iqKSIKIH0sCiB7CiAgImUiOiAiVXBkYXRlIERlZmVuZGVyIFNpZ25hdHVyZXMiLAogICJhIjogItiq2K3Yr9mK2Ksg2KrYudix2YrZgdin2KogRGVmZW5kZXIiCiB9LAogewogICJlIjogIkRlZmVuZGVyIFF1aWNrIFNjYW4iLAogICJhIjogItmB2K3YtSBEZWZlbmRlciDYp9mE2LPYsdmK2LkiCiB9LAogewogICJlIjogIkNoZWNrIEhvc3RzIEZpbGUiLAogICJhIjogItmB2K3YtSDZhdmE2YEgSG9zdHMiCiB9LAogewogICJlIjogIkJsb2NrIEFwcGxpY2F0aW9ucyBmcm9tIHRoZSBJbnRlcm5ldCIsCiAgImEiOiAi2K3YuNixINin2YTYqNix2KfZhdisINmF2YYg2KfZhNil2YbYqtix2YbYqiIKIH0sCiB7CiAgImUiOiAiQ3JlYXRlcyBpbmJvdW5kICsgb3V0Ym91bmQgYmxvY2sgcnVsZXMgZm9yIGV2ZXJ5IC5leGUgZm91bmQgdW5kZXIgdGhlIHNlbGVjdGVkIGZvbGRlci4gU3lzdGVtIGZvbGRlcnMgYXJlIHByb3RlY3RlZCBhbmQgcmVmdXNlZC4iLAogICJhIjogItmK2YbYtNimINmC2YjYp9i52K8g2K3YuNixINmE2YTYr9iu2YjZhCDZiNin2YTYrtix2YjYrCDZhNmD2YQg2YXZhNmBIC5leGUg2K/Yp9iu2YQg2KfZhNmF2KzZhNivINin2YTZhdit2K/Yry4g2YXYrNmE2K/Yp9iqINin2YTZhti42KfZhSDZhdit2YXZitipINmI2YXYsdmB2YjYttipLiIKIH0sCiB7CiAgImUiOiAiQnJvd3NlLi4uIiwKICAiYSI6ICLYp9iz2KrYudix2KfYti4uLiIKIH0sCiB7CiAgImUiOiAiU2NhbiBGb2xkZXIgU3RhdHVzIiwKICAiYSI6ICLYrdin2YTYqSDYp9mE2YXYrNmE2K8iCiB9LAogewogICJlIjogIkJsb2NrIEFsbCBFWEUiLAogICJhIjogItit2LjYsSDZg9mEINmF2YTZgdin2KogRVhFIgogfSwKIHsKICAiZSI6ICJVbmJsb2NrIEFsbCBFWEUiLAogICJhIjogItil2YTYutin2KEg2K3YuNixINmD2YQg2YXZhNmB2KfYqiBFWEUiCiB9LAogewogICJlIjogIkxpc3QgQWxsIEJsb2NrIFJ1bGVzIiwKICAiYSI6ICLYudix2LYg2YPZhCDZgtmI2KfYudivINin2YTYrdi42LEiCiB9LAogewogICJlIjogIlNlY3VyaXR5IE91dHB1dCIsCiAgImEiOiAi2YbYqtin2KbYrCDYp9mE2KPZhdin2YYiCiB9LAogewogICJlIjogIlNlY3VyaXR5IHJlc3VsdHMgd2lsbCBhcHBlYXIgaGVyZS4uLiIsCiAgImEiOiAi2LPYqti42YfYsSDZhtiq2KfYptisINin2YTYo9mF2KfZhiDZh9mG2KcuLi4iCiB9LAogewogICJlIjogIlByaW50ZXIgZGlzY292ZXJ5LCBxdWV1ZSBhbmQgc3Bvb2xlciBtYW5hZ2VtZW50LiIsCiAgImEiOiAi2KfZg9iq2LTYp9mBINin2YTYt9in2KjYudin2Kog2YjYpdiv2KfYsdipINmC2KfYptmF2Kkg2KfZhNi32KjYp9i52Kkg2YjYp9mE2YAgU3Bvb2xlci4iCiB9LAogewogICJlIjogIlJlZnJlc2ggUHJpbnRlcnMiLAogICJhIjogItiq2K3Yr9mK2Ksg2KfZhNi32KfYqNi52KfYqiIKIH0sCiB7CiAgImUiOiAiU2V0IGFzIERlZmF1bHQiLAogICJhIjogItiq2LnZitmK2YYg2YPYp9mB2KrYsdin2LbZitipIgogfSwKIHsKICAiZSI6ICJQcmludCBUZXN0IFBhZ2UiLAogICJhIjogIti32KjYp9i52Kkg2LXZgdit2Kkg2KfYrtiq2KjYp9ixIgogfSwKIHsKICAiZSI6ICJSZXN0YXJ0IFNwb29sZXIiLAogICJhIjogItil2LnYp9iv2Kkg2KrYtNi62YrZhCBTcG9vbGVyIgogfSwKIHsKICAiZSI6ICJDbGVhciBQcmludCBRdWV1ZSIsCiAgImEiOiAi2YXYs9itINmC2KfYptmF2Kkg2KfZhNi32KjYp9i52KkiCiB9LAogewogICJlIjogIkZpeCBFcnJvciAweDAwMDAwMTFiIiwKICAiYSI6ICLYpdi12YTYp9itINin2YTYrti32KMgMHgwMDAwMDExYiIKIH0sCiB7CiAgImUiOiAiUHJpbnRlciIsCiAgImEiOiAi2KfZhNi32KfYqNi52KkiCiB9LAogewogICJlIjogIkRyaXZlciIsCiAgImEiOiAi2KfZhNiq2LnYsdmK2YEiCiB9LAogewogICJlIjogIlBvcnQiLAogICJhIjogItin2YTZhdmG2YHYsCIKIH0sCiB7CiAgImUiOiAiRGVmYXVsdCIsCiAgImEiOiAi2KfZgdiq2LHYp9i22YrYqSIKIH0sCiB7CiAgImUiOiAiSm9icyIsCiAgImEiOiAi2KfZhNmF2YfYp9mFIgogfSwKIHsKICAiZSI6ICJCYWNrdXAgJiBSZXN0b3JlIFByaW50ZXJzIiwKICAiYSI6ICLZhtiz2K4g2YjYp9iz2KrYsdis2KfYuSDYp9mE2LfYp9io2LnYp9iqIgogfSwKIHsKICAiZSI6ICJCYWNrdXAgU2VsZWN0ZWQgUHJpbnRlcnMiLAogICJhIjogItmG2LPYriDYp9it2KrZitin2LfZiiDZhNmE2LfYp9io2LnYp9iqINin2YTZhdit2K/Yr9ipIgogfSwKIHsKICAiZSI6ICJGdWxsIEJhY2t1cCAoUHJpbnRCcm0pIiwKICAiYSI6ICLZhtiz2K4g2KfYrdiq2YrYp9i32Yog2YPYp9mF2YQgKFByaW50QnJtKSIKIH0sCiB7CiAgImUiOiAiUmVzdG9yZSBTZWxlY3RlZCBCYWNrdXAiLAogICJhIjogItin2LPYqtix2KzYp9i5INin2YTZhtiz2K7YqSDYp9mE2YXYrdiv2K/YqSIKIH0sCiB7CiAgImUiOiAiUmVzdG9yZSBGcm9tIEZpbGUuLi4iLAogICJhIjogItin2LPYqtix2KzYp9i5INmF2YYg2YXZhNmBLi4uIgogfSwKIHsKICAiZSI6ICJEZWxldGUgQmFja3VwIiwKICAiYSI6ICLYrdiw2YEg2KfZhNmG2LPYrtipIgogfSwKIHsKICAiZSI6ICJCYWNrdXAiLAogICJhIjogItin2YTZhtiz2K7YqSIKIH0sCiB7CiAgImUiOiAiVHlwZSIsCiAgImEiOiAi2KfZhNmG2YjYuSIKIH0sCiB7CiAgImUiOiAiRGV0YWlscyIsCiAgImEiOiAi2KfZhNiq2YHYp9i12YrZhCIKIH0sCiB7CiAgImUiOiAiQWRkIGEgTmV3IFByaW50ZXIiLAogICJhIjogItil2LbYp9mB2Kkg2LfYp9io2LnYqSDYrNiv2YrYr9ipIgogfSwKIHsKICAiZSI6ICJQcmludGVyIG5hbWUgKG9wdGlvbmFsKSIsCiAgImEiOiAi2KfYs9mFINin2YTYt9in2KjYudipICjYp9iu2KrZitin2LHZiikiCiB9LAogewogICJlIjogIklQIGFkZHJlc3Mgb3IgaG9zdCBuYW1lIiwKICAiYSI6ICLYudmG2YjYp9mGIElQINij2Ygg2KfYs9mFINin2YTYrNmH2KfYsiIKIH0sCiB7CiAgImUiOiAiSW5zdGFsbGVkIGRyaXZlcnMgKHNlbGVjdCBvbmUpIiwKICAiYSI6ICLYp9mE2KrYudix2YrZgdin2Kog2KfZhNmF2KvYqNiq2KkgKNin2K7YqtixINmI2KfYrdiv2YvYpykiCiB9LAogewogICJlIjogIlNvdXJjZSIsCiAgImEiOiAi2KfZhNmF2LXYr9ixIgogfSwKIHsKICAiZSI6ICJSZWZyZXNoIERyaXZlcnMiLAogICJhIjogItiq2K3Yr9mK2Ksg2KfZhNiq2LnYsdmK2YHYp9iqIgogfSwKIHsKICAiZSI6ICJJbnN0YWxsIERyaXZlciBGcm9tIC5pbmYuLi4iLAogICJhIjogItiq2KvYqNmK2Kog2KrYudix2YrZgSDZhdmGINmF2YTZgSAuaW5mLi4uIgogfSwKIHsKICAiZSI6ICJBZGQgUHJpbnRlciIsCiAgImEiOiAi2KXYttin2YHYqSDYp9mE2LfYp9io2LnYqSIKIH0sCiB7CiAgImUiOiAiV2luZG93cyBBZGQgUHJpbnRlciBXaXphcmQiLAogICJhIjogItmF2LnYp9mE2Kwg2KXYttin2YHYqSDYt9in2KjYudipINmB2YogV2luZG93cyIKIH0sCiB7CiAgImUiOiAiUHJpbnRlciBPdXRwdXQiLAogICJhIjogItmG2KrYp9im2Kwg2KfZhNi32KfYqNi52KfYqiIKIH0sCiB7CiAgImUiOiAiUHJpbnRlciByZXN1bHRzIHdpbGwgYXBwZWFyIGhlcmUuLi4iLAogICJhIjogItiz2KrYuNmH2LEg2YbYqtin2KbYrCDYp9mE2LfYp9io2LnYp9iqINmH2YbYpy4uLiIKIH0sCiB7CiAgImUiOiAiRG9tYWluIC8gd29ya2dyb3VwIHN0YXR1cywgR3JvdXAgUG9saWN5IHRvb2xzLCBkaXJlY3RvcnkgdXNlciBsb29rdXAgYW5kIGxvY2FsIGFjY291bnQgbWFuYWdlbWVudC4iLAogICJhIjogItit2KfZhNipINin2YTYr9mI2YXZitmGIC8g2YXYrNmF2YjYudipINin2YTYudmF2YQg2YjYo9iv2YjYp9iqINiz2YrYp9iz2KfYqiDYp9mE2YXYrNmF2YjYudipINmI2KfZhNio2K3YqyDYudmGINin2YTZhdiz2KrYrtiv2YXZitmGINmI2KXYr9in2LHYqSDYp9mE2K3Ys9in2KjYp9iqINin2YTZhdit2YTZitipLiIKIH0sCiB7CiAgImUiOiAiRG9tYWluIC8gV29ya2dyb3VwIiwKICAiYSI6ICLYp9mE2K/ZiNmF2YrZhiAvINmF2KzZhdmI2LnYqSDYp9mE2LnZhdmEIgogfSwKIHsKICAiZSI6ICJDbGljayBSZWZyZXNoIHRvIGxvYWQgZG9tYWluIGluZm9ybWF0aW9uLiIsCiAgImEiOiAi2KfYtti62Lcg2KrYrdiv2YrYqyDZhNi52LHYtiDZhdi52YTZiNmF2KfYqiDYp9mE2K/ZiNmF2YrZhi4iCiB9LAogewogICJlIjogIlJlZnJlc2giLAogICJhIjogItiq2K3Yr9mK2KsiCiB9LAogewogICJlIjogIkN1cnJlbnQgVXNlciAmIEdyb3VwcyIsCiAgImEiOiAi2KfZhNmF2LPYqtiu2K/ZhSDYp9mE2K3Yp9mE2Yog2YjZhdis2YXZiNi52KfYqtmHIgogfSwKIHsKICAiZSI6ICJHUFVwZGF0ZSAvZm9yY2UiLAogICJhIjogIkdQVXBkYXRlIC9mb3JjZSIKIH0sCiB7CiAgImUiOiAiR1BSZXN1bHQgU3VtbWFyeSIsCiAgImEiOiAi2YXZhNiu2LUgR1BSZXN1bHQiCiB9LAogewogICJlIjogIlRlc3QgU2VjdXJlIENoYW5uZWwiLAogICJhIjogItin2K7Yqtio2KfYsSDYp9mE2YLZhtin2Kkg2KfZhNii2YXZhtipIgogfSwKIHsKICAiZSI6ICJEaXJlY3RvcnkgVXNlciBMb29rdXAgKGRvbWFpbi1qb2luZWQgUENzKSIsCiAgImEiOiAi2KfZhNio2K3YqyDYudmGINmF2LPYqtiu2K/ZhSDZgdmKINin2YTYr9mE2YrZhCAo2KPYrNmH2LLYqSDYp9mE2K/ZiNmF2YrZhikiCiB9LAogewogICJlIjogIkxvb2t1cCIsCiAgImEiOiAi2KjYrdirIgogfSwKIHsKICAiZSI6ICJFbnRlciBhIHNBTUFjY291bnROYW1lLiBSZWFkLW9ubHk6IHNob3dzIGVuYWJsZWQgLyBsb2NrZWQgc3RhdGUsIHBhc3N3b3JkIGFnZSBhbmQgZ3JvdXAgY291bnQuIiwKICAiYSI6ICLYo9iv2K7ZhCBzQU1BY2NvdW50TmFtZS4g2YTZhNmC2LHYp9ih2Kkg2YHZgti3OiDZiti52LHYtiDYrdin2YTYqSDYp9mE2KrZgdi52YrZhCDZiNin2YTZgtmB2YQg2YjYudmF2LEg2YPZhNmF2Kkg2KfZhNmF2LHZiNixINmI2LnYr9ivINin2YTZhdis2YXZiNi52KfYqi4iCiB9LAogewogICJlIjogIkxvY2FsIEFjY291bnRzIiwKICAiYSI6ICLYp9mE2K3Ys9in2KjYp9iqINin2YTZhdit2YTZitipIgogfSwKIHsKICAiZSI6ICJSZWZyZXNoIFVzZXJzIiwKICAiYSI6ICLYqtit2K/ZitirINin2YTZhdiz2KrYrtiv2YXZitmGIgogfSwKIHsKICAiZSI6ICJFbmFibGUgLyBEaXNhYmxlIFNlbGVjdGVkIiwKICAiYSI6ICLYqtmB2LnZitmEIC8g2KrYudi32YrZhCDYp9mE2YXYrdiv2K8iCiB9LAogewogICJlIjogIlJlc2V0IFBhc3N3b3JkIiwKICAiYSI6ICLYpdi52KfYr9ipINiq2LnZitmK2YYg2YPZhNmF2Kkg2KfZhNmF2LHZiNixIgogfSwKIHsKICAiZSI6ICJVc2VyIiwKICAiYSI6ICLYp9mE2YXYs9iq2K7Yr9mFIgogfSwKIHsKICAiZSI6ICJFbmFibGVkIiwKICAiYSI6ICLZhdmB2LnZkdmEIgogfSwKIHsKICAiZSI6ICJMYXN0IExvZ29uIiwKICAiYSI6ICLYotiu2LEg2K/YrtmI2YQiCiB9LAogewogICJlIjogIlBhc3N3b3JkIFNldCIsCiAgImEiOiAi2KrYp9ix2YrYriDZg9mE2YXYqSDYp9mE2YXYsdmI2LEiCiB9LAogewogICJlIjogIkRlc2NyaXB0aW9uIiwKICAiYSI6ICLYp9mE2YjYtdmBIgogfSwKIHsKICAiZSI6ICJBY2NvdW50IE91dHB1dCIsCiAgImEiOiAi2YbYqtin2KbYrCDYp9mE2K3Ys9in2KjYp9iqIgogfSwKIHsKICAiZSI6ICJRdWljayBmaXhlcyBmb3IgY29tbW9uIHVzZXIgcmVxdWVzdHMuIEVhY2ggY2hhbmdlIGFza3MgZm9yIGNvbmZpcm1hdGlvbiBmaXJzdC4iLAogICJhIjogItit2YTZiNmEINiz2LHZiti52Kkg2YTYt9mE2KjYp9iqINin2YTZhdiz2KrYrtiv2YXZitmGINin2YTYtNin2KbYudipLiDZg9mEINiq2LrZitmK2LEg2YrYt9mE2Kgg2KrYo9mD2YrYr9mL2Kcg2KPZiNmE2YvYpy4iCiB9LAogewogICJlIjogIktleWJvYXJkIGxhbmd1YWdlIHN3aXRjaCAoQWx0ICsgU2hpZnQpIiwKICAiYSI6ICLYqtio2K/ZitmEINmE2LrYqSDYp9mE2YPZitio2YjYsdivIChBbHQgKyBTaGlmdCkiCiB9LAogewogICJlIjogIkFwcGx5IEZpeCIsCiAgImEiOiAi2KrYt9io2YrZgiDYp9mE2K3ZhCIKIH0sCiB7CiAgImUiOiAiUmV2ZXJ0IHRvIERlZmF1bHQiLAogICJhIjogItin2YTYsdis2YjYuSDZhNmE2YjYtti5INin2YTYp9mB2KrYsdin2LbZiiIKIH0sCiB7CiAgImUiOiAiV2luZG93cyBlZGl0aW9uOiBzd2l0Y2ggdG8gUHJvIiwKICAiYSI6ICLYpdi12K/Yp9ixIFdpbmRvd3M6INin2YTYqtit2YjZitmEINil2YTZiSBQcm8iCiB9LAogewogICJlIjogIlNob3cgQ3VycmVudCBFZGl0aW9uIiwKICAiYSI6ICLYudix2LYg2KfZhNil2LXYr9in2LEg2KfZhNit2KfZhNmKIgogfSwKIHsKICAiZSI6ICJTd2l0Y2ggdG8gUHJvIiwKICAiYSI6ICLYp9mE2KrYrdmI2YrZhCDYpdmE2YkgUHJvIgogfSwKIHsKICAiZSI6ICJPZmZpY2U6IGZpeCB1cGRhdGUtY2hhbm5lbCBwb2xpY3kgYmxvY2tpbmcgaW5zdGFsbCIsCiAgImEiOiAiT2ZmaWNlOiDYpdi12YTYp9itINiz2YrYp9iz2Kkg2YLZhtin2Kkg2KfZhNiq2K3Yr9mK2Ksg2KfZhNiq2Yog2KrZhdmG2Lkg2KfZhNiq2KvYqNmK2KoiCiB9LAogewogICJlIjogIkZpeCBPZmZpY2UgVXBkYXRlIENoYW5uZWwiLAogICJhIjogItil2LXZhNin2K0g2YLZhtin2Kkg2KrYrdiv2YrYqyBPZmZpY2UiCiB9LAogewogICJlIjogIk91dGxvb2s6IHNldCBPU1QgLyBQU1Qgc2l6ZSBsaW1pdCIsCiAgImEiOiAiT3V0bG9vazog2KrYrdiv2YrYryDYrdis2YUg2YXZhNmBIE9TVCAvIFBTVCIKIH0sCiB7CiAgImUiOiAiU2l6ZSAoR0IpOiIsCiAgImEiOiAi2KfZhNit2KzZhSAo2KzZitis2KcpOiIKIH0sCiB7CiAgImUiOiAiQXBwbHkgU2l6ZSBMaW1pdCIsCiAgImEiOiAi2KrYt9io2YrZgiDYp9mE2K3YryIKIH0sCiB7CiAgImUiOiAiU3lzdGVtIHRvb2xzIGFuZCBmaXhlcyIsCiAgImEiOiAi2KPYr9mI2KfYqiDZiNil2LXZhNin2K3Yp9iqINin2YTZhti42KfZhSIKIH0sCiB7CiAgImUiOiAiV2luZG93cyBhY3RpdmF0aW9uIHN0YXR1cyAocmVhZCBvbmx5KSwgV01JIHJlcGFpciwgdGltZSBzZXJ2ZXIgZml4IGFuZCBwb3dlciBwbGFucy4iLAogICJhIjogItit2KfZhNipINiq2YbYtNmK2LcgV2luZG93cyAo2YTZhNmC2LHYp9ih2Kkg2YHZgti3KdiMINmI2KXYtdmE2KfYrSBXTUnYjCDZiNiz2YrYsdmB2LEg2KfZhNmI2YLYqtiMINmI2K7Yt9i3INin2YTYt9in2YLYqS4iCiB9LAogewogICJlIjogIkNoZWNrIEFjdGl2YXRpb24gU3RhdHVzIiwKICAiYSI6ICLZgdit2LUg2K3Yp9mE2Kkg2KfZhNiq2YbYtNmK2LciCiB9LAogewogICJlIjogIkNoZWNrIC8gUmVwYWlyIFdNSSIsCiAgImEiOiAi2YHYrdi1IC8g2KXYtdmE2KfYrSBXTUkiCiB9LAogewogICJlIjogIlRpbWUgU2VydmVyOiBwb29sLm50cC5vcmciLAogICJhIjogItiz2YrYsdmB2LEg2KfZhNmI2YLYqjogcG9vbC5udHAub3JnIgogfSwKIHsKICAiZSI6ICJVbHRpbWF0ZSBQZXJmb3JtYW5jZTogT24iLAogICJhIjogItin2YTYo9iv2KfYoSDYp9mE2KPZgti12Yk6INiq2LTYutmK2YQiCiB9LAogewogICJlIjogIlJlc2V0IFBvd2VyIFBsYW5zIiwKICAiYSI6ICLYpdi52KfYr9ipINi22KjYtyDYrti32Lcg2KfZhNi32KfZgtipIgogfSwKIHsKICAiZSI6ICJPcGVuIFdpbmRvd3MgcGFuZWxzIiwKICAiYSI6ICLZgdiq2K0g2YTZiNit2KfYqiBXaW5kb3dzIgogfSwKIHsKICAiZSI6ICJNeSBDb21tYW5kcyIsCiAgImEiOiAi2KPZiNin2YXYsdmKIgogfSwKIHsKICAiZSI6ICJFdmVyeSBjb21tYW5kIHlvdSBzYXZlIGluIEN1c3RvbSBDb21tYW5kcyBhcHBlYXJzIGhlcmUgYXV0b21hdGljYWxseSBhcyBhIGJ1dHRvbi4gQ2xpY2sgYSBidXR0b24gdG8gcnVuIGl0ICh5b3UgY29uZmlybSBmaXJzdCkuIiwKICAiYSI6ICLZg9mEINij2YXYsSDYqtit2YHYuNmHINmB2Yog2KfZhNij2YjYp9mF2LEg2KfZhNmF2K7Ytdi12Kkg2YrYuNmH2LEg2YfZhtinINmD2LLYsS4g2KfYtti62Lcg2KfZhNiy2LEg2YTYqti02LrZitmE2YcgKNmF2Lkg2KrYo9mD2YrYryDZgtio2YQg2KfZhNiq2YbZgdmK2LApLiIKIH0sCiB7CiAgImUiOiAiQ29tbWFuZCBuYW1lIiwKICAiYSI6ICLYp9iz2YUg2KfZhNij2YXYsSIKIH0sCiB7CiAgImUiOiAiUG93ZXJTaGVsbCBjb2RlIiwKICAiYSI6ICLZg9mI2K8gUG93ZXJTaGVsbCIKIH0sCiB7CiAgImUiOiAiU2F2ZSBDb21tYW5kIiwKICAiYSI6ICLYrdmB2Lgg2KfZhNij2YXYsSIKIH0sCiB7CiAgImUiOiAiUnVuIFdpdGhvdXQgU2F2aW5nIiwKICAiYSI6ICLYqti02LrZitmEINio2K/ZiNmGINit2YHYuCIKIH0sCiB7CiAgImUiOiAiTmV3IC8gQ2xlYXIgRmllbGRzIiwKICAiYSI6ICLYrNiv2YrYryAvINmF2LPYrSDYp9mE2K3ZgtmI2YQiCiB9LAogewogICJlIjogIlNhdmVkIGNvbW1hbmRzIiwKICAiYSI6ICLYp9mE2KPZiNin2YXYsSDYp9mE2YXYrdmB2YjYuNipIgogfSwKIHsKICAiZSI6ICJSdW4gU2VsZWN0ZWQiLAogICJhIjogItiq2LTYutmK2YQg2KfZhNmF2K3Yr9ivIgogfSwKIHsKICAiZSI6ICJFZGl0IFNlbGVjdGVkIiwKICAiYSI6ICLYqti52K/ZitmEINin2YTZhdit2K/YryIKIH0sCiB7CiAgImUiOiAiRXhwb3J0IEJhY2t1cCIsCiAgImEiOiAi2KrYtdiv2YrYsSDZhtiz2K7YqSDYp9it2KrZitin2LfZitipIgogfSwKIHsKICAiZSI6ICJJbXBvcnQiLAogICJhIjogItin2LPYqtmK2LHYp9ivIgogfSwKIHsKICAiZSI6ICJPcGVuIEZvbGRlciIsCiAgImEiOiAi2YHYqtitINin2YTZhdis2YTYryIKIH0sCiB7CiAgImUiOiAiTmFtZSIsCiAgImEiOiAi2KfZhNin2LPZhSIKIH0sCiB7CiAgImUiOiAiQ29tbWFuZCIsCiAgImEiOiAi2KfZhNij2YXYsSIKIH0sCiB7CiAgImUiOiAiU2F2ZWQiLAogICJhIjogItiq2KfYsdmK2K4g2KfZhNit2YHYuCIKIH0sCiB7CiAgImUiOiAiRXNzZW50aWFsIiwKICAiYSI6ICLYo9iz2KfYs9mK2KkiCiB9LAogewogICJlIjogIlByZWZlcmVuY2VzIiwKICAiYSI6ICLYp9mE2KrZgdi22YrZhNin2KoiCiB9LAogewogICJlIjogIkFkdmFuY2VkIChjYXV0aW9uKSIsCiAgImEiOiAi2YXYqtmC2K/ZhdipICjYqNit2LDYsSkiCiB9LAogewogICJlIjogIldpbmRvd3MgRmVhdHVyZXMiLAogICJhIjogItmF2YrYstin2KogV2luZG93cyIKIH0sCiB7CiAgImUiOiAiUmVtb3ZlIEJ1aWx0LWluIEFwcHMiLAogICJhIjogItil2LLYp9mE2Kkg2KfZhNio2LHYp9mF2Kwg2KfZhNmF2K/Zhdis2KkiCiB9LAogewogICJlIjogIkFwcGx5IFNlbGVjdGVkIiwKICAiYSI6ICLYqti32KjZitmCINin2YTZhdit2K/YryIKIH0sCiB7CiAgImUiOiAiVW5kbyBTZWxlY3RlZCIsCiAgImEiOiAi2KfZhNiq2LHYp9is2Lkg2LnZhiDYp9mE2YXYrdiv2K8iCiB9LAogewogICJlIjogIkNoZWNrIFN0YXR1cyIsCiAgImEiOiAi2YHYrdi1INin2YTYrdin2YTYqSIKIH0sCiB7CiAgImUiOiAiU2VsZWN0OiBTdGFuZGFyZCIsCiAgImEiOiAi2KrYrdiv2YrYrzog2YLZitin2LPZiiIKIH0sCiB7CiAgImUiOiAiU2VsZWN0OiBNaW5pbWFsIiwKICAiYSI6ICLYqtit2K/ZitivOiDYo9iv2YbZiSIKIH0sCiB7CiAgImUiOiAiU2VsZWN0OiBBZHZhbmNlZCIsCiAgImEiOiAi2KrYrdiv2YrYrzog2YXYqtmC2K/ZhSIKIH0sCiB7CiAgImUiOiAiQ2xlYXIgU2VsZWN0aW9uIiwKICAiYSI6ICLZhdiz2K0g2KfZhNiq2K3Yr9mK2K8iCiB9LAogewogICJlIjogIkl0ZW0iLAogICJhIjogItin2YTYudmG2LXYsSIKIH0sCiB7CiAgImUiOiAiSW5zdGFsbCBTZWxlY3RlZCIsCiAgImEiOiAi2KrYq9io2YrYqiDYp9mE2YXYrdiv2K8iCiB9LAogewogICJlIjogIlVuaW5zdGFsbCBTZWxlY3RlZCIsCiAgImEiOiAi2KXYstin2YTYqSDYp9mE2YXYrdiv2K8iCiB9LAogewogICJlIjogIlVwZGF0ZSBBbGwgUHJvZ3JhbXMiLAogICJhIjogItiq2K3Yr9mK2Ksg2YPZhCDYp9mE2KjYsdin2YXYrCIKIH0sCiB7CiAgImUiOiAiUHJvZ3JhbSIsCiAgImEiOiAi2KfZhNio2LHZhtin2YXYrCIKIH0sCiB7CiAgImUiOiAiQ2F0ZWdvcnkiLAogICJhIjogItin2YTZgdim2KkiCiB9LAogewogICJlIjogIkxvZ3MiLAogICJhIjogItin2YTYs9is2YTYp9iqIgogfSwKIHsKICAiZSI6ICJOZXcgRGV2aWNlIFJlcG9ydCIsCiAgImEiOiAi2KrZgtix2YrYsSDYrNmH2KfYsiDYrNiv2YrYryIKIH0sCiB7CiAgImUiOiAiT3BlbiBFeHRlcm5hbGx5IiwKICAiYSI6ICLZgdiq2K0g2K7Yp9ix2KzZitmL2KciCiB9LAogewogICJlIjogIkRlbGV0ZSBPbGQgRmlsZXMiLAogICJhIjogItit2LDZgSDYp9mE2YXZhNmB2KfYqiDYp9mE2YLYr9mK2YXYqSIKIH0sCiB7CiAgImUiOiAiRmlsZSIsCiAgImEiOiAi2KfZhNmF2YTZgSIKIH0sCiB7CiAgImUiOiAiTW9kaWZpZWQiLAogICJhIjogItii2K7YsSDYqti52K/ZitmEIgogfSwKIHsKICAiZSI6ICJTaXplIiwKICAiYSI6ICLYp9mE2K3YrNmFIgogfSwKIHsKICAiZSI6ICJTZWxlY3QgYSBmaWxlIHRvIHByZXZpZXcgaXQgaGVyZS4iLAogICJhIjogItin2K7YqtixINmF2YTZgdmL2Kcg2YTZhdi52KfZitmG2KrZhyDZh9mG2KcuIgogfSwKIHsKICAiZSI6ICJBcHBsaWNhdGlvbiBwcmVmZXJlbmNlcyBhbmQgc3RvcmFnZSBzZXR0aW5ncy4iLAogICJhIjogItiq2YHYttmK2YTYp9iqINin2YTYqNix2YbYp9mF2Kwg2YjYpdi52K/Yp9iv2KfYqiDYp9mE2KrYrtiy2YrZhi4iCiB9LAogewogICJlIjogIkJlaGF2aW9yIiwKICAiYSI6ICLYp9mE2LPZhNmI2YMiCiB9LAogewogICJlIjogIkFzayBmb3IgY29uZmlybWF0aW9uIGJlZm9yZSBtYWtpbmcgY2hhbmdlcyIsCiAgImEiOiAi2KfYt9mE2Kgg2KrYo9mD2YrYr9mL2Kcg2YLYqNmEINil2KzYsdin2KEg2KfZhNiq2LrZitmK2LHYp9iqIgogfSwKIHsKICAiZSI6ICJDcmVhdGUgYSByZXN0b3JlIHBvaW50IGJlZm9yZSByaXNreSBhY3Rpb25zIChXaW5zb2NrIC8gVENQLUlQIC8gV2luZG93cyBVcGRhdGUgcmVzZXRzLCBwcmludGVyIFJQQyBmaXgpIiwKICAiYSI6ICLYpdmG2LTYp9ihINmG2YLYt9ipINin2LPYqti52KfYr9ipINmC2KjZhCDYp9mE2KXYrNix2KfYodin2Kog2KfZhNiu2LfYsdipIChXaW5zb2NrIC8gVENQLUlQIC8gV2luZG93cyBVcGRhdGUgLyDYpdi12YTYp9itIFJQQyDZhNmE2LfYp9io2LnYqSkiCiB9LAogewogICJlIjogIlNjYW4gdGhlIGRhc2hib2FyZCBzdW1tYXJ5IGF1dG9tYXRpY2FsbHkgYXQgc3RhcnR1cCIsCiAgImEiOiAi2YHYrdi1INmF2YTYrti1INmE2YjYrdipINin2YTYqtit2YPZhSDYqtmE2YLYp9im2YrZi9inINi52YbYryDYp9mE2KrYtNi62YrZhCIKIH0sCiB7CiAgImUiOiAiRGVmYXVsdHMiLAogICJhIjogItin2YTZgtmK2YUg2KfZhNin2YHYqtix2KfYttmK2KkiCiB9LAogewogICJlIjogIkRlZmF1bHQgcGluZyBob3N0IiwKICAiYSI6ICLYudmG2YjYp9mGIFBpbmcg2KfZhNin2YHYqtix2KfYttmKIgogfSwKIHsKICAiZSI6ICJEZWZhdWx0IEROUyBsb29rdXAgaG9zdCIsCiAgImEiOiAi2YXZiNmC2LkgRE5TINin2YTYp9mB2KrYsdin2LbZiiIKIH0sCiB7CiAgImUiOiAiUmV0ZW50aW9uIiwKICAiYSI6ICLZhdiv2Kkg2KfZhNin2K3YqtmB2KfYuCIKIH0sCiB7CiAgImUiOiAiRGVsZXRlIGxvZyBmaWxlcyBvbGRlciB0aGFuIChkYXlzLCAxLTM2NTApIiwKICAiYSI6ICLYrdiw2YEg2YXZhNmB2KfYqiDYp9mE2LPYrNmEINin2YTYo9mC2K/ZhSDZhdmGICjYo9mK2KfZhdiMIDEtMzY1MCkiCiB9LAogewogICJlIjogIkRlbGV0ZSByZXBvcnQgZmlsZXMgb2xkZXIgdGhhbiAoZGF5cywgMS0zNjUwKSIsCiAgImEiOiAi2K3YsNmBINmF2YTZgdin2Kog2KfZhNiq2YLYp9ix2YrYsSDYp9mE2KPZgtiv2YUg2YXZhiAo2KPZitin2YXYjCAxLTM2NTApIgogfSwKIHsKICAiZSI6ICJMYW5ndWFnZSIsCiAgImEiOiAi2KfZhNmE2LrYqSIKIH0sCiB7CiAgImUiOiAiTWVudXMsIHRpdGxlcyBhbmQgYnV0dG9ucy4gTWVzc2FnZXMgYW5kIHJlcG9ydHMgc3RheSBpbiBFbmdsaXNoLiIsCiAgImEiOiAi2KfZhNmC2YjYp9im2YUg2YjYp9mE2LnZhtin2YjZitmGINmI2KfZhNij2LLYsdin2LEuINin2YTYsdiz2KfYptmEINmI2KfZhNiq2YLYp9ix2YrYsSDYqtio2YLZiSDYqNin2YTYpdmG2KzZhNmK2LLZitipLiIKIH0sCiB7CiAgImUiOiAiVXBkYXRlcyIsCiAgImEiOiAi2KfZhNiq2K3Yr9mK2KvYp9iqIgogfSwKIHsKICAiZSI6ICJVcGRhdGUgZm9sZGVyIChhIHNoYXJlZCBmb2xkZXIgd2l0aCB2ZXJzaW9uLnR4dCBhbmQgdGhlIG5ldyBleGUpIiwKICAiYSI6ICLZhdis2YTYryDYp9mE2KrYrdiv2YrYqyAo2YXYrNmE2K8g2YXYtNiq2LHZgyDZgdmK2YcgdmVyc2lvbi50eHQg2YjYp9mE2YAgZXhlINin2YTYrNiv2YrYrykiCiB9LAogewogICJlIjogIkNoZWNrIGZvciB1cGRhdGVzIHdoZW4gdGhlIHByb2dyYW0gc3RhcnRzIiwKICAiYSI6ICLZgdit2LUg2KfZhNiq2K3Yr9mK2KvYp9iqINi52YbYryDYqti02LrZitmEINin2YTYqNix2YbYp9mF2KwiCiB9LAogewogICJlIjogIkNoZWNrIGZvciBVcGRhdGVzIiwKICAiYSI6ICLZgdit2LUg2KfZhNiq2K3Yr9mK2KvYp9iqIgogfSwKIHsKICAiZSI6ICJTYXZlIFNldHRpbmdzIiwKICAiYSI6ICLYrdmB2Lgg2KfZhNil2LnYr9in2K/Yp9iqIgogfSwKIHsKICAiZSI6ICJSZXN0b3JlIERlZmF1bHRzIiwKICAiYSI6ICLYp9iz2KrYudin2K/YqSDYp9mE2KfZgdiq2LHYp9i22YoiCiB9LAogewogICJlIjogIlN0b3JhZ2UiLAogICJhIjogItin2YTYqtiu2LLZitmGIgogfSwKIHsKICAiZSI6ICJPcGVuIERhdGEgRm9sZGVyIiwKICAiYSI6ICLZgdiq2K0g2YXYrNmE2K8g2KfZhNio2YrYp9mG2KfYqiIKIH0sCiB7CiAgImUiOiAiQWJvdXQiLAogICJhIjogItit2YjZhCDYp9mE2KjYsdmG2KfZhdisIgogfSwKIHsKICAiZSI6ICJBZGQgTG9jYWwgUHJvZ3JhbS4uLiIsCiAgImEiOiAi2KXYttin2YHYqSDYqNix2YbYp9mF2Kwg2YXYrdmE2YouLi4iCiB9LAogewogICJlIjogIlJlbW92ZSBMb2NhbCBQcm9ncmFtIiwKICAiYSI6ICLYrdiw2YEg2KjYsdmG2KfZhdisINmF2K3ZhNmKIgogfSwKIHsKICAiZSI6ICJNeSBQcm9ncmFtcyIsCiAgImEiOiAi2KjYsdin2YXYrNmKIgogfQpd'

function Start-ITHelpDeskApp {

    # ---- load XAML ----
    $XamlText = @'
<Window
    xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
    xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
    Title="IT Help Desk Pro"
    Height="780"
    Width="1250"
    MinHeight="650"
    MinWidth="1000"
    WindowStartupLocation="CenterScreen"
    Background="#171A21"
    Foreground="White"
    FontFamily="Segoe UI"
    FontSize="13">

    <Window.Resources>

        <!-- Flat button: hover / pressed / disabled states stay readable on the dark theme -->
        <Style TargetType="Button">
            <Setter Property="Background" Value="#1877C9"/>
            <Setter Property="Foreground" Value="White"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Padding" Value="14,0"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Grid>
                            <Border Background="{TemplateBinding Background}" CornerRadius="6"/>
                            <Border x:Name="hover" Background="White" Opacity="0" CornerRadius="6"/>
                            <ContentPresenter HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}"
                                              VerticalAlignment="Center"
                                              Margin="{TemplateBinding Padding}"
                                              RecognizesAccessKey="True"/>
                        </Grid>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="hover" Property="Opacity" Value="0.12"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="hover" Property="Opacity" Value="0.24"/>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter Property="Opacity" Value="0.4"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- Cards -->
        <Style x:Key="Card" TargetType="Border">
            <Setter Property="Background" Value="#222733"/>
            <Setter Property="CornerRadius" Value="10"/>
            <Setter Property="Padding" Value="18"/>
            <Setter Property="Margin" Value="0,0,0,15"/>
        </Style>

        <Style x:Key="Tile" TargetType="Border">
            <Setter Property="Background" Value="#222733"/>
            <Setter Property="CornerRadius" Value="10"/>
            <Setter Property="Padding" Value="18"/>
            <Setter Property="Margin" Value="5"/>
        </Style>

        <Style x:Key="TileLabel" TargetType="TextBlock">
            <Setter Property="Foreground" Value="#929BAA"/>
            <Setter Property="FontSize" Value="11"/>
        </Style>

        <Style x:Key="TileValue" TargetType="TextBlock">
            <Setter Property="FontSize" Value="16"/>
            <Setter Property="FontWeight" Value="Bold"/>
            <Setter Property="Margin" Value="0,8,0,0"/>
            <Setter Property="TextTrimming" Value="CharacterEllipsis"/>
        </Style>

        <Style x:Key="CardTitle" TargetType="TextBlock">
            <Setter Property="FontSize" Value="17"/>
            <Setter Property="FontWeight" Value="Bold"/>
        </Style>

        <Style x:Key="Muted" TargetType="TextBlock">
            <Setter Property="Foreground" Value="#AAB4C2"/>
            <Setter Property="TextWrapping" Value="Wrap"/>
        </Style>

        <!-- Read-only output console -->
        <Style x:Key="OutputBox" TargetType="TextBox">
            <Setter Property="Background" Value="#171A21"/>
            <Setter Property="Foreground" Value="#D5DCE5"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="FontFamily" Value="Consolas"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="Padding" Value="12"/>
            <Setter Property="IsReadOnly" Value="True"/>
            <Setter Property="AcceptsReturn" Value="True"/>
            <Setter Property="TextWrapping" Value="NoWrap"/>
            <Setter Property="VerticalScrollBarVisibility" Value="Auto"/>
            <Setter Property="HorizontalScrollBarVisibility" Value="Auto"/>
        </Style>

        <!-- Editable single-line input -->
        <Style x:Key="InputBox" TargetType="TextBox">
            <Setter Property="Background" Value="#171A21"/>
            <Setter Property="Foreground" Value="White"/>
            <Setter Property="BorderBrush" Value="#414957"/>
            <Setter Property="Height" Value="36"/>
            <Setter Property="Padding" Value="9,6"/>
            <Setter Property="VerticalContentAlignment" Value="Center"/>
            <Setter Property="CaretBrush" Value="White"/>
        </Style>

        <!-- Data grids -->
        <Style TargetType="DataGrid">
            <Setter Property="Background" Value="#171A21"/>
            <Setter Property="Foreground" Value="#D5DCE5"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="GridLinesVisibility" Value="None"/>
            <Setter Property="HeadersVisibility" Value="Column"/>
            <Setter Property="RowBackground" Value="#171A21"/>
            <Setter Property="AlternatingRowBackground" Value="#1C2029"/>
            <Setter Property="AutoGenerateColumns" Value="False"/>
            <Setter Property="IsReadOnly" Value="True"/>
            <Setter Property="SelectionMode" Value="Single"/>
            <Setter Property="SelectionUnit" Value="FullRow"/>
            <Setter Property="CanUserAddRows" Value="False"/>
            <Setter Property="CanUserDeleteRows" Value="False"/>
            <Setter Property="CanUserResizeRows" Value="False"/>
            <Setter Property="RowHeaderWidth" Value="0"/>
        </Style>

        <Style TargetType="DataGridColumnHeader">
            <Setter Property="Background" Value="#2A3040"/>
            <Setter Property="Foreground" Value="#AAB4C2"/>
            <Setter Property="Padding" Value="10,8"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
        </Style>

        <Style TargetType="DataGridCell">
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Padding" Value="6,5"/>
            <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
            <Style.Triggers>
                <Trigger Property="IsSelected" Value="True">
                    <Setter Property="Background" Value="#1F5F9E"/>
                    <Setter Property="Foreground" Value="White"/>
                </Trigger>
            </Style.Triggers>
        </Style>

    </Window.Resources>

    <Grid>
        <Grid.ColumnDefinitions>
            <ColumnDefinition Width="225"/>
            <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>

        <!-- ====================================== -->
        <!-- SIDEBAR -->
        <!-- ====================================== -->

        <Border Grid.Column="0" Background="#202530">
            <DockPanel LastChildFill="True">

                <StackPanel DockPanel.Dock="Top" Margin="15,20,15,25">

                    <Image x:Name="imgLogo"
                           Height="150"
                           Width="150"
                           Stretch="Uniform"
                           HorizontalAlignment="Center"/>

                    <TextBlock Text="IT HELP DESK PRO"
                               FontSize="17"
                               FontWeight="Bold"
                               Margin="0,12,0,3"/>

                    <TextBlock Text="IT Support Toolkit"
                               FontSize="11"
                               Foreground="#929BAA"/>

                </StackPanel>

                <TextBlock x:Name="txtVersion"
                           DockPanel.Dock="Bottom"
                           Text="v9.8"
                           Foreground="#6B7686"
                           FontSize="11"
                           Margin="18,8,0,14"/>

                <ScrollViewer VerticalScrollBarVisibility="Auto">

                    <StackPanel>

                        <TextBlock Text="HELP DESK"
                                   Foreground="#7F8A9B"
                                   FontSize="11"
                                   Margin="18,12,0,6"/>

                        <Button x:Name="btnFixes" Content="Quick Fixes" Tag="Fixes"
                                Height="42" Margin="8,2" Background="Transparent" Foreground="#D5DCE5"
                                HorizontalContentAlignment="Left" Padding="15,0"/>

                        <Button x:Name="btnLog" Content="Service Log" Tag="Log"
                                Height="42" Margin="8,2" Background="Transparent" Foreground="#D5DCE5"
                                HorizontalContentAlignment="Left" Padding="15,0"/>

                        <Button x:Name="btnRemote" Content="Remote Computers" Tag="Remote"
                                Height="42" Margin="8,2" Background="Transparent" Foreground="#D5DCE5"
                                HorizontalContentAlignment="Left" Padding="15,0"/>

                        <TextBlock Text="OVERVIEW"
                                   Foreground="#7F8A9B"
                                   FontSize="11"
                                   Margin="18,0,0,6"/>

                        <Button x:Name="btnDashboard" Content="Dashboard" Tag="Dashboard"
                                Height="42" Margin="8,2" Background="#1877C9" Foreground="White"
                                HorizontalContentAlignment="Left" Padding="15,0" FontWeight="Bold"/>

                        <Button x:Name="btnNavDiagnostics" Content="System Diagnostics" Tag="Diagnostics"
                                Height="42" Margin="8,2" Background="Transparent" Foreground="#D5DCE5"
                                HorizontalContentAlignment="Left" Padding="15,0"/>

                        <TextBlock Text="TROUBLESHOOT"
                                   Foreground="#7F8A9B"
                                   FontSize="11"
                                   Margin="18,12,0,6"/>

                        <Button x:Name="btnNetwork" Content="Network Tools" Tag="Network"
                                Height="42" Margin="8,2" Background="Transparent" Foreground="#D5DCE5"
                                HorizontalContentAlignment="Left" Padding="15,0"/>

                        <Button x:Name="btnScanner" Content="Network Scanner" Tag="Scanner"
                                Height="42" Margin="8,2" Background="Transparent" Foreground="#D5DCE5"
                                HorizontalContentAlignment="Left" Padding="15,0"/>

                        <Button x:Name="btnPrinters" Content="Printer Management" Tag="Printers"
                                Height="42" Margin="8,2" Background="Transparent" Foreground="#D5DCE5"
                                HorizontalContentAlignment="Left" Padding="15,0"/>

                        <Button x:Name="btnHardware" Content="Hardware &amp; Drivers" Tag="Hardware"
                                Height="42" Margin="8,2" Background="Transparent" Foreground="#D5DCE5"
                                HorizontalContentAlignment="Left" Padding="15,0"/>

                        <Button x:Name="btnAD" Content="Accounts &amp; Active Directory" Tag="AD"
                                Height="42" Margin="8,2" Background="Transparent" Foreground="#D5DCE5"
                                HorizontalContentAlignment="Left" Padding="15,0"/>

                        <TextBlock Text="MAINTAIN &amp; PROTECT"
                                   Foreground="#7F8A9B"
                                   FontSize="11"
                                   Margin="18,12,0,6"/>

                        <Button x:Name="btnMaintenance" Content="Windows Maintenance" Tag="Maintenance"
                                Height="42" Margin="8,2" Background="Transparent" Foreground="#D5DCE5"
                                HorizontalContentAlignment="Left" Padding="15,0"/>

                        <Button x:Name="btnSecurity" Content="Security &amp; Firewall" Tag="Security"
                                Height="42" Margin="8,2" Background="Transparent" Foreground="#D5DCE5"
                                HorizontalContentAlignment="Left" Padding="15,0"/>

                        <TextBlock Text="CUSTOMIZE &amp; INSTALL"
                                   Foreground="#7F8A9B"
                                   FontSize="11"
                                   Margin="18,12,0,6"/>

                        <Button x:Name="btnTweaks" Content="Windows Tweaks" Tag="Tweaks"
                                Height="42" Margin="8,2" Background="Transparent" Foreground="#D5DCE5"
                                HorizontalContentAlignment="Left" Padding="15,0"/>

                        <Button x:Name="btnOptimizer" Content="Windows Optimizer" Tag="Optimizer"
                                Height="42" Margin="8,2" Background="Transparent" Foreground="#D5DCE5"
                                HorizontalContentAlignment="Left" Padding="15,0"/>

                        <Button x:Name="btnPrograms" Content="Install Programs" Tag="Programs"
                                Height="42" Margin="8,2" Background="Transparent" Foreground="#D5DCE5"
                                HorizontalContentAlignment="Left" Padding="15,0"/>

                        <Button x:Name="btnCommands" Content="Custom Commands" Tag="Commands"
                                Height="42" Margin="8,2" Background="Transparent" Foreground="#D5DCE5"
                                HorizontalContentAlignment="Left" Padding="15,0"/>

                        <TextBlock Text="SYSTEM"
                                   Foreground="#7F8A9B"
                                   FontSize="11"
                                   Margin="18,12,0,6"/>

                        <Button x:Name="btnReports" Content="Reports &amp; Logs" Tag="Reports"
                                Height="42" Margin="8,2" Background="Transparent" Foreground="#D5DCE5"
                                HorizontalContentAlignment="Left" Padding="15,0"/>

                        <Button x:Name="btnSettings" Content="Settings" Tag="Settings"
                                Height="42" Margin="8,2" Background="Transparent" Foreground="#D5DCE5"
                                HorizontalContentAlignment="Left" Padding="15,0"/>

                    </StackPanel>

                </ScrollViewer>

            </DockPanel>
        </Border>

        <!-- ====================================== -->
        <!-- MAIN CONTENT AREA -->
        <!-- ====================================== -->

        <Grid Grid.Column="1" Margin="25,25,25,12">

            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
                <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>

            <!-- HEADER -->

            <StackPanel Grid.Row="0" Margin="0,0,0,18">
                <TextBlock x:Name="txtPageTitle" Text="Dashboard" FontSize="27" FontWeight="Bold"/>
                <TextBlock Text="IT Support &amp; Maintenance Center" Foreground="#929BAA" Margin="0,5,0,0"/>
            </StackPanel>

            <!-- NOT-ELEVATED BANNER -->

            <Border x:Name="bannerAdmin" Grid.Row="1" Background="#4A3512" CornerRadius="8"
                    Padding="14,10" Margin="0,0,0,15" Visibility="Collapsed">
                <DockPanel>
                    <Button x:Name="btnElevate" Content="Restart as Administrator" DockPanel.Dock="Right"
                            Height="32" Background="#B7791F" Margin="12,0,0,0"/>
                    <TextBlock Foreground="#F6D58E" VerticalAlignment="Center" TextWrapping="Wrap"
                               Text="Limited mode: maintenance, firewall, printer-spooler and account actions need Administrator rights. Read-only tools still work."/>
                </DockPanel>
            </Border>

            <!-- ================================== -->
            <!-- APPLICATION PAGES -->
            <!-- ================================== -->

            <Grid Grid.Row="2">

                <!-- ================================== -->
                <!-- DASHBOARD -->
                <!-- ================================== -->

                <ScrollViewer x:Name="pageDashboard" VerticalScrollBarVisibility="Auto">
                    <StackPanel>

                        <TextBlock Text="Welcome to IT Help Desk Pro" FontSize="22" FontWeight="Bold" Margin="0,0,0,8"/>
                        <TextBlock Text="Your centralized IT support and maintenance workspace."
                                   Foreground="#929BAA" Margin="0,0,0,18"/>

                        <UniformGrid Columns="3" Margin="0,0,0,10">

                            <Border Style="{StaticResource Tile}">
                                <StackPanel>
                                    <TextBlock Text="COMPUTER" Style="{StaticResource TileLabel}"/>
                                    <TextBlock x:Name="txtComputer" Text="Not scanned" Style="{StaticResource TileValue}"/>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Tile}">
                                <StackPanel>
                                    <TextBlock Text="WINDOWS" Style="{StaticResource TileLabel}"/>
                                    <TextBlock x:Name="txtWindows" Text="Not scanned" Style="{StaticResource TileValue}"/>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Tile}">
                                <StackPanel>
                                    <TextBlock Text="INSTALLED RAM" Style="{StaticResource TileLabel}"/>
                                    <TextBlock x:Name="txtRAM" Text="Not scanned" Style="{StaticResource TileValue}"/>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Tile}">
                                <StackPanel>
                                    <TextBlock Text="SERIAL NUMBER" Style="{StaticResource TileLabel}"/>
                                    <TextBlock x:Name="txtSerial" Text="Not scanned" Style="{StaticResource TileValue}"/>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Tile}">
                                <StackPanel>
                                    <TextBlock Text="PROCESSOR" Style="{StaticResource TileLabel}"/>
                                    <TextBlock x:Name="txtCPU" Text="Not scanned" Style="{StaticResource TileValue}"/>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Tile}">
                                <StackPanel>
                                    <TextBlock Text="UPTIME" Style="{StaticResource TileLabel}"/>
                                    <TextBlock x:Name="txtUptime" Text="Not scanned" Style="{StaticResource TileValue}"/>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Tile}">
                                <StackPanel>
                                    <TextBlock Text="SYSTEM DRIVE" Style="{StaticResource TileLabel}"/>
                                    <TextBlock x:Name="txtDiskC" Text="Not scanned" Style="{StaticResource TileValue}"/>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Tile}">
                                <StackPanel>
                                    <TextBlock Text="IPv4 ADDRESS" Style="{StaticResource TileLabel}"/>
                                    <TextBlock x:Name="txtIP" Text="Not scanned" Style="{StaticResource TileValue}"/>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Tile}">
                                <StackPanel>
                                    <TextBlock Text="PRIVILEGES" Style="{StaticResource TileLabel}"/>
                                    <TextBlock x:Name="txtPrivilege" Text="-" Style="{StaticResource TileValue}"/>
                                </StackPanel>
                            </Border>

                        </UniformGrid>

                        <Border Style="{StaticResource Card}" Margin="5,5,5,15" Padding="22">
                            <StackPanel>
                                <TextBlock Text="System Overview" FontSize="19" FontWeight="Bold"/>
                                <TextBlock Text="Run a diagnostic scan to collect system, hardware, disk, network and health-finding information. The scan runs in the background."
                                           Style="{StaticResource Muted}" Margin="0,10,0,15"/>
                                <StackPanel Orientation="Horizontal">
                                    <Button x:Name="btnRunDashboardDiagnostics" Content="Run System Diagnostics"
                                            Width="210" Height="40" FontWeight="Bold" Margin="0,0,10,0"/>
                                    <Button x:Name="btnRefreshDashboard" Content="Refresh Summary"
                                            Width="150" Height="40" Background="#414957"/>
                                </StackPanel>
                            </StackPanel>
                        </Border>

                    </StackPanel>
                </ScrollViewer>

                <!-- ================================== -->
                <!-- SYSTEM DIAGNOSTICS -->
                <!-- ================================== -->

                <ScrollViewer x:Name="pageDiagnostics" Visibility="Collapsed" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <Grid>

                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                    </Grid.RowDefinitions>

                    <DockPanel Margin="0,0,0,15">
                        <TextBlock Text="System Diagnostics" FontSize="20" FontWeight="Bold" VerticalAlignment="Center"/>
                        <StackPanel Orientation="Horizontal" DockPanel.Dock="Right" HorizontalAlignment="Right">
                            <Button x:Name="btnDiagFolder" Content="Reports Folder" Width="120" Height="38"
                                    Background="#414957" Margin="0,0,8,0"/>
                            <Button x:Name="btnCopyDiagnostics" Content="Copy" Width="80" Height="38"
                                    Background="#414957" Margin="0,0,8,0"/>
                            <Button x:Name="btnDiagnostics" Content="Run Diagnostics" Width="160" Height="38" FontWeight="Bold"/>
                        </StackPanel>
                    </DockPanel>

                    <TextBox x:Name="txtDiagnostics" Grid.Row="1" Height="300" Style="{StaticResource OutputBox}"
                             Text="Diagnostics results will appear here..."/>

                </Grid>
                </ScrollViewer>

                <!-- ================================== -->
                <!-- QUICK FIXES -->
                <!-- ================================== -->

                <ScrollViewer x:Name="pageFixes" Visibility="Collapsed" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <Grid>

                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                    </Grid.RowDefinitions>

                    <StackPanel Grid.Row="0" Margin="0,0,0,12">
                        <TextBlock Text="Quick Fixes" FontSize="20" FontWeight="Bold" Margin="0,0,0,4"/>
                        <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,12"
                                   Text="Pick the problem the user reports and press Run Fix. Each fix runs the usual troubleshooting steps for you and shows what it found."/>

                        <Border Style="{StaticResource Card}" Margin="0,0,0,8" Padding="0">
                            <DataGrid x:Name="dgFixes" Height="270" SelectionMode="Single">
                                <DataGrid.Columns>
                                    <DataGridTextColumn Header="Problem" Binding="{Binding Name}" Width="2*"/>
                                    <DataGridTemplateColumn Header="What the fix does" Width="4*">
                                        <DataGridTemplateColumn.CellTemplate>
                                            <DataTemplate>
                                                <TextBlock Text="{Binding Desc}" TextWrapping="Wrap" VerticalAlignment="Center" Margin="2,2"/>
                                            </DataTemplate>
                                        </DataGridTemplateColumn.CellTemplate>
                                    </DataGridTemplateColumn>
                                </DataGrid.Columns>
                            </DataGrid>
                        </Border>

                        <WrapPanel>
                            <Button x:Name="btnFixRun" Content="Run Fix" Height="34" Width="130" Margin="0,0,8,0" FontWeight="Bold" Background="#1F8A4C"/>
                            <Button x:Name="btnFixLog" Content="Add Result to Service Log" Height="34" Margin="0,0,8,0" Padding="14,0" Background="#414957"/>
                            <Button x:Name="btnFixClear" Content="Clear Output" Height="34" Margin="0,0,8,0" Padding="14,0" Background="#414957"/>
                        </WrapPanel>
                    </StackPanel>

                    <Border Grid.Row="1" Height="300" Style="{StaticResource Card}" Margin="0" Padding="0">
                        <TextBox x:Name="txtFixOutput" Style="{StaticResource OutputBox}" Text="Fix results will appear here..."/>
                    </Border>

                </Grid>
                </ScrollViewer>

                <!-- ================================== -->
                <!-- SERVICE LOG -->
                <!-- ================================== -->

                <ScrollViewer x:Name="pageLog" Visibility="Collapsed" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <StackPanel>

                    <TextBlock Text="Service Log" FontSize="20" FontWeight="Bold" Margin="0,0,0,4"/>
                    <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,12"
                               Text="Record every job: who, which device, what the problem was and what you did. The log is saved next to the program and can be exported to CSV. Device report builds a printable health report for the client."/>

                    <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                        <StackPanel>
                            <Grid Margin="0,0,0,8">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="*"/>
                                </Grid.ColumnDefinitions>
                                <StackPanel Grid.Column="0" Margin="0,0,8,0">
                                    <TextBlock Text="Client / user" Style="{StaticResource CardTitle}"/>
                                    <TextBox x:Name="txtLogClient" Style="{StaticResource InputBox}"/>
                                </StackPanel>
                                <StackPanel Grid.Column="1" Margin="0,0,8,0">
                                    <TextBlock Text="Device" Style="{StaticResource CardTitle}"/>
                                    <TextBox x:Name="txtLogDevice" Style="{StaticResource InputBox}"/>
                                </StackPanel>
                                <StackPanel Grid.Column="2">
                                    <TextBlock Text="Technician" Style="{StaticResource CardTitle}"/>
                                    <TextBox x:Name="txtLogTech" Style="{StaticResource InputBox}"/>
                                </StackPanel>
                            </Grid>

                            <TextBlock Text="Issue (what the user reported)" Style="{StaticResource CardTitle}"/>
                            <TextBox x:Name="txtLogIssue" Style="{StaticResource InputBox}" Margin="0,0,0,8"/>

                            <TextBlock Text="Action taken" Style="{StaticResource CardTitle}"/>
                            <TextBox x:Name="txtLogAction" Style="{StaticResource InputBox}" Height="64" AcceptsReturn="True" TextWrapping="Wrap"
                                     VerticalScrollBarVisibility="Auto" Margin="0,0,0,8"/>

                            <WrapPanel Margin="0,0,0,8">
                                <TextBlock Text="Status:" VerticalAlignment="Center" Margin="0,0,12,0" Foreground="#D5DCE5"/>
                                <RadioButton x:Name="rbLogDone" Content="Done" GroupName="LogStatus" IsChecked="True" VerticalAlignment="Center" Margin="0,0,16,0"/>
                                <RadioButton x:Name="rbLogPending" Content="Pending" GroupName="LogStatus" VerticalAlignment="Center" Margin="0,0,16,0"/>
                                <RadioButton x:Name="rbLogEscalated" Content="Escalated" GroupName="LogStatus" VerticalAlignment="Center" Margin="0,0,16,0"/>
                            </WrapPanel>

                            <WrapPanel>
                                <Button x:Name="btnLogAdd" Content="Add Entry" Height="32" Padding="16,0" Margin="0,0,8,6" FontWeight="Bold"/>
                                <Button x:Name="btnLogUpdate" Content="Update Selected" Height="32" Padding="14,0" Margin="0,0,8,6" Background="#414957"/>
                                <Button x:Name="btnLogClearForm" Content="Clear Form" Height="32" Padding="14,0" Margin="0,0,8,6" Background="#414957"/>
                                <Button x:Name="btnLogReport" Content="Device Health Report" Height="32" Padding="14,0" Margin="0,0,8,6" Background="#1F8A4C"/>
                            </WrapPanel>
                        </StackPanel>
                    </Border>

                    <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                        <StackPanel>
                            <DockPanel Margin="0,0,0,8">
                                <TextBlock Text="Search:" VerticalAlignment="Center" Margin="0,0,8,0" Foreground="#D5DCE5"/>
                                <TextBox x:Name="txtLogSearch" Style="{StaticResource InputBox}"/>
                            </DockPanel>
                            <DataGrid x:Name="dgLog" Height="260" SelectionMode="Single">
                                <DataGrid.Columns>
                                    <DataGridTextColumn Header="Date" Binding="{Binding Date}" Width="125"/>
                                    <DataGridTextColumn Header="Client" Binding="{Binding Client}" Width="*"/>
                                    <DataGridTextColumn Header="Device" Binding="{Binding Device}" Width="*"/>
                                    <DataGridTextColumn Header="Issue" Binding="{Binding Issue}" Width="2*"/>
                                    <DataGridTextColumn Header="Action" Binding="{Binding Action}" Width="2*"/>
                                    <DataGridTextColumn Header="Status" Binding="{Binding Status}" Width="85"/>
                                    <DataGridTextColumn Header="Tech" Binding="{Binding Tech}" Width="*"/>
                                </DataGrid.Columns>
                            </DataGrid>
                            <WrapPanel Margin="0,8,0,0">
                                <Button x:Name="btnLogLoad" Content="Load Selected to Form" Height="32" Padding="14,0" Margin="0,0,8,0" Background="#414957"/>
                                <Button x:Name="btnLogDelete" Content="Delete Selected" Height="32" Padding="14,0" Margin="0,0,8,0" Background="#B83232"/>
                                <Button x:Name="btnLogExport" Content="Export to CSV" Height="32" Padding="14,0" Margin="0,0,8,0" Background="#414957"/>
                            </WrapPanel>
                        </StackPanel>
                    </Border>

                    <Border Height="130" Style="{StaticResource Card}" Margin="0,0,0,12" Padding="0">
                        <TextBox x:Name="txtLogOutput" Style="{StaticResource OutputBox}" Text="Report and export results will appear here..."/>
                    </Border>

                </StackPanel>
                </ScrollViewer>

                <!-- ================================== -->
                <!-- NETWORK SCANNER -->
                <!-- ================================== -->

                <ScrollViewer x:Name="pageScanner" Visibility="Collapsed" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <StackPanel>

                    <TextBlock Text="Network Scanner" FontSize="20" FontWeight="Bold" Margin="0,0,0,4"/>
                    <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,12"
                               Text="Find the devices on the local network, check whether ports are open on a device (printers, servers, remote desktop) and measure the internet speed."/>

                    <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                        <StackPanel>
                            <TextBlock Text="Scan the local network" Style="{StaticResource CardTitle}"/>
                            <TextBlock Style="{StaticResource Muted}" Text="Network range (the first three numbers of the IP address; the range is filled in automatically)." Margin="0,0,0,6"/>
                            <WrapPanel>
                                <TextBox x:Name="txtScanRange" Style="{StaticResource InputBox}" Width="200" Height="32" Margin="0,0,10,6"/>
                                <Button x:Name="btnScanRun" Content="Scan Network" Height="32" Padding="16,0" Margin="0,0,8,6" FontWeight="Bold"/>
                            </WrapPanel>
                        </StackPanel>
                    </Border>

                    <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                        <StackPanel>
                            <TextBlock Text="Port check" Style="{StaticResource CardTitle}"/>
                            <TextBlock Style="{StaticResource Muted}" Text="Host name or IP, and the ports to test separated by commas (80 web, 445 file sharing, 3389 remote desktop, 9100 network printer)." TextWrapping="Wrap" Margin="0,0,0,6"/>
                            <WrapPanel>
                                <TextBlock Text="Host:" VerticalAlignment="Center" Margin="0,0,6,6" Foreground="#D5DCE5"/>
                                <TextBox x:Name="txtPortHost" Style="{StaticResource InputBox}" Width="200" Height="32" Margin="0,0,12,6"/>
                                <TextBlock Text="Ports:" VerticalAlignment="Center" Margin="0,0,6,6" Foreground="#D5DCE5"/>
                                <TextBox x:Name="txtPortList" Style="{StaticResource InputBox}" Width="240" Height="32" Margin="0,0,12,6" Text="22,80,443,445,3389,9100"/>
                                <Button x:Name="btnPortCheck" Content="Check Ports" Height="32" Padding="16,0" Margin="0,0,8,6"/>
                            </WrapPanel>
                        </StackPanel>
                    </Border>

                    <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                        <StackPanel>
                            <TextBlock Text="Internet speed" Style="{StaticResource CardTitle}"/>
                            <TextBlock Style="{StaticResource Muted}" Text="Measures the latency and the download speed (downloads a 25 MB test file)." Margin="0,0,0,6"/>
                            <Button x:Name="btnSpeedTest" Content="Run Speed Test" Height="32" Padding="16,0" HorizontalAlignment="Left" Margin="0,0,0,2"/>
                        </StackPanel>
                    </Border>

                    <Border Height="330" Style="{StaticResource Card}" Margin="0,0,0,12">
                        <DockPanel>
                            <DockPanel DockPanel.Dock="Top" Margin="0,0,0,10">
                                <TextBlock Text="Results" Style="{StaticResource CardTitle}" VerticalAlignment="Center"/>
                                <Button x:Name="btnScanClear" Content="Clear" Width="75" Height="30" DockPanel.Dock="Right" HorizontalAlignment="Right" Background="#414957"/>
                            </DockPanel>
                            <TextBox x:Name="txtScanOutput" Style="{StaticResource OutputBox}" Text="Scan results will appear here..."/>
                        </DockPanel>
                    </Border>

                </StackPanel>
                </ScrollViewer>

                <!-- ================================== -->
                <!-- HARDWARE AND DRIVERS -->
                <!-- ================================== -->

                <ScrollViewer x:Name="pageHardware" Visibility="Collapsed" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <StackPanel>

                    <TextBlock Text="Hardware &amp; Drivers" FontSize="20" FontWeight="Bold" Margin="0,0,0,4"/>
                    <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,12"
                               Text="Find devices with driver problems, back up the drivers before a Windows reinstall, check the battery, list the installed programs and read the latest system errors."/>

                    <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                        <StackPanel>
                            <TextBlock Text="Drivers" Style="{StaticResource CardTitle}"/>
                            <TextBlock Style="{StaticResource Muted}" Text="Problem devices lists what Device Manager marks with a yellow warning. Driver backup exports every driver to the Backups folder so it can be restored after reinstalling Windows." TextWrapping="Wrap" Margin="0,0,0,8"/>
                            <WrapPanel>
                                <Button x:Name="btnHwProblems" Content="Find Problem Devices" Height="32" Padding="14,0" Margin="0,0,8,6"/>
                                <Button x:Name="btnHwDriverBackup" Content="Back Up All Drivers" Height="32" Padding="14,0" Margin="0,0,8,6" Background="#1F8A4C"/>
                                <Button x:Name="btnHwBackupFolder" Content="Open Backups Folder" Height="32" Padding="14,0" Margin="0,0,8,6" Background="#414957"/>
                            </WrapPanel>
                        </StackPanel>
                    </Border>

                    <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                        <StackPanel>
                            <TextBlock Text="Reports" Style="{StaticResource CardTitle}"/>
                            <WrapPanel Margin="0,6,0,0">
                                <Button x:Name="btnHwBattery" Content="Battery Report" Height="32" Padding="14,0" Margin="0,0,8,6"/>
                                <Button x:Name="btnHwSoftware" Content="Installed Programs (CSV)" Height="32" Padding="14,0" Margin="0,0,8,6"/>
                                <Button x:Name="btnHwErrors" Content="Recent System Errors" Height="32" Padding="14,0" Margin="0,0,8,6"/>
                            </WrapPanel>
                        </StackPanel>
                    </Border>

                    <Border Height="360" Style="{StaticResource Card}" Margin="0,0,0,12">
                        <DockPanel>
                            <DockPanel DockPanel.Dock="Top" Margin="0,0,0,10">
                                <TextBlock Text="Results" Style="{StaticResource CardTitle}" VerticalAlignment="Center"/>
                                <Button x:Name="btnHwClear" Content="Clear" Width="75" Height="30" DockPanel.Dock="Right" HorizontalAlignment="Right" Background="#414957"/>
                            </DockPanel>
                            <TextBox x:Name="txtHwOutput" Style="{StaticResource OutputBox}" Text="Results will appear here..."/>
                        </DockPanel>
                    </Border>

                </StackPanel>
                </ScrollViewer>

                <!-- ================================== -->
                <!-- REMOTE COMPUTERS -->
                <!-- ================================== -->

                <ScrollViewer x:Name="pageRemote" Visibility="Collapsed" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <StackPanel>

                    <TextBlock Text="Remote Computers" FontSize="20" FontWeight="Bold" Margin="0,0,0,4"/>
                    <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,12"
                               Text="Check and manage another PC on the network. Remote actions use your Windows account, so it must be an administrator on the remote PC. PowerShell actions need WinRM enabled on that PC."/>

                    <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                        <StackPanel>
                            <TextBlock Text="Computer" Style="{StaticResource CardTitle}"/>
                            <WrapPanel>
                                <TextBox x:Name="txtRemoteHost" Style="{StaticResource InputBox}" Width="260" Height="32" Margin="0,0,10,6"/>
                                <Button x:Name="btnRemoteTest" Content="Test Connection" Height="32" Padding="14,0" Margin="0,0,8,6" FontWeight="Bold"/>
                                <Button x:Name="btnRemoteInfo" Content="System Info" Height="32" Padding="14,0" Margin="0,0,8,6"/>
                                <Button x:Name="btnRemoteUsers" Content="Signed-in Users" Height="32" Padding="14,0" Margin="0,0,8,6"/>
                                <Button x:Name="btnRemoteGpupdate" Content="Update Group Policy" Height="32" Padding="14,0" Margin="0,0,8,6"/>
                            </WrapPanel>
                        </StackPanel>
                    </Border>

                    <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                        <StackPanel>
                            <TextBlock Text="Open" Style="{StaticResource CardTitle}"/>
                            <WrapPanel>
                                <Button x:Name="btnRemoteRdp" Content="Remote Desktop" Height="32" Padding="14,0" Margin="0,0,8,6" Background="#414957"/>
                                <Button x:Name="btnRemoteAssist" Content="Remote Assistance" Height="32" Padding="14,0" Margin="0,0,8,6" Background="#414957"/>
                                <Button x:Name="btnRemoteShare" Content="Open C$ Share" Height="32" Padding="14,0" Margin="0,0,8,6" Background="#414957"/>
                            </WrapPanel>
                        </StackPanel>
                    </Border>

                    <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                        <StackPanel>
                            <TextBlock Text="Power" Style="{StaticResource CardTitle}"/>
                            <TextBlock Style="{StaticResource Muted}" Text="Restart and shutdown start a 30 second countdown, so the user sees a warning. You can cancel it." Margin="0,0,0,6"/>
                            <WrapPanel>
                                <Button x:Name="btnRemoteRestart" Content="Restart" Height="32" Padding="14,0" Margin="0,0,8,6" Background="#B7791F"/>
                                <Button x:Name="btnRemoteShutdown" Content="Shut Down" Height="32" Padding="14,0" Margin="0,0,8,6" Background="#B83232"/>
                                <Button x:Name="btnRemoteAbort" Content="Cancel Shutdown" Height="32" Padding="14,0" Margin="0,0,8,6" Background="#414957"/>
                            </WrapPanel>
                        </StackPanel>
                    </Border>

                    <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                        <StackPanel>
                            <TextBlock Text="Run a PowerShell command on the remote PC" Style="{StaticResource CardTitle}"/>
                            <TextBox x:Name="txtRemoteCode" Style="{StaticResource InputBox}" Height="80" AcceptsReturn="True" TextWrapping="NoWrap" FontFamily="Consolas"
                                     VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto" Margin="0,0,0,8"/>
                            <WrapPanel>
                                <Button x:Name="btnRemoteCommand" Content="Run Command" Height="32" Padding="14,0" Margin="0,0,8,6"/>
                            </WrapPanel>
                        </StackPanel>
                    </Border>

                    <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                        <StackPanel>
                            <TextBlock Text="Remoting setup" Style="{StaticResource CardTitle}"/>
                            <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,6"
                                       Text="Enable remoting turns on WinRM on THIS PC (run it on the PC you want to manage). Add to TrustedHosts is needed when the remote PC is not in the same domain."/>
                            <WrapPanel>
                                <Button x:Name="btnRemoteEnable" Content="Enable Remoting on This PC" Height="32" Padding="14,0" Margin="0,0,8,6" Background="#414957"/>
                                <Button x:Name="btnRemoteTrust" Content="Add Computer to TrustedHosts" Height="32" Padding="14,0" Margin="0,0,8,6" Background="#414957"/>
                            </WrapPanel>
                        </StackPanel>
                    </Border>

                    <Border Height="300" Style="{StaticResource Card}" Margin="0,0,0,12">
                        <DockPanel>
                            <DockPanel DockPanel.Dock="Top" Margin="0,0,0,10">
                                <TextBlock Text="Results" Style="{StaticResource CardTitle}" VerticalAlignment="Center"/>
                                <Button x:Name="btnRemoteClear" Content="Clear" Width="75" Height="30" DockPanel.Dock="Right" HorizontalAlignment="Right" Background="#414957"/>
                            </DockPanel>
                            <TextBox x:Name="txtRemoteOutput" Style="{StaticResource OutputBox}" Text="Results will appear here..."/>
                        </DockPanel>
                    </Border>

                </StackPanel>
                </ScrollViewer>

                <!-- ================================== -->
                <!-- NETWORK TOOLS -->
                <!-- ================================== -->

                <Grid x:Name="pageNetwork" Visibility="Collapsed">
                    <ScrollViewer VerticalScrollBarVisibility="Auto">
                        <StackPanel>

                            <TextBlock Text="Network Tools" FontSize="22" FontWeight="Bold" Margin="0,0,0,8"/>
                            <TextBlock Text="Network adapter information and connectivity troubleshooting."
                                       Foreground="#929BAA" Margin="0,0,0,18" TextWrapping="Wrap"/>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <DockPanel Margin="0,0,0,12">
                                        <TextBlock Text="Network Adapters" Style="{StaticResource CardTitle}" VerticalAlignment="Center"/>
                                        <Button x:Name="btnRefreshAdapters" Content="Refresh Adapters" Width="145" Height="34"
                                                DockPanel.Dock="Right" HorizontalAlignment="Right"/>
                                    </DockPanel>
                                    <TextBox x:Name="txtNetworkAdapters" Style="{StaticResource OutputBox}" MinHeight="110" MaxHeight="260"
                                             Text="Click Refresh Adapters to load network information."/>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <DockPanel Margin="0,0,0,8">
                                        <TextBlock Text="Connectivity Test" Style="{StaticResource CardTitle}" VerticalAlignment="Center"/>
                                        <Button x:Name="btnConnectivity" Content="Run Test" Width="115" Height="34"
                                                DockPanel.Dock="Right" HorizontalAlignment="Right"/>
                                    </DockPanel>
                                    <TextBlock Text="Checks step by step: default gateway, DNS resolution, then internet access." Style="{StaticResource Muted}"/>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="Ping Test" Style="{StaticResource CardTitle}" Margin="0,0,0,12"/>
                                    <TextBlock Text="Enter a hostname or IP address:" Style="{StaticResource Muted}" Margin="0,0,0,6"/>
                                    <DockPanel>
                                        <Button x:Name="btnPing" Content="Run Ping" Width="115" Height="36" DockPanel.Dock="Right"/>
                                        <TextBox x:Name="txtPingHost" Text="8.8.8.8" Style="{StaticResource InputBox}" Margin="0,0,10,0"/>
                                    </DockPanel>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="DNS Lookup" Style="{StaticResource CardTitle}" Margin="0,0,0,12"/>
                                    <TextBlock Text="Enter a hostname:" Style="{StaticResource Muted}" Margin="0,0,0,6"/>
                                    <DockPanel>
                                        <Button x:Name="btnDnsLookup" Content="Lookup DNS" Width="115" Height="36" DockPanel.Dock="Right"/>
                                        <TextBox x:Name="txtDnsHost" Text="google.com" Style="{StaticResource InputBox}" Margin="0,0,10,0"/>
                                    </DockPanel>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="DNS Settings" Style="{StaticResource CardTitle}" Margin="0,0,0,8"/>
                                    <TextBlock Text="Change the DNS servers of all connected physical adapters, or clear the local resolver cache. Requires Administrator."
                                               Style="{StaticResource Muted}" Margin="0,0,0,12"/>
                                    <WrapPanel>
                                        <Button x:Name="btnDnsCloudflare" Content="Use Cloudflare (1.1.1.1)" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                        <Button x:Name="btnDnsGoogle" Content="Use Google (8.8.8.8)" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                        <Button x:Name="btnDnsAuto" Content="Automatic (DHCP)" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                        <Button x:Name="btnFlushDns" Content="Flush DNS Cache" Height="34" Margin="0,0,8,8" Background="#B7791F"/>
                                    </WrapPanel>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="DNS Providers" Style="{StaticResource CardTitle}" Margin="0,0,0,8"/>
                                    <TextBlock Text="Select a provider and press Apply. Applies to all connected physical adapters. Requires Administrator."
                                               Style="{StaticResource Muted}" Margin="0,0,0,10"/>
                                    <DataGrid x:Name="dgDnsProviders" Height="200" Margin="0,0,0,10">
                                        <DataGrid.Columns>
                                            <DataGridTextColumn Header="Provider" Binding="{Binding Name}" Width="2*"/>
                                            <DataGridTextColumn Header="Primary" Binding="{Binding Primary}" Width="*"/>
                                            <DataGridTextColumn Header="Secondary" Binding="{Binding Secondary}" Width="*"/>
                                        </DataGrid.Columns>
                                    </DataGrid>
                                    <Button x:Name="btnDnsApplyProvider" Content="Apply Selected Provider" Height="34" Width="190" HorizontalAlignment="Left" Background="#1F8A4C"/>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="Quick Network Commands" Style="{StaticResource CardTitle}" Margin="0,0,0,8"/>
                                    <TextBlock Text="Each command runs on its own and its result appears in the results box below."
                                               Style="{StaticResource Muted}" Margin="0,0,0,12"/>
                                    <WrapPanel>
                                        <Button x:Name="btnNetTracert" Content="tracert google.com" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                        <Button x:Name="btnNetPing4" Content="ping -4 google.com" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                        <Button x:Name="btnNetPing6" Content="ping -6 google.com" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                        <Button x:Name="btnNetTracert4" Content="tracert -4 google.com" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                        <Button x:Name="btnNetTracert6" Content="tracert -6 google.com" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                        <Button x:Name="btnNetTracert6Dns" Content="tracert -6 2001:4860:4860::8888" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                    </WrapPanel>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <DockPanel Margin="0,0,0,10">
                                        <TextBlock Text="Network Operation Results" Style="{StaticResource CardTitle}" VerticalAlignment="Center"/>
                                        <Button x:Name="btnClearNetworkOutput" Content="Clear" Width="75" Height="30"
                                                DockPanel.Dock="Right" HorizontalAlignment="Right" Background="#414957"/>
                                    </DockPanel>
                                    <TextBox x:Name="txtNetworkOutput" Style="{StaticResource OutputBox}" MinHeight="170" MaxHeight="300"
                                             Text="Network tool results will appear here..."/>
                                </StackPanel>
                            </Border>

                        </StackPanel>
                    </ScrollViewer>
                </Grid>

                <!-- ================================== -->
                <!-- WINDOWS MAINTENANCE -->
                <!-- ================================== -->

                <ScrollViewer x:Name="pageMaintenance" Visibility="Collapsed" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <Grid>

                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                    </Grid.RowDefinitions>

                    <ScrollViewer Grid.Row="0" VerticalScrollBarVisibility="Auto" MaxHeight="300">
                        <Border Style="{StaticResource Card}" Margin="0,0,0,12">
                            <StackPanel>

                                <DockPanel Margin="0,0,0,6">
                                    <TextBlock Text="Cleanup" Style="{StaticResource CardTitle}" VerticalAlignment="Center"/>
                                    <CheckBox x:Name="chkDryRun" Content="Preview only (do not delete anything)"
                                              DockPanel.Dock="Right" HorizontalAlignment="Right" VerticalAlignment="Center"/>
                                </DockPanel>
                                <WrapPanel Margin="0,0,0,8">
                                    <Button x:Name="btnCleanTemp" Content="Clean Temp Files" Height="34" Margin="0,0,8,8"/>
                                    <Button x:Name="btnEmptyRecycle" Content="Empty Recycle Bin" Height="34" Margin="0,0,8,8"/>
                                    <Button x:Name="btnCleanBrowser" Content="Clear Browser Cache" Height="34" Margin="0,0,8,8"/>
                                    <Button x:Name="btnCleanWU" Content="Clear Windows Update Cache" Height="34" Margin="0,0,8,8"/>
                                </WrapPanel>

                                <TextBlock Text="Repair" Style="{StaticResource CardTitle}" Margin="0,4,0,6"/>
                                <WrapPanel Margin="0,0,0,8">
                                    <Button x:Name="btnFullRepair" Content="Full Repair (DISM + SFC)" Height="34" Margin="0,0,8,8" FontWeight="Bold"/>
                                    <Button x:Name="btnDISM" Content="DISM RestoreHealth" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                    <Button x:Name="btnSFC" Content="SFC Scan" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                    <Button x:Name="btnResetWinsock" Content="Reset Winsock" Height="34" Margin="0,0,8,8" Background="#B7791F"/>
                                    <Button x:Name="btnResetTcp" Content="Reset TCP/IP" Height="34" Margin="0,0,8,8" Background="#B7791F"/>
                                    <Button x:Name="btnResetWU" Content="Reset Windows Update" Height="34" Margin="0,0,8,8" Background="#B7791F"/>
                                </WrapPanel>

                                <TextBlock Text="Information" Style="{StaticResource CardTitle}" Margin="0,4,0,6"/>
                                <WrapPanel>
                                    <Button x:Name="btnDiskReport" Content="Disk Space Report" Height="34" Margin="0,0,8,0" Background="#414957"/>
                                    <Button x:Name="btnStartupApps" Content="Startup Programs" Height="34" Margin="0,0,8,0" Background="#414957"/>
                                    <Button x:Name="btnRestorePoint" Content="Create Restore Point" Height="34" Margin="0,0,8,0" Background="#414957"/>
                                </WrapPanel>

                            </StackPanel>
                        </Border>
                    </ScrollViewer>

                    <Border Grid.Row="1" Height="300" Style="{StaticResource Card}" Margin="0">
                        <DockPanel>
                            <DockPanel DockPanel.Dock="Top" Margin="0,0,0,10">
                                <TextBlock Text="Maintenance Output" Style="{StaticResource CardTitle}" VerticalAlignment="Center"/>
                                <Button x:Name="btnClearMaint" Content="Clear" Width="75" Height="30"
                                        DockPanel.Dock="Right" HorizontalAlignment="Right" Background="#414957"/>
                            </DockPanel>
                            <TextBox x:Name="txtMaintOutput" Style="{StaticResource OutputBox}"
                                     Text="Maintenance results will appear here..."/>
                        </DockPanel>
                    </Border>

                </Grid>
                </ScrollViewer>

                <!-- ================================== -->
                <!-- SECURITY & FIREWALL -->
                <!-- ================================== -->

                <Grid x:Name="pageSecurity" Visibility="Collapsed">
                    <ScrollViewer VerticalScrollBarVisibility="Auto">
                        <StackPanel>

                            <TextBlock Text="Security &amp; Firewall" FontSize="22" FontWeight="Bold" Margin="0,0,0,8"/>
                            <TextBlock Text="Firewall status, Defender, security health check and per-application internet blocking."
                                       Foreground="#929BAA" Margin="0,0,0,18" TextWrapping="Wrap"/>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="Security Overview" Style="{StaticResource CardTitle}" Margin="0,0,0,10"/>
                                    <WrapPanel>
                                        <Button x:Name="btnSecurityCheck" Content="Run Security Check" Height="34" Margin="0,0,8,8" FontWeight="Bold"/>
                                        <Button x:Name="btnFwEnableAll" Content="Enable Firewall (all profiles)" Height="34" Margin="0,0,8,8" Background="#B7791F"/>
                                        <Button x:Name="btnDefenderUpdate" Content="Update Defender Signatures" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                        <Button x:Name="btnDefenderScan" Content="Defender Quick Scan" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                        <Button x:Name="btnCheckHosts" Content="Check Hosts File" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                    </WrapPanel>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="Block Applications from the Internet" Style="{StaticResource CardTitle}" Margin="0,0,0,8"/>
                                    <TextBlock Text="Creates inbound + outbound block rules for every .exe found under the selected folder. System folders are protected and refused."
                                               Style="{StaticResource Muted}" Margin="0,0,0,10"/>
                                    <DockPanel Margin="0,0,0,10">
                                        <Button x:Name="btnBrowseFolder" Content="Browse..." Width="100" Height="36" DockPanel.Dock="Right" Background="#414957"/>
                                        <TextBox x:Name="txtFwFolder" Style="{StaticResource InputBox}" IsReadOnly="True" Margin="0,0,10,0"/>
                                    </DockPanel>
                                    <WrapPanel>
                                        <Button x:Name="btnFwStatus" Content="Scan Folder Status" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                        <Button x:Name="btnFwBlock" Content="Block All EXE" Height="34" Margin="0,0,8,8" Background="#B83232"/>
                                        <Button x:Name="btnFwUnblock" Content="Unblock All EXE" Height="34" Margin="0,0,8,8" Background="#2E8B57"/>
                                        <Button x:Name="btnFwRules" Content="List All Block Rules" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                    </WrapPanel>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <DockPanel Margin="0,0,0,10">
                                        <TextBlock Text="Security Output" Style="{StaticResource CardTitle}" VerticalAlignment="Center"/>
                                        <Button x:Name="btnClearSecurity" Content="Clear" Width="75" Height="30"
                                                DockPanel.Dock="Right" HorizontalAlignment="Right" Background="#414957"/>
                                    </DockPanel>
                                    <TextBox x:Name="txtSecurityOutput" Style="{StaticResource OutputBox}" MinHeight="240" MaxHeight="400"
                                             Text="Security results will appear here..."/>
                                </StackPanel>
                            </Border>

                        </StackPanel>
                    </ScrollViewer>
                </Grid>

                <!-- ================================== -->
                <!-- PRINTER MANAGEMENT -->
                <!-- ================================== -->

                <Grid x:Name="pagePrinters" Visibility="Collapsed">
                    <ScrollViewer VerticalScrollBarVisibility="Auto">
                        <StackPanel>

                            <TextBlock Text="Printer Management" FontSize="22" FontWeight="Bold" Margin="0,0,0,8"/>
                            <TextBlock Text="Printer discovery, queue and spooler management."
                                       Foreground="#929BAA" Margin="0,0,0,18" TextWrapping="Wrap"/>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <WrapPanel Margin="0,0,0,10">
                                        <Button x:Name="btnPrinterRefresh" Content="Refresh Printers" Height="34" Margin="0,0,8,8"/>
                                        <Button x:Name="btnSetDefault" Content="Set as Default" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                        <Button x:Name="btnTestPage" Content="Print Test Page" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                        <Button x:Name="btnSpoolerRestart" Content="Restart Spooler" Height="34" Margin="0,0,8,8" Background="#B7791F"/>
                                        <Button x:Name="btnClearQueue" Content="Clear Print Queue" Height="34" Margin="0,0,8,8" Background="#B7791F"/>
                                        <Button x:Name="btnFix11b" Content="Fix Error 0x0000011b" Height="34" Margin="0,0,8,8" Background="#B7791F"/>
                                    </WrapPanel>
                                    <DataGrid x:Name="dgPrinters" Height="230" SelectionMode="Extended">
                                        <DataGrid.Columns>
                                            <DataGridTextColumn Header="Printer" Binding="{Binding Name}" Width="2*"/>
                                            <DataGridTextColumn Header="Driver" Binding="{Binding Driver}" Width="2*"/>
                                            <DataGridTextColumn Header="Port" Binding="{Binding Port}" Width="*"/>
                                            <DataGridTextColumn Header="Default" Binding="{Binding IsDefault}" Width="70"/>
                                            <DataGridTextColumn Header="Status" Binding="{Binding Status}" Width="*"/>
                                            <DataGridTextColumn Header="Jobs" Binding="{Binding Jobs}" Width="60"/>
                                        </DataGrid.Columns>
                                    </DataGrid>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="Backup &amp; Restore Printers" Style="{StaticResource CardTitle}" Margin="0,0,0,6"/>
                                    <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,10"
                                               Text="Select one or more printers in the list above (Ctrl / Shift to select several), then press Backup. The backup keeps the printer name, driver files, port / IP address and settings. Backups are stored in the Data folder next to the program (for example on your USB drive) so you can restore them on any other PC. Restoring needs Administrator."/>
                                    <WrapPanel Margin="0,0,0,8">
                                        <Button x:Name="btnPrnBackup" Content="Backup Selected Printers" Height="34" Margin="0,0,8,8"/>
                                        <Button x:Name="btnPrnFullBackup" Content="Full Backup (PrintBrm)" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                        <Button x:Name="btnPrnRestore" Content="Restore Selected Backup" Height="34" Margin="0,0,8,8" Background="#1F8A4C"/>
                                        <Button x:Name="btnPrnRestoreBrowse" Content="Restore From File..." Height="34" Margin="0,0,8,8" Background="#414957"/>
                                        <Button x:Name="btnPrnBackupFolder" Content="Open Backups Folder" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                        <Button x:Name="btnPrnBackupDelete" Content="Delete Backup" Height="34" Margin="0,0,8,8" Background="#B83232"/>
                                    </WrapPanel>
                                    <DataGrid x:Name="dgPrinterBackups" Height="150">
                                        <DataGrid.Columns>
                                            <DataGridTextColumn Header="Backup" Binding="{Binding Name}" Width="2*"/>
                                            <DataGridTextColumn Header="Type" Binding="{Binding Type}" Width="*"/>
                                            <DataGridTextColumn Header="Date" Binding="{Binding Date}" Width="*"/>
                                            <DataGridTextColumn Header="Details" Binding="{Binding Info}" Width="2*"/>
                                        </DataGrid.Columns>
                                    </DataGrid>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="Add a New Printer" Style="{StaticResource CardTitle}" Margin="0,0,0,6"/>
                                    <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,10"
                                               Text="Network printer (TCP/IP): enter the IP address, pick an installed driver from the list (or install a new one from its .inf file first), then press Add Printer. For USB printers use the Windows wizard button. Requires Administrator."/>
                                    <Grid Margin="0,0,0,8">
                                        <Grid.ColumnDefinitions>
                                            <ColumnDefinition Width="*"/>
                                            <ColumnDefinition Width="12"/>
                                            <ColumnDefinition Width="*"/>
                                        </Grid.ColumnDefinitions>
                                        <StackPanel Grid.Column="0">
                                            <TextBlock Text="Printer name (optional)" Style="{StaticResource Muted}" Margin="0,0,0,4"/>
                                            <TextBox x:Name="txtNewPrnName" Style="{StaticResource InputBox}"/>
                                        </StackPanel>
                                        <StackPanel Grid.Column="2">
                                            <TextBlock Text="IP address or host name" Style="{StaticResource Muted}" Margin="0,0,0,4"/>
                                            <TextBox x:Name="txtNewPrnIp" Style="{StaticResource InputBox}"/>
                                        </StackPanel>
                                    </Grid>
                                    <TextBlock Text="Installed drivers (select one)" Style="{StaticResource Muted}" Margin="0,0,0,4"/>
                                    <DataGrid x:Name="dgDrivers" Height="130" Margin="0,0,0,8">
                                        <DataGrid.Columns>
                                            <DataGridTextColumn Header="Driver" Binding="{Binding Name}" Width="3*"/>
                                            <DataGridTextColumn Header="Source" Binding="{Binding Source}" Width="*"/>
                                        </DataGrid.Columns>
                                    </DataGrid>
                                    <WrapPanel>
                                        <Button x:Name="btnPrnDrivers" Content="Refresh Drivers" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                        <Button x:Name="btnPrnInstallInf" Content="Install Driver From .inf..." Height="34" Margin="0,0,8,8" Background="#414957"/>
                                        <Button x:Name="btnPrnAdd" Content="Add Printer" Height="34" Margin="0,0,8,8" Background="#1F8A4C"/>
                                        <Button x:Name="btnPrnWizard" Content="Windows Add Printer Wizard" Height="34" Margin="0,0,8,8" Background="#414957"/>
                                    </WrapPanel>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <DockPanel Margin="0,0,0,10">
                                        <TextBlock Text="Printer Output" Style="{StaticResource CardTitle}" VerticalAlignment="Center"/>
                                        <Button x:Name="btnClearPrinter" Content="Clear" Width="75" Height="30"
                                                DockPanel.Dock="Right" HorizontalAlignment="Right" Background="#414957"/>
                                    </DockPanel>
                                    <TextBox x:Name="txtPrinterOutput" Style="{StaticResource OutputBox}" MinHeight="150" MaxHeight="260"
                                             Text="Printer results will appear here..."/>
                                </StackPanel>
                            </Border>

                        </StackPanel>
                    </ScrollViewer>
                </Grid>

                <!-- ================================== -->
                <!-- ACCOUNTS & ACTIVE DIRECTORY -->
                <!-- ================================== -->

                <Grid x:Name="pageAD" Visibility="Collapsed">
                    <ScrollViewer VerticalScrollBarVisibility="Auto">
                        <StackPanel>

                            <TextBlock Text="Accounts &amp; Active Directory" FontSize="22" FontWeight="Bold" Margin="0,0,0,8"/>
                            <TextBlock Text="Domain / workgroup status, Group Policy tools, directory user lookup and local account management."
                                       Foreground="#929BAA" Margin="0,0,0,18" TextWrapping="Wrap"/>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="Domain / Workgroup" Style="{StaticResource CardTitle}" Margin="0,0,0,10"/>
                                    <TextBox x:Name="txtDomainInfo" Style="{StaticResource OutputBox}" Height="150"
                                             Text="Click Refresh to load domain information."/>
                                    <WrapPanel Margin="0,12,0,0">
                                        <Button x:Name="btnDomainRefresh" Content="Refresh" Height="34" Margin="0,0,8,0"/>
                                        <Button x:Name="btnWhoami" Content="Current User &amp; Groups" Height="34" Margin="0,0,8,0" Background="#414957"/>
                                        <Button x:Name="btnGpUpdate" Content="GPUpdate /force" Height="34" Margin="0,0,8,0" Background="#414957"/>
                                        <Button x:Name="btnGpResult" Content="GPResult Summary" Height="34" Margin="0,0,8,0" Background="#414957"/>
                                        <Button x:Name="btnSecureChannel" Content="Test Secure Channel" Height="34" Margin="0,0,8,0" Background="#414957"/>
                                    </WrapPanel>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="Directory User Lookup (domain-joined PCs)" Style="{StaticResource CardTitle}" Margin="0,0,0,10"/>
                                    <DockPanel>
                                        <Button x:Name="btnAdLookup" Content="Lookup" Width="115" Height="36" DockPanel.Dock="Right"/>
                                        <TextBox x:Name="txtAdUser" Style="{StaticResource InputBox}" Margin="0,0,10,0"/>
                                    </DockPanel>
                                    <TextBlock Text="Enter a sAMAccountName. Read-only: shows enabled / locked state, password age and group count."
                                               Style="{StaticResource Muted}" Margin="0,8,0,0"/>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="Local Accounts" Style="{StaticResource CardTitle}" Margin="0,0,0,10"/>
                                    <WrapPanel Margin="0,0,0,10">
                                        <Button x:Name="btnUsersRefresh" Content="Refresh Users" Height="34" Margin="0,0,8,0"/>
                                        <Button x:Name="btnToggleUser" Content="Enable / Disable Selected" Height="34" Margin="0,0,8,0" Background="#B7791F"/>
                                        <Button x:Name="btnResetPassword" Content="Reset Password" Height="34" Margin="0,0,8,0" Background="#B7791F"/>
                                    </WrapPanel>
                                    <DataGrid x:Name="dgUsers" Height="200">
                                        <DataGrid.Columns>
                                            <DataGridTextColumn Header="User" Binding="{Binding Name}" Width="*"/>
                                            <DataGridTextColumn Header="Enabled" Binding="{Binding Enabled}" Width="80"/>
                                            <DataGridTextColumn Header="Last Logon" Binding="{Binding LastLogon}" Width="*"/>
                                            <DataGridTextColumn Header="Password Set" Binding="{Binding PasswordSet}" Width="*"/>
                                            <DataGridTextColumn Header="Description" Binding="{Binding Description}" Width="2*"/>
                                        </DataGrid.Columns>
                                    </DataGrid>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <DockPanel Margin="0,0,0,10">
                                        <TextBlock Text="Account Output" Style="{StaticResource CardTitle}" VerticalAlignment="Center"/>
                                        <Button x:Name="btnClearAd" Content="Clear" Width="75" Height="30"
                                                DockPanel.Dock="Right" HorizontalAlignment="Right" Background="#414957"/>
                                    </DockPanel>
                                    <TextBox x:Name="txtAdOutput" Style="{StaticResource OutputBox}" MinHeight="170" MaxHeight="300"
                                             Text="Results will appear here..."/>
                                </StackPanel>
                            </Border>

                        </StackPanel>
                    </ScrollViewer>
                </Grid>

                <!-- ================================== -->
                <!-- REPORTS AND LOGS -->
                <!-- ================================== -->

                <ScrollViewer x:Name="pageTweaks" Visibility="Collapsed" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <Grid>

                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                    </Grid.RowDefinitions>

                    <StackPanel Grid.Row="0" Margin="0,0,0,12">
                        <TextBlock Text="Windows Tweaks" FontSize="22" FontWeight="Bold" Margin="0,0,0,4"/>
                        <TextBlock Style="{StaticResource Muted}" Margin="0,0,0,10"
                                   Text="Quick fixes for common user requests. Each change asks for confirmation first."/>

                        <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Keyboard language switch (Alt + Shift)" Style="{StaticResource CardTitle}"/>
                                <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,8"
                                           Text="Maps the right Alt key to the left Alt key so Alt + Shift switches the language from either side of the keyboard and stops accidental layout changes. Takes effect after sign-out / restart."/>
                                <WrapPanel>
                                    <Button x:Name="btnKbApply" Content="Apply Fix" Height="32" Margin="0,0,8,0"/>
                                    <Button x:Name="btnKbRevert" Content="Revert to Default" Height="32" Background="#414957"/>
                                </WrapPanel>
                            </StackPanel>
                        </Border>

                        <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Windows edition: switch to Pro" Style="{StaticResource CardTitle}"/>
                                <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,8"
                                           Text="Upgrades Windows 10/11 Home to Pro using Microsoft's generic Pro edition key. This changes the edition only: it does NOT activate Windows. Activation needs your own valid license. A restart is required."/>
                                <WrapPanel>
                                    <Button x:Name="btnEditionInfo" Content="Show Current Edition" Height="32" Margin="0,0,8,0" Background="#414957"/>
                                    <Button x:Name="btnEditionPro" Content="Switch to Pro" Height="32"/>
                                </WrapPanel>
                            </StackPanel>
                        </Border>

                        <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Office: fix update-channel policy blocking install" Style="{StaticResource CardTitle}"/>
                                <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,8"
                                           Text="Removes the Office 16.0 update-channel policy keys (machine and current user) that make Office disappear and Microsoft 365 install in its place or fail to install. Restart Windows, then run Office setup again."/>
                                <WrapPanel>
                                    <Button x:Name="btnOfficeChannel" Content="Fix Office Update Channel" Height="32"/>
                                </WrapPanel>
                            </StackPanel>
                        </Border>

                        <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Outlook: set OST / PST size limit" Style="{StaticResource CardTitle}"/>
                                <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,8"
                                           Text="Type the maximum size you want in GB (default Outlook limit is 50 GB). The warning size is set 5 GB below it. Works for Outlook 2016 / 2019 / 2021 / Microsoft 365, for the current user. Close Outlook first."/>
                                <WrapPanel>
                                    <TextBlock Text="Size (GB):" VerticalAlignment="Center" Margin="0,0,8,0"/>
                                    <TextBox x:Name="txtOstGb" Text="75" Width="70" Height="32" Style="{StaticResource InputBox}" Margin="0,0,10,0"/>
                                    <Button x:Name="btnOstApply" Content="Apply Size Limit" Height="32" Margin="0,0,8,0"/>
                                    <Button x:Name="btnOstRevert" Content="Revert to Default" Height="32" Background="#414957"/>
                                </WrapPanel>
                            </StackPanel>
                        </Border>

                        <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="System tools and fixes" Style="{StaticResource CardTitle}"/>
                                <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,8"
                                           Text="Windows activation status (read only), WMI repair, time server fix and power plans."/>
                                <WrapPanel>
                                    <Button x:Name="btnActStatus" Content="Check Activation Status" Height="32" Margin="0,0,8,8"/>
                                    <Button x:Name="btnWmiRepair" Content="Check / Repair WMI" Height="32" Margin="0,0,8,8" Background="#414957"/>
                                    <Button x:Name="btnNtpFix" Content="Time Server: pool.ntp.org" Height="32" Margin="0,0,8,8" Background="#414957"/>
                                    <Button x:Name="btnUltPerfOn" Content="Ultimate Performance: On" Height="32" Margin="0,0,8,8" Background="#414957"/>
                                    <Button x:Name="btnUltPerfOff" Content="Reset Power Plans" Height="32" Margin="0,0,8,8" Background="#414957"/>
                                </WrapPanel>
                            </StackPanel>
                        </Border>

                        <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Open Windows panels" Style="{StaticResource CardTitle}"/>
                                <WrapPanel x:Name="wpPanels" Margin="0,6,0,0"/>
                            </StackPanel>
                        </Border>

                        <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="My Commands" Style="{StaticResource CardTitle}"/>
                                <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,8"
                                           Text="Every command you save in Custom Commands appears here automatically as a button. Click a button to run it (you confirm first)."/>
                                <WrapPanel x:Name="wpTweakCommands"/>
                            </StackPanel>
                        </Border>

                        <Button x:Name="btnClearTweaks" Content="Clear Output" Height="30" Width="110" HorizontalAlignment="Left" Background="#414957"/>
                    </StackPanel>

                    <Border Grid.Row="1" Height="300" Style="{StaticResource Card}" Margin="0" Padding="0">
                        <TextBox x:Name="txtTweaksOutput" Style="{StaticResource OutputBox}"/>
                    </Border>

                </Grid>
                </ScrollViewer>

                <ScrollViewer x:Name="pageCommands" Visibility="Collapsed" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <Grid>

                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="Auto"/>
                    </Grid.RowDefinitions>

                    <StackPanel Grid.Row="0" Margin="0,0,0,12">
                        <TextBlock Text="Custom Commands" FontSize="22" FontWeight="Bold" Margin="0,0,0,4"/>
                        <TextBlock Style="{StaticResource Muted}" Margin="0,0,0,10" TextWrapping="Wrap"
                                   Text="Save your own PowerShell commands and run them with one click. Everything you add stays saved: it is kept in Config\CustomCommands.json and is loaded every time the program opens. Use Edit Selected to change a command (you can also rename it), then Save Command."/>

                        <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Command name" Style="{StaticResource CardTitle}"/>
                                <TextBox x:Name="txtCmdName" Style="{StaticResource InputBox}" Margin="0,0,0,8"/>
                                <TextBlock Text="PowerShell code" Style="{StaticResource CardTitle}"/>
                                <TextBox x:Name="txtCmdCode" Style="{StaticResource InputBox}" Height="90"
                                         AcceptsReturn="True" TextWrapping="NoWrap" FontFamily="Consolas"
                                         VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto" Margin="0,0,0,8"/>
                                <WrapPanel>
                                    <Button x:Name="btnCmdSave" Content="Save Command" Height="32" Margin="0,0,8,0"/>
                                    <Button x:Name="btnCmdRunNow" Content="Run Without Saving" Height="32" Margin="0,0,8,0" Background="#414957"/>
                                    <Button x:Name="btnCmdNew" Content="New / Clear Fields" Height="32" Background="#414957"/>
                                </WrapPanel>
                            </StackPanel>
                        </Border>

                        <Border Style="{StaticResource Card}" Margin="0,0,0,8">
                            <StackPanel>
                                <TextBlock Text="Saved commands" Style="{StaticResource CardTitle}"/>
                                <WrapPanel Margin="0,0,0,8">
                                    <Button x:Name="btnCmdRun" Content="Run Selected" Height="32" Margin="0,0,8,0"/>
                                    <Button x:Name="btnCmdEdit" Content="Edit Selected" Height="32" Margin="0,0,8,0" Background="#414957"/>
                                    <Button x:Name="btnCmdDelete" Content="Delete Selected" Height="32" Margin="0,0,8,0" Background="#B83232"/>
                                    <Button x:Name="btnCmdExport" Content="Export Backup" Height="32" Margin="0,0,8,0" Background="#414957"/>
                                    <Button x:Name="btnCmdImport" Content="Import" Height="32" Margin="0,0,8,0" Background="#414957"/>
                                    <Button x:Name="btnCmdFolder" Content="Open Folder" Height="32" Margin="0,0,8,0" Background="#414957"/>
                                    <Button x:Name="btnClearCmd" Content="Clear Output" Height="32" Background="#414957"/>
                                </WrapPanel>
                                <DataGrid x:Name="dgCommands" Height="150">
                                    <DataGrid.Columns>
                                        <DataGridTextColumn Header="Name" Binding="{Binding Name}" Width="*"/>
                                        <DataGridTextColumn Header="Command" Binding="{Binding Preview}" Width="3*"/>
                                        <DataGridTextColumn Header="Saved" Binding="{Binding Saved}" Width="130"/>
                                    </DataGrid.Columns>
                                </DataGrid>
                            </StackPanel>
                        </Border>
                    </StackPanel>

                    <Border Grid.Row="1" Height="300" Style="{StaticResource Card}" Margin="0" Padding="0">
                        <TextBox x:Name="txtCmdOutput" Style="{StaticResource OutputBox}"/>
                    </Border>

                </Grid>
                </ScrollViewer>

                <ScrollViewer x:Name="pageOptimizer" Visibility="Collapsed" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <Grid MinHeight="700" Height="{Binding ViewportHeight, RelativeSource={RelativeSource AncestorType=ScrollViewer}}">

                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="*"/>
                        <RowDefinition Height="170"/>
                    </Grid.RowDefinitions>

                    <StackPanel Grid.Row="0" Margin="0,0,0,10">
                        <TextBlock Text="Windows Optimizer" FontSize="22" FontWeight="Bold" Margin="0,0,0,4"/>
                        <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,10"
                                   Text="Tick the items you want, then press Apply Selected. Every item can be undone with Undo Selected. A restore point is created first when it is enabled in Settings. Items in the Advanced group change deeper parts of Windows - read the description first."/>
                        <WrapPanel Margin="0,0,0,6">
                            <RadioButton x:Name="rbOptEssential" Content="Essential" GroupName="OptKind" IsChecked="True" VerticalAlignment="Center" Margin="0,0,16,6"/>
                            <RadioButton x:Name="rbOptPrefs" Content="Preferences" GroupName="OptKind" VerticalAlignment="Center" Margin="0,0,16,6"/>
                            <RadioButton x:Name="rbOptAdvanced" Content="Advanced (caution)" GroupName="OptKind" VerticalAlignment="Center" Margin="0,0,16,6"/>
                            <RadioButton x:Name="rbOptFeatures" Content="Windows Features" GroupName="OptKind" VerticalAlignment="Center" Margin="0,0,16,6"/>
                            <RadioButton x:Name="rbOptDebloat" Content="Remove Built-in Apps" GroupName="OptKind" VerticalAlignment="Center" Margin="0,0,16,6"/>
                        </WrapPanel>
                        <WrapPanel>
                            <Button x:Name="btnOptApply" Content="Apply Selected" Height="32" Margin="0,0,8,6"/>
                            <Button x:Name="btnOptUndo" Content="Undo Selected" Height="32" Margin="0,0,8,6" Background="#B7791F"/>
                            <Button x:Name="btnOptStatus" Content="Check Status" Height="32" Margin="0,0,8,6" Background="#414957"/>
                            <Button x:Name="btnOptStandard" Content="Select: Standard" Height="32" Margin="0,0,8,6" Background="#414957"/>
                            <Button x:Name="btnOptMinimal" Content="Select: Minimal" Height="32" Margin="0,0,8,6" Background="#414957"/>
                            <Button x:Name="btnOptAdvancedPreset" Content="Select: Advanced" Height="32" Margin="0,0,8,6" Background="#414957"/>
                            <Button x:Name="btnOptClear" Content="Clear Selection" Height="32" Margin="0,0,8,6" Background="#414957"/>
                        </WrapPanel>
                    </StackPanel>

                    <Border Grid.Row="1" Style="{StaticResource Card}" Margin="0,0,0,10" Padding="0">
                        <DataGrid x:Name="dgOptimizer" SelectionMode="Single">
                            <DataGrid.Columns>
                                <DataGridTemplateColumn Width="46">
                                <DataGridTemplateColumn.CellTemplate>
                                    <DataTemplate>
                                        <CheckBox IsChecked="{Binding Selected, UpdateSourceTrigger=PropertyChanged}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                                    </DataTemplate>
                                </DataGridTemplateColumn.CellTemplate>
                            </DataGridTemplateColumn>
                                <DataGridTemplateColumn Header="Item" Width="2*">
                                <DataGridTemplateColumn.CellTemplate>
                                    <DataTemplate>
                                        <TextBlock Text="{Binding Name}" TextWrapping="Wrap" VerticalAlignment="Center" Margin="2,2"/>
                                    </DataTemplate>
                                </DataGridTemplateColumn.CellTemplate>
                            </DataGridTemplateColumn>
                                <DataGridTextColumn Header="Status" Binding="{Binding Status}" Width="110"/>
                                <DataGridTemplateColumn Header="Description" Width="4*">
                                <DataGridTemplateColumn.CellTemplate>
                                    <DataTemplate>
                                        <TextBlock Text="{Binding Description}" TextWrapping="Wrap" VerticalAlignment="Center" Margin="2,2"/>
                                    </DataTemplate>
                                </DataGridTemplateColumn.CellTemplate>
                            </DataGridTemplateColumn>
                            </DataGrid.Columns>
                        </DataGrid>
                    </Border>

                    <Border Grid.Row="2" Style="{StaticResource Card}" Margin="0" Padding="0">
                        <TextBox x:Name="txtOptOutput" Style="{StaticResource OutputBox}"/>
                    </Border>

                </Grid>
                </ScrollViewer>

                <ScrollViewer x:Name="pagePrograms" Visibility="Collapsed" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <Grid MinHeight="700" Height="{Binding ViewportHeight, RelativeSource={RelativeSource AncestorType=ScrollViewer}}">

                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="*"/>
                        <RowDefinition Height="150"/>
                    </Grid.RowDefinitions>

                    <StackPanel Grid.Row="0" Margin="0,0,0,10">
                        <TextBlock Text="Install Programs" FontSize="22" FontWeight="Bold" Margin="0,0,0,4"/>
                        <TextBlock Style="{StaticResource Muted}" TextWrapping="Wrap" Margin="0,0,0,10"
                                   Text="Install or remove common programs silently with Windows Package Manager (winget). Needs internet and winget. Type in the search box to filter by name or category, tick the programs, then press Install Selected."/>
                        <DockPanel Margin="0,0,0,8">
                            <TextBlock Text="Search:" VerticalAlignment="Center" Margin="0,0,8,0" DockPanel.Dock="Left"/>
                            <TextBox x:Name="txtAppSearch" Style="{StaticResource InputBox}"/>
                        </DockPanel>
                        <WrapPanel>
                            <Button x:Name="btnAppInstall" Content="Install Selected" Height="32" Margin="0,0,8,6" Background="#1F8A4C"/>
                            <Button x:Name="btnAppUninstall" Content="Uninstall Selected" Height="32" Margin="0,0,8,6" Background="#B83232"/>
                            <Button x:Name="btnAppUpgrade" Content="Update All Programs" Height="32" Margin="0,0,8,6"/>
                            <Button x:Name="btnAppClear" Content="Clear Selection" Height="32" Margin="0,0,8,6" Background="#414957"/>
                            <Button x:Name="btnAppAddLocal" Content="Add Local Program..." Height="32" Margin="0,0,8,6" Background="#2F6FB5"/>
                            <Button x:Name="btnAppRemoveLocal" Content="Remove Local Program" Height="32" Margin="0,0,8,6" Background="#414957"/>
                        </WrapPanel>
                    </StackPanel>

                    <Border Grid.Row="1" Style="{StaticResource Card}" Margin="0,0,0,10" Padding="0">
                        <DataGrid x:Name="dgApps" SelectionMode="Single" MinHeight="260">
                            <DataGrid.Columns>
                                <DataGridTemplateColumn Width="46">
                                <DataGridTemplateColumn.CellTemplate>
                                    <DataTemplate>
                                        <CheckBox IsChecked="{Binding Selected, UpdateSourceTrigger=PropertyChanged}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                                    </DataTemplate>
                                </DataGridTemplateColumn.CellTemplate>
                            </DataGridTemplateColumn>
                                <DataGridTemplateColumn Width="54">
                                <DataGridTemplateColumn.CellTemplate>
                                    <DataTemplate>
                                        <Image Source="{Binding Icon}" Width="32" Height="32" Margin="4,3" HorizontalAlignment="Center" VerticalAlignment="Center" RenderOptions.BitmapScalingMode="HighQuality"/>
                                    </DataTemplate>
                                </DataGridTemplateColumn.CellTemplate>
                            </DataGridTemplateColumn>
                                <DataGridTextColumn Header="Program" Binding="{Binding Name}" Width="2*"/>
                                <DataGridTextColumn Header="Category" Binding="{Binding Category}" Width="*"/>
                                <DataGridTemplateColumn Header="Description" Width="4*">
                                <DataGridTemplateColumn.CellTemplate>
                                    <DataTemplate>
                                        <TextBlock Text="{Binding Description}" TextWrapping="Wrap" VerticalAlignment="Center" Margin="2,2"/>
                                    </DataTemplate>
                                </DataGridTemplateColumn.CellTemplate>
                            </DataGridTemplateColumn>
                            </DataGrid.Columns>
                        </DataGrid>
                    </Border>

                    <Border Grid.Row="2" Style="{StaticResource Card}" Margin="0" Padding="0">
                        <TextBox x:Name="txtAppOutput" Style="{StaticResource OutputBox}"/>
                    </Border>

                </Grid>
                </ScrollViewer>

                <ScrollViewer x:Name="pageReports" Visibility="Collapsed" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled">
                <Grid MinHeight="560" Height="{Binding ViewportHeight, RelativeSource={RelativeSource AncestorType=ScrollViewer}}">

                    <Grid.RowDefinitions>
                        <RowDefinition Height="Auto"/>
                        <RowDefinition Height="*"/>
                    </Grid.RowDefinitions>

                    <StackPanel Grid.Row="0" Margin="0,0,0,12">
                        <TextBlock Text="Reports &amp; Logs" FontSize="22" FontWeight="Bold" Margin="0,0,0,8"/>
                        <WrapPanel>
                            <RadioButton x:Name="rbReports" Content="Reports" GroupName="ReportKind" IsChecked="True"
                                         VerticalAlignment="Center" Margin="0,0,16,8"/>
                            <RadioButton x:Name="rbLogs" Content="Logs" GroupName="ReportKind"
                                         VerticalAlignment="Center" Margin="0,0,24,8"/>
                            <Button x:Name="btnReportsRefresh" Content="Refresh" Height="32" Margin="0,0,8,8"/>
                            <Button x:Name="btnReportGenerate" Content="New Device Report" Height="32" Margin="0,0,8,8" Padding="14,0" Background="#1F8A4C"/>
                            <Button x:Name="btnReportOpen" Content="Open Externally" Height="32" Margin="0,0,8,8" Background="#414957"/>
                            <Button x:Name="btnReportDelete" Content="Delete Selected" Height="32" Margin="0,0,8,8" Background="#B83232"/>
                            <Button x:Name="btnPurgeOld" Content="Delete Old Files" Height="32" Margin="0,0,8,8" Background="#B7791F"/>
                            <Button x:Name="btnReportsFolder" Content="Open Folder" Height="32" Margin="0,0,8,8" Background="#414957"/>
                        </WrapPanel>
                    </StackPanel>

                    <Grid Grid.Row="1">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="12"/>
                            <ColumnDefinition Width="1.4*"/>
                        </Grid.ColumnDefinitions>

                        <Border Grid.Column="0" Style="{StaticResource Card}" Margin="0" Padding="0">
                            <DataGrid x:Name="dgReports">
                                <DataGrid.Columns>
                                    <DataGridTextColumn Header="File" Binding="{Binding Name}" Width="2*"/>
                                    <DataGridTextColumn Header="Modified" Binding="{Binding Modified}" Width="*"/>
                                    <DataGridTextColumn Header="Size" Binding="{Binding Size}" Width="80"/>
                                </DataGrid.Columns>
                            </DataGrid>
                        </Border>

                        <Border Grid.Column="2" Style="{StaticResource Card}" Margin="0" Padding="0">
                            <TextBox x:Name="txtReportPreview" Style="{StaticResource OutputBox}"
                                     Text="Select a file to preview it here."/>
                        </Border>
                    </Grid>

                </Grid>
                </ScrollViewer>

                <!-- ================================== -->
                <!-- SETTINGS -->
                <!-- ================================== -->

                <Grid x:Name="pageSettings" Visibility="Collapsed">
                    <ScrollViewer VerticalScrollBarVisibility="Auto">
                        <StackPanel>

                            <TextBlock Text="Settings" FontSize="22" FontWeight="Bold" Margin="0,0,0,8"/>
                            <TextBlock Text="Application preferences and storage settings."
                                       Foreground="#929BAA" Margin="0,0,0,18" TextWrapping="Wrap"/>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="Behavior" Style="{StaticResource CardTitle}" Margin="0,0,0,10"/>
                                    <CheckBox x:Name="chkConfirm" Content="Ask for confirmation before making changes" Margin="0,0,0,8"/>
                                    <CheckBox x:Name="chkRestorePoint" Content="Create a restore point before risky actions (Winsock / TCP-IP / Windows Update resets, printer RPC fix)" Margin="0,0,0,8"/>
                                    <CheckBox x:Name="chkAutoScan" Content="Scan the dashboard summary automatically at startup"/>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="Defaults" Style="{StaticResource CardTitle}" Margin="0,0,0,10"/>
                                    <TextBlock Text="Default ping host" Style="{StaticResource Muted}" Margin="0,0,0,4"/>
                                    <TextBox x:Name="txtSetPing" Style="{StaticResource InputBox}" Width="260" HorizontalAlignment="Left" Margin="0,0,0,10"/>
                                    <TextBlock Text="Default DNS lookup host" Style="{StaticResource Muted}" Margin="0,0,0,4"/>
                                    <TextBox x:Name="txtSetDns" Style="{StaticResource InputBox}" Width="260" HorizontalAlignment="Left"/>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="Retention" Style="{StaticResource CardTitle}" Margin="0,0,0,10"/>
                                    <TextBlock Text="Delete log files older than (days, 1-3650)" Style="{StaticResource Muted}" Margin="0,0,0,4"/>
                                    <TextBox x:Name="txtSetLogDays" Style="{StaticResource InputBox}" Width="120" HorizontalAlignment="Left" Margin="0,0,0,10"/>
                                    <TextBlock Text="Delete report files older than (days, 1-3650)" Style="{StaticResource Muted}" Margin="0,0,0,4"/>
                                    <TextBox x:Name="txtSetReportDays" Style="{StaticResource InputBox}" Width="120" HorizontalAlignment="Left"/>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="Language" Style="{StaticResource CardTitle}" Margin="0,0,0,10"/>
                                    <TextBlock Text="Menus, titles and buttons. Messages and reports stay in English." Style="{StaticResource Muted}" Margin="0,0,0,8"/>
                                    <WrapPanel>
                                        <RadioButton x:Name="rbLangEn" Content="English" GroupName="UiLang" Margin="0,0,20,0"/>
                                        <RadioButton x:Name="rbLangAr" Content="العربية" GroupName="UiLang"/>
                                    </WrapPanel>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="Updates" Style="{StaticResource CardTitle}" Margin="0,0,0,10"/>
                                    <TextBlock Text="Update folder (a shared folder with version.txt and the new exe)" Style="{StaticResource Muted}" Margin="0,0,0,4"/>
                                    <TextBox x:Name="txtSetUpdate" Style="{StaticResource InputBox}" HorizontalAlignment="Stretch" Margin="0,0,0,10"/>
                                    <CheckBox x:Name="chkAutoUpdate" Content="Check for updates when the program starts" Margin="0,0,0,10"/>
                                    <Button x:Name="btnUpdateCheck" Content="Check for Updates" Width="160" Height="34" HorizontalAlignment="Left" Margin="0,0,0,10"/>
                                    <TextBox x:Name="txtUpdateOutput" Style="{StaticResource OutputBox}" Height="90"/>
                                </StackPanel>
                            </Border>

                            <WrapPanel Margin="0,0,0,15">
                                <Button x:Name="btnSaveSettings" Content="Save Settings" Width="140" Height="38" FontWeight="Bold" Margin="0,0,8,0"/>
                                <Button x:Name="btnResetSettings" Content="Restore Defaults" Width="140" Height="38" Background="#414957"/>
                            </WrapPanel>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="Storage" Style="{StaticResource CardTitle}" Margin="0,0,0,10"/>
                                    <TextBlock x:Name="txtStorageInfo" Style="{StaticResource Muted}" Margin="0,0,0,12"/>
                                    <Button x:Name="btnOpenData" Content="Open Data Folder" Width="160" Height="34" HorizontalAlignment="Left" Background="#414957"/>
                                </StackPanel>
                            </Border>

                            <Border Style="{StaticResource Card}">
                                <StackPanel>
                                    <TextBlock Text="About" Style="{StaticResource CardTitle}" Margin="0,0,0,10"/>
                                    <TextBlock x:Name="txtAbout" Style="{StaticResource Muted}"/>
                                </StackPanel>
                            </Border>

                        </StackPanel>
                    </ScrollViewer>
                </Grid>

            </Grid>

            <!-- STATUS BAR -->

            <Grid Grid.Row="3" Margin="0,10,0,0">
                <TextBlock x:Name="txtStatus" Text="Ready" Foreground="#929BAA" VerticalAlignment="Center"/>
                <ProgressBar x:Name="progressMain" IsIndeterminate="True" Width="170" Height="6"
                             HorizontalAlignment="Right" VerticalAlignment="Center"
                             Foreground="#1877C9" Background="#2A3040" BorderThickness="0"
                             Visibility="Collapsed"/>
            </Grid>

        </Grid>

    </Grid>

</Window>
'@

    $Reader = New-Object System.Xml.XmlNodeReader ([xml]$XamlText)
    $script:Window = [Windows.Markup.XamlReader]::Load($Reader)

    # ---- bind every x:Name ----
    $script:UI = @{}

    foreach ($Match in [regex]::Matches($XamlText, 'x:Name="(\w+)"')) {
        $Name = $Match.Groups[1].Value
        if ($script:UI.ContainsKey($Name)) { continue }

        $Control = $script:Window.FindName($Name)
        if ($null -ne $Control) { $script:UI[$Name] = $Control }
    }

    $Required = @(
        'txtStatus', 'progressMain', 'txtPageTitle', 'bannerAdmin', 'btnElevate',
        'txtDiagnostics', 'txtNetworkOutput', 'txtMaintOutput', 'txtSecurityOutput', 'txtPrinterOutput', 'txtAdOutput',
        'dgPrinters', 'dgUsers', 'dgReports', 'txtReportPreview', 'rbReports', 'rbLogs', 'chkDryRun'
    )

    $Missing = @($Required | Where-Object { -not $script:UI.ContainsKey($_) })
    if ($Missing.Count -gt 0) {
        Show-FatalError ("The interface file is missing required controls:`n" + ($Missing -join ', '))
        return
    }

    # ---- pages and navigation ----
    $script:Pages = @{}
    $script:NavButtons = @{}

    foreach ($Name in @('Dashboard', 'Diagnostics', 'Fixes', 'Log', 'Network', 'Scanner', 'Hardware', 'Remote', 'Maintenance', 'Security', 'Printers', 'AD', 'Tweaks', 'Commands', 'Optimizer', 'Programs', 'Reports', 'Settings')) {
        $script:Pages[$Name] = $script:UI['page' + $Name]
    }

    foreach ($Key in @($script:UI.Keys)) {
        $Control = $script:UI[$Key]
        if ($Control -is [System.Windows.Controls.Button] -and $Key -like 'btn*' -and $null -ne $Control.Tag -and $script:Pages.ContainsKey([string]$Control.Tag)) {
            $script:NavButtons[[string]$Control.Tag] = $Control
        }
    }

    foreach ($PageName in @($script:NavButtons.Keys)) {
        $Target = $PageName
        $script:NavButtons[$PageName].Add_Click({ param($Sender, $E) Show-AppPage ([string]$Sender.Tag) }.GetNewClosure())
    }

    # ---- shared click handler for all other buttons ----
    $ClickHandler = {
        param($Sender, $E)

        $Action = $script:ClickActions[[string]$Sender.Name]
        if ($null -eq $Action) { return }

        try { & $Action }
        catch {
            Write-AppLog -Level ERROR -Source 'UI' -Message ("{0}: {1}" -f $Sender.Name, $_.Exception.Message)
            Set-Status ('Error: ' + $_.Exception.Message)
        }
    }

    foreach ($Name in @($script:ClickActions.Keys)) {
        $Button = $script:UI[$Name]
        if ($null -ne $Button) { $Button.Add_Click($ClickHandler) }
    }

    # ---- selection events for the data grids / radio buttons ----
    $script:UI.dgReports.Add_SelectionChanged({ try { Show-ReportPreview } catch { } })
    $script:UI.rbReports.Add_Checked({ try { if ($script:UI.dgReports) { Update-ReportList } } catch { } })
    $script:UI.rbLogs.Add_Checked({ try { Update-ReportList } catch { } })

    foreach ($RadioName in @('rbOptEssential', 'rbOptPrefs', 'rbOptAdvanced', 'rbOptFeatures', 'rbOptDebloat')) {
        $script:UI[$RadioName].Add_Checked({ try { if ($script:PageLoaded.ContainsKey('Optimizer')) { Update-OptGrid } } catch { Set-Status $_.Exception.Message } })
    }

    $script:UI.txtAppSearch.Add_TextChanged({ try { Update-AppFilter } catch { } })
    $script:UI.txtLogSearch.Add_TextChanged({ try { Update-LogFilter } catch { } })

    # ---- logo (embedded in the file) ----
    try {
        $LogoBytes = [Convert]::FromBase64String($script:LogoBase64)
        $Stream = New-Object System.IO.MemoryStream (, $LogoBytes)

        $Bitmap = New-Object System.Windows.Media.Imaging.BitmapImage
        $Bitmap.BeginInit()
        $Bitmap.StreamSource = $Stream
        $Bitmap.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $Bitmap.EndInit()
        $Bitmap.Freeze()
        $Stream.Dispose()

        if ($script:UI.ContainsKey('imgLogo')) { $script:UI.imgLogo.Source = $Bitmap }
        $script:Window.Icon = $Bitmap
    }
    catch { Write-AppLog -Level WARN -Source 'Startup' -Message ('Logo not loaded: ' + $_.Exception.Message) }

    # ---- initial values ----
    foreach ($Box in $script:OutputBoxes) { $script:UI[$Box].Tag = $null }

    $script:UI.txtPingHost.Text = [string]$script:Settings.DefaultPingHost
    $script:UI.txtDnsHost.Text  = [string]$script:Settings.DefaultDnsHost
    $script:UI.txtFwFolder.Text = [string]$script:Settings.LastFirewallFolder
    $script:UI.txtVersion.Text  = 'v' + $script:AppVersion
    try { Set-UiLanguage ([string]$script:Settings.Language) } catch { try { Write-AppLog -Level ERROR -Source 'Language' -Message $_.Exception.Message } catch { } }

    if ($script:IsAdmin) {
        $script:UI.bannerAdmin.Visibility = [System.Windows.Visibility]::Collapsed
        $script:UI.txtPrivilege.Text = 'Administrator'
    }
    else {
        $script:UI.bannerAdmin.Visibility = [System.Windows.Visibility]::Visible
        $script:UI.txtPrivilege.Text = 'Standard user'
    }

    # ---- polling timer for async operations ----
    $script:OpTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:OpTimer.Interval = [TimeSpan]::FromMilliseconds(200)
    $script:OpTimer.Add_Tick({ try { Update-AppOperations } catch { Write-AppLog -Level ERROR -Source 'Engine' -Message $_.Exception.Message } })

    # ---- housekeeping ----
    try {
        $Paths = Get-AppStoragePaths
        [void](Remove-AppOldFiles -Folder $Paths.Logs    -OlderThanDays ([int]$script:Settings.LogRetentionDays))
        [void](Remove-AppOldFiles -Folder $Paths.Reports -OlderThanDays ([int]$script:Settings.ReportRetentionDays))
    }
    catch { }

    # ---- window events ----
    $script:Window.Dispatcher.Add_UnhandledException({
        param($Sender, $E)
        try { Write-AppLog -Level ERROR -Source 'UI' -Message ([string]$E.Exception.Message) } catch { }
        try { Set-Status ('Unexpected error: ' + $E.Exception.Message) } catch { }
        $E.Handled = $true
    })

    $script:Window.Add_Closing({
        param($Sender, $E)

        if ($script:ActiveOps.Count -gt 0 -and -not $script:ForceExit) {
            $Answer = [System.Windows.MessageBox]::Show(
                $script:Window,
                'Operations are still running. Close anyway? They will be stopped.',
                'IT Help Desk Pro',
                [System.Windows.MessageBoxButton]::YesNo,
                [System.Windows.MessageBoxImage]::Warning)

            if ($Answer -ne [System.Windows.MessageBoxResult]::Yes) { $E.Cancel = $true; return }
        }

        $script:ForceExit = $true
    })

    $script:AutoScanDone = $false

    $script:Window.Add_ContentRendered({
        if ($script:AutoScanDone) { return }
        $script:AutoScanDone = $true

        Show-AppPage 'Dashboard'
        if ([bool]$script:Settings.AutoScanOnStart) { Start-DashboardScan }
        if ([bool]$script:Settings.AutoCheckUpdates -and -not [string]::IsNullOrWhiteSpace([string]$script:Settings.UpdateFolder)) { try { Start-UpdateCheck -Quiet } catch { } }
    })

    Write-AppLog -Source 'Startup' -Message ("IT Help Desk Pro v{0} started. Admin={1}" -f $script:AppVersion, $script:IsAdmin)

    [void]$script:Window.ShowDialog()

    try { $script:OpTimer.Stop() } catch { }
    try { Stop-AllOperations } catch { }
    Write-AppLog -Source 'Startup' -Message 'Application closed.'

    if ($script:ForceExit) { [Environment]::Exit(0) }
}

try {
    Start-ITHelpDeskApp
}
catch {
    try { Write-AppLog -Level ERROR -Source 'Fatal' -Message ([string]$_.Exception.ToString()) } catch { }
    Show-FatalError ("IT Help Desk Pro could not start:`n`n" + $_.Exception.Message)
}
