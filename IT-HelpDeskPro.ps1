#Requires -Version 5.1
# ==========================================================
# IT HELP DESK PRO
# Main Application
# PowerShell 5.1 + WPF
# Portable Edition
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

$script:AppVersion = '10.0'
$script:SelfPath   = $PSCommandPath
$script:AppRoot    = $PSScriptRoot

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

$StorageModule = Join-Path $script:AppRoot 'Core\Storage.ps1'

if (-not (Test-Path -LiteralPath $StorageModule)) {
    Show-FatalError "Storage module not found:`n$StorageModule"
    return
}

. $StorageModule

$SafeModeModule = Join-Path $script:AppRoot 'Core\SafeMode.ps1'

if (-not (Test-Path -LiteralPath $SafeModeModule)) {
    Show-FatalError "Safe mode module not found:`n$SafeModeModule"
    return
}

. $SafeModeModule

$NavToolsModule = Join-Path $script:AppRoot 'Core\NavTools.ps1'

if (-not (Test-Path -LiteralPath $NavToolsModule)) {
    Show-FatalError "Navigation tools module not found:`n$NavToolsModule"
    return
}

. $NavToolsModule

$AdminToolsModule = Join-Path $script:AppRoot 'Core\AdminTools.ps1'

if (-not (Test-Path -LiteralPath $AdminToolsModule)) {
    Show-FatalError "Admin tools module not found:`n$AdminToolsModule"
    return
}

. $AdminToolsModule

$BuiltinCommandsModule = Join-Path $script:AppRoot 'Core\BuiltinCommands.ps1'

if (-not (Test-Path -LiteralPath $BuiltinCommandsModule)) {
    Show-FatalError "Built-in commands module not found:`n$BuiltinCommandsModule"
    return
}

. $BuiltinCommandsModule

$BrandingModule = Join-Path $script:AppRoot 'Core\Branding.ps1'

if (-not (Test-Path -LiteralPath $BrandingModule)) {
    Show-FatalError "Branding module not found:`n$BrandingModule"
    return
}

. $BrandingModule

$DeviceSerialModule = Join-Path $script:AppRoot 'Core\DeviceSerial.ps1'

if (-not (Test-Path -LiteralPath $DeviceSerialModule)) {
    Show-FatalError "Device serial module not found:`n$DeviceSerialModule"
    return
}

. $DeviceSerialModule

$DeviceTesterModule = Join-Path $script:AppRoot 'Core\DeviceTester.ps1'

if (-not (Test-Path -LiteralPath $DeviceTesterModule)) {
    Show-FatalError "Device tester module not found:`n$DeviceTesterModule"
    return
}

. $DeviceTesterModule

$DeviceTesterUIModule = Join-Path $script:AppRoot 'Core\DeviceTesterUI.ps1'

if (-not (Test-Path -LiteralPath $DeviceTesterUIModule)) {
    Show-FatalError "Device tester window module not found:`n$DeviceTesterUIModule"
    return
}

. $DeviceTesterUIModule

$ThemeModule = Join-Path $script:AppRoot 'Core\Theme.ps1'

if (-not (Test-Path -LiteralPath $ThemeModule)) {
    Show-FatalError "Theme module not found:`n$ThemeModule"
    return
}

. $ThemeModule

$UpdatesModule = Join-Path $script:AppRoot 'Core\Updates.ps1'

if (-not (Test-Path -LiteralPath $UpdatesModule)) {
    Show-FatalError "Updates module not found:`n$UpdatesModule"
    return
}

. $UpdatesModule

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

function Test-IsLink {
    param($Item)

    return (($Item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
}

function Get-TreeFiles {
    # All files under a folder. Junctions and linked folders are never entered
    # (Get-ChildItem -Recurse in Windows PowerShell 5.1 can follow them).
    param([string]$Path)

    $Root = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($null -eq $Root -or (Test-IsLink $Root)) { return }

    $Pending = New-Object System.Collections.Generic.Stack[string]
    $Pending.Push($Root.FullName)

    while ($Pending.Count -gt 0) {
        foreach ($Item in @(Get-ChildItem -LiteralPath $Pending.Pop() -Force -ErrorAction SilentlyContinue)) {
            if (-not $Item.PSIsContainer) { $Item }
            elseif (-not (Test-IsLink $Item)) { $Pending.Push($Item.FullName) }
        }
    }
}

function Remove-TreeSafe {
    # Deletes a file or folder. A link is removed itself; what it points to is left alone.
    param($Item)

    $IsLink = Test-IsLink $Item

    if ($Item.PSIsContainer -and -not $IsLink) {
        foreach ($Child in @(Get-ChildItem -LiteralPath $Item.FullName -Force -ErrorAction Stop)) {
            # keep going: one file in use must not stop the others (the folder delete below then fails)
            try { Remove-TreeSafe $Child } catch { }
        }
    }

    if (-not $IsLink) { [System.IO.File]::SetAttributes($Item.FullName, [System.IO.FileAttributes]::Normal) }

    if ($Item.PSIsContainer) { [System.IO.Directory]::Delete($Item.FullName, $false) }
    else                     { [System.IO.File]::Delete($Item.FullName) }
}

function Get-FolderSizeBytes {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return [int64]0 }

    $Sum = (Get-TreeFiles $Path | Measure-Object -Property Length -Sum).Sum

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

    # The folder to clean must be a real folder: a junction here would redirect the whole cleanup.
    if (Test-IsLink (Get-Item -LiteralPath $Path -Force)) { $Result.Failed++; return $Result }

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
            Remove-TreeSafe $Item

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
    'Test-IsLink', 'Get-TreeFiles', 'Remove-TreeSafe',
    'Test-ProtectedPath', 'Write-Sink', 'New-OpResult', 'Remove-ChildItemsSafe',
    'ConvertTo-CleanToolOutput', 'Invoke-ExternalTool', 'New-RestorePointSafe',
    'Get-BlockExeFiles', 'Get-FirewallBlockMap', 'Test-PingHost', 'Convert-DnsRecordToText',
    'Test-SerialUsable', 'Select-DeviceSerial', 'Get-DeviceSerialInfo',
    'ConvertTo-EdidText', 'Get-MonitorMakerName', 'Test-MonitorSerialUsable', 'ConvertFrom-EdidBytes', 'New-MonitorRecord', 'Get-MonitorInfo', 'Get-MonitorLines',
    'Get-ChassisTypeName', 'Get-MemoryTypeName', 'New-InventorySection', 'ConvertTo-InventoryHtml', 'ConvertTo-InventoryCsv', 'ConvertTo-InventoryXlsx'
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
        Monitor  = 'Not Available'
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

    try { $D.Serial = [string](Get-DeviceSerialInfo).Serial } catch { }
    try { $D.Monitor = (@(Get-MonitorLines @(Get-MonitorInfo) -Short) -join "`n") } catch { }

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
    $SerialInfo = $null
    try { $SerialInfo = Get-DeviceSerialInfo; $Serial = [string]$SerialInfo.Serial } catch { }

    $Uptime = (Get-Date) - $OS.LastBootUpTime

    $L.Add('IT HELP DESK PRO')
    $L.Add('SYSTEM DIAGNOSTICS REPORT')
    $L.Add('')
    $L.Add('Date: ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))
    $L.Add('Computer Name: ' + $env:COMPUTERNAME)
    $L.Add('Username: ' + $env:USERNAME)
    $L.Add('Serial Number: ' + $Serial)
    if ($null -ne $SerialInfo) {
        $L.Add('  ' + [string]$SerialInfo.Note)
        foreach ($Line in @($SerialInfo.Details)) { $L.Add('  checked - ' + $Line) }
    }
    try {
        $L.Add('')
        $L.Add('MONITORS')
        foreach ($Line in @(Get-MonitorLines @(Get-MonitorInfo))) { $L.Add($Line) }
    } catch { $L.Add('Monitors: could not be read.') }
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

    $ExactAllowed = @{
        'ipconfig.exe' = @('/all', '/displaydns')
        'arp.exe'      = @('-a')
        'route.exe'    = @('print')
        'netstat.exe'  = @('-ano')
    }

    $Allowed = $false
    if ($Exe -in @('ping.exe', 'tracert.exe')) {
        $Allowed = ($Arguments -match '^[A-Za-z0-9\.\-: ]{1,100}$')
    }
    elseif ($ExactAllowed.ContainsKey($Exe)) {
        $Allowed = ($ExactAllowed[$Exe] -contains $Arguments)
    }
    else {
        return New-OpResult $false 'This command is not allowed.'
    }

    if (-not $Allowed) { return New-OpResult $false 'Invalid arguments.' }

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

    $Summary = ('SFC finished with exit code {0}. Read the output below for the result.' -f $R.ExitCode)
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

    $Ok = ($R1.ExitCode -eq 0 -and $R2.ExitCode -eq 0)
    $Msg = 'Time server set to pool.ntp.org and resync completed.'
    if ($R1.ExitCode -ne 0) { $Msg = ('Could not configure time server (exit code {0}).' -f $R1.ExitCode) }
    elseif ($R2.ExitCode -ne 0) { $Msg = ('Time server set to pool.ntp.org, but resync failed (exit code {0}).' -f $R2.ExitCode) }
    New-OpResult $Ok $Msg (([string]$R1.Output + "`n" + [string]$R2.Output).Trim())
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
                foreach ($Base in @([string]$A.DataRoot, [string]$A.AppRoot)) {
                    if ([string]::IsNullOrWhiteSpace($Base)) { continue }
                    $Alt = Join-Path $Base $Path
                    if (Test-Path -LiteralPath $Alt -PathType Leaf) { $Path = $Alt; break }
                }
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
               '$global:LASTEXITCODE = 0' + $NL +
               '$script:HdpFailed = $false' + $NL +
               '& {' + $NL + $Code + $NL +
               '} 2>&1 | ForEach-Object {' + $NL +
               # text that a console tool writes to stderr is not a failure by itself: its exit code decides
               '    if ($_ -is [System.Management.Automation.ErrorRecord] -and $_.FullyQualifiedErrorId -notlike ''NativeCommandError*'') { $script:HdpFailed = $true }' + $NL +
               '    $_' + $NL +
               '} | Out-String -Width 220' + $NL +
               'if ($script:HdpFailed) { exit 1 }' + $NL +
               'exit $global:LASTEXITCODE'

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

        'internet' {
            Say '1/4 Reading the IP configuration...'
            $Cfg = @(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object { $_.IPv4Address -and $_.NetAdapter.Status -eq 'Up' })
            $Gateway = ''
            foreach ($C in $Cfg) {
                $Gw = ''; if ($C.IPv4DefaultGateway) { $Gw = [string]$C.IPv4DefaultGateway.NextHop }
                if (-not $Gateway -and $Gw) { $Gateway = $Gw }
                $Dns = (@($C.DnsServer.ServerAddresses) -join ', ')
                $L.Add(('Adapter {0}: IP {1} | gateway {2} | DNS {3}' -f $C.InterfaceAlias, [string]$C.IPv4Address.IPAddress, $Gw, $Dns))
            }

            Say '2/4 Pinging the router / gateway...'
            $GwOk = $false
            if ($Gateway) { $GwOk = Ping1 $Gateway }
            $L.Add(('Gateway {0}: {1}' -f $Gateway, $(if ($GwOk) { 'reachable' } else { 'NOT reachable' })))

            Say '3/4 Pinging the internet (8.8.8.8)...'
            $NetOk = Ping1 '8.8.8.8'
            $L.Add('Internet by IP (8.8.8.8): ' + $(if ($NetOk) { 'reachable' } else { 'NOT reachable' }))

            Say '4/4 Testing DNS (google.com)...'
            $DnsOk = $false
            try { [void](Resolve-DnsName -Name 'google.com' -Type A -ErrorAction Stop); $DnsOk = $true } catch { }
            $L.Add('DNS lookup google.com: ' + $(if ($DnsOk) { 'works' } else { 'FAILED' }))

            $L.Add('')
            if ($Cfg.Count -eq 0)      { $L.Add('Diagnosis: no connected network adapter. Check the cable / Wi-Fi connection.'); $Ok = $false }
            elseif (-not $Gateway)     { $L.Add('Diagnosis: connected but no gateway. Check DHCP / router.'); $Ok = $false }
            elseif (-not $GwOk)        { $L.Add('Diagnosis: the router is not answering. Check the cable / Wi-Fi signal / restart the router.'); $Ok = $false }
            elseif (-not $NetOk)       { $L.Add('Diagnosis: the router answers but there is no internet. Check the router WAN / ISP.'); $Ok = $false }
            elseif (-not $DnsOk)       { $L.Add('Diagnosis: internet works but DNS fails. Use Network Tools > Set DNS (8.8.8.8 / 1.1.1.1).'); $Ok = $false }
            else                       { $L.Add('Diagnosis: the connection looks healthy. Slowness is probably Wi-Fi signal, ISP speed or heavy usage.') }
        }

        'dns' {
            Say '1/2 Reading the DNS servers...'
            $Servers = @()
            foreach ($D in @(Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
                foreach ($S in @($D.ServerAddresses)) { if ($S -and ($Servers -notcontains $S)) { $Servers += $S } }
            }
            $L.Add('Configured DNS servers: ' + $(if ($Servers.Count) { $Servers -join ', ' } else { '(none)' }))

            Say '2/2 Testing each DNS server...'
            $Bad = 0
            foreach ($S in @($Servers + @('8.8.8.8', '1.1.1.1') | Select-Object -Unique)) {
                $Works = $false
                try { [void](Resolve-DnsName -Name 'google.com' -Server $S -Type A -DnsOnly -ErrorAction Stop); $Works = $true } catch { }
                $L.Add(('DNS server {0}: {1}' -f $S, $(if ($Works) { 'answers' } else { 'NO answer' })))
                if (-not $Works -and ($Servers -contains $S)) { $Bad++ }
            }

            $L.Add('')
            if ($Bad -gt 0) { $L.Add('Diagnosis: a configured DNS server is not answering. Change the DNS in Network Tools to 8.8.8.8 / 1.1.1.1.'); $Ok = $false }
            else            { $L.Add('Diagnosis: the DNS servers answer. If the site still fails, use Network Tools > Flush DNS Cache.') }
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
                foreach ($F in @(Get-TreeFiles $Dir | Where-Object { $_.LastWriteTime -lt $Cutoff })) {
                    $Len = $F.Length
                    try { Remove-Item -LiteralPath $F.FullName -Force -ErrorAction Stop; $Freed += $Len } catch { }
                }
            }
            $L.Add(('Temporary files removed: {0} MB' -f [math]::Round($Freed / 1MB, 1)))

            Say '3/3 Measuring other big folders...'
            foreach ($Item in @(@('Windows Update download cache', (Join-Path $env:SystemRoot 'SoftwareDistribution\Download')), @('Downloads folder', (Join-Path $env:USERPROFILE 'Downloads')))) {
                $Size = [int64]0
                if (Test-Path -LiteralPath $Item[1]) {
                    foreach ($F in @(Get-TreeFiles $Item[1])) { $Size += $F.Length }
                }
                $L.Add(('{0}: {1} MB' -f $Item[0], [math]::Round($Size / 1MB, 0)))
            }
            $L.Add('')
            $L.Add('Next: empty the Recycle Bin and use Maintenance > Clean browser cache / Windows Update cache if more space is needed.')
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

        'printer' {
            Say '1/3 Checking the Print Spooler service...'
            $Spool = Get-Service -Name Spooler -ErrorAction SilentlyContinue
            if ($null -eq $Spool) {
                $L.Add('Print Spooler service was not found.')
                $Ok = $false
            }
            else {
                $L.Add(('Print Spooler before: {0} (startup: {1})' -f $Spool.Status, $Spool.StartType))
                try {
                    if ($Spool.Status -ne 'Running') { Start-Service -Name Spooler -ErrorAction Stop; $L.Add('Print Spooler: started') }
                    else { Restart-Service -Name Spooler -Force -ErrorAction Stop; $L.Add('Print Spooler: restarted') }
                }
                catch { $L.Add('Could not restart Print Spooler: ' + $_.Exception.Message); $Ok = $false }
            }

            Say '2/3 Counting queued spool files...'
            $SpoolDir = Join-Path ([string]$env:SystemRoot) 'System32\spool\PRINTERS'
            $Queued = @(Get-ChildItem -LiteralPath $SpoolDir -File -Force -ErrorAction SilentlyContinue).Count
            $L.Add(('Spool files waiting in queue: {0}' -f $Queued))

            Say '3/3 Checking installed printers...'
            $Printers = @(Get-CimInstance Win32_Printer -ErrorAction SilentlyContinue)
            if ($Printers.Count -eq 0) { $L.Add('No printers are installed.') }
            foreach ($P in $Printers) {
                $Tag = ''; if ($P.Default) { $Tag = ' [default]' }
                $State = 'OK'; if ($P.WorkOffline) { $State = 'Offline' }
                $L.Add(('Printer {0}{1}: {2}' -f $P.Name, $Tag, $State))
            }
            $L.Add('')
            $L.Add('Next: if jobs remain stuck, use Printer Management > Clear Print Queue or Fix Error 0x0000011b.')
        }

        'winupdate' {
            Say '1/3 Checking Windows Update services...'
            foreach ($SName in @('wuauserv', 'bits', 'cryptSvc')) {
                $Svc = Get-Service -Name $SName -ErrorAction SilentlyContinue
                if ($null -eq $Svc) { $L.Add(('{0}: not found' -f $SName)); continue }
                $L.Add(('{0}: {1} (startup: {2})' -f $SName, $Svc.Status, $Svc.StartType))
                if ($Svc.Status -ne 'Running' -and $Svc.StartType -ne 'Disabled') {
                    try { Start-Service -Name $SName -ErrorAction Stop; $L.Add(('  started {0}' -f $SName)) }
                    catch { $L.Add(('  could not start {0}: {1}' -f $SName, $_.Exception.Message)); $Ok = $false }
                }
            }

            Say '2/3 Checking pending reboot flags...'
            $CbsPending = Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
            $WuPending  = Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
            $L.Add(('Pending CBS reboot: {0}' -f $CbsPending))
            $L.Add(('Pending Windows Update reboot: {0}' -f $WuPending))
            if ($CbsPending -or $WuPending) { $L.Add('Advice: restart Windows before retrying updates.') }

            Say '3/3 Measuring Windows Update download cache...'
            $DlPath = Join-Path ([string]$env:windir) 'SoftwareDistribution\Download'
            $DlSize = [int64]0
            if (Test-Path -LiteralPath $DlPath) {
                foreach ($F in @(Get-TreeFiles $DlPath)) { $DlSize += $F.Length }
            }
            $L.Add(('Download cache size: {0} MB' -f [math]::Round($DlSize / 1MB, 1)))
            $L.Add('')
            $L.Add('Next: if updates stay stuck, use Cleanup & Repair > Reset Windows Update or DISM + SFC.')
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
    try { $SerialInfo = Get-DeviceSerialInfo; AddRow $System 'Serial number' $SerialInfo.Serial; AddRow $System 'Serial source' $SerialInfo.Note; foreach ($Ln in @(Get-MonitorLines @(Get-MonitorInfo) -Short)) { AddRow $System 'Monitor' $Ln } } catch { if ($Bios) { AddRow $System 'Serial number' $Bios.SerialNumber } }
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
        $Mbps = [math]::Round((($Data.Length * 8) / 1000000) / $Watch.Elapsed.TotalSeconds, 1)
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

        'monitors' {
            Write-Sink $Sink '  > Reading monitor information (EDID)...'
            $Mons = @(Get-MonitorInfo)
            return New-OpResult $true ('{0} monitor(s) found.' -f $Mons.Count) ((Get-MonitorLines $Mons) -join "`r`n")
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
    $Url    = ([string]$A.Url).Trim().TrimEnd('/')
    $Online = ($Url.Length -gt 0)

    if (-not $Online -and [string]::IsNullOrWhiteSpace($Folder)) { return New-OpResult $false 'No update folder or online address is set.' }

    # Online mode: https only (the check is repeated after redirects), size-limited, no credentials are ever sent.
    $Allowed = '^https://[^/\s:@]+(:\d+)?(/\S*)?$'
    if ($A.AllowInsecure -eq $true) { $Allowed = '^https?://[^/\s:@]+(:\d+)?(/\S*)?$' }
    if ($Online -and $Url -notmatch $Allowed) { return New-OpResult $false 'The update address must start with https://' }

    $WebGet = {
        param([string]$Address, [int]$MaxBytes, [string]$ToFile)

        try { [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12 } catch { }

        $Req = [System.Net.HttpWebRequest]::Create($Address)
        $Req.Method = 'GET'
        $Req.Timeout = 20000
        $Req.ReadWriteTimeout = 30000
        $Req.AllowAutoRedirect = $true
        $Req.MaximumAutomaticRedirections = 4
        $Req.UserAgent = 'ITHelpDeskPro-Updater'

        $Resp = $Req.GetResponse()
        try {
            if ($Resp.ResponseUri.Scheme -ne 'https' -and $A.AllowInsecure -ne $true) { throw 'The server redirected to a non-https address. Refused.' }
            if ($Resp.ContentLength -gt $MaxBytes) { throw 'The file on the server is larger than allowed.' }

            $In = $Resp.GetResponseStream()
            $Out = $null
            if ($ToFile) { $Out = [System.IO.File]::Create($ToFile) } else { $Out = New-Object System.IO.MemoryStream }
            try {
                $Buf = New-Object byte[] 81920
                $Total = 0
                while (($N = $In.Read($Buf, 0, $Buf.Length)) -gt 0) {
                    $Total += $N
                    if ($Total -gt $MaxBytes) { throw 'The file on the server is larger than allowed.' }
                    $Out.Write($Buf, 0, $N)
                }
                if ($ToFile) { return $Total }
                return [System.Text.Encoding]::UTF8.GetString($Out.ToArray())
            }
            finally { $Out.Dispose(); $In.Dispose() }
        }
        finally { $Resp.Close() }
    }

    switch ([string]$A.Task) {

        'check' {
            $Notes = ''

            if ($Online) {
                try { $Remote = ([string](& $WebGet ($Url + '/version.txt') 64 '')).Trim() }
                catch { return New-OpResult $false ('Could not read the online version: ' + $_.Exception.Message) }

                if ($Remote -notmatch '^\d+(\.\d+){1,3}$') { return New-OpResult $false ('The online version.txt does not contain a version number.') }

                try { $Notes = ([string](& $WebGet ($Url + '/notes.txt') 4096 '')).Trim() } catch { $Notes = '' }
                $Notes = ($Notes -replace '[^\P{Cc}\r\n\t]', '')

                return New-OpResult $true ('Version online: ' + $Remote) $Notes $Remote
            }

            $VerFile = Join-Path $Folder 'version.txt'
            if (-not (Test-Path -LiteralPath $VerFile)) { return New-OpResult $false ('version.txt was not found in: ' + $Folder) }

            $Remote = ([System.IO.File]::ReadAllText($VerFile)).Trim()
            if ($Remote -notmatch '^\d+(\.\d+){1,3}$') { return New-OpResult $false ('version.txt does not contain a version number: ' + $Remote) }

            $NotesFile = Join-Path $Folder 'notes.txt'
            if (Test-Path -LiteralPath $NotesFile) { try { $Notes = ([System.IO.File]::ReadAllText($NotesFile)).Trim() } catch { } }

            return New-OpResult $true ('Version on the update folder: ' + $Remote) $Notes $Remote
        }

        'download' {
            $HashFile = ''

            if ($Online) {
                $FileName = [System.IO.Path]::GetFileName([string]$A.File)
                if ($FileName -notmatch '^[A-Za-z0-9][A-Za-z0-9\.\-_]{0,100}\.exe$') { return New-OpResult $false 'The update file name is not valid.' }

                $HashFile = ([string]$A.Dest) + '.sha256'
                try {
                    Write-Sink $Sink '  > Downloading the update...'
                    [void](& $WebGet ($Url + '/' + $FileName) 300MB ([string]$A.Dest))
                    [System.IO.File]::WriteAllText($HashFile, [string](& $WebGet ($Url + '/' + $FileName + '.sha256') 4096 ''))
                }
                catch {
                    Remove-Item -LiteralPath ([string]$A.Dest) -Force -ErrorAction SilentlyContinue
                    Remove-Item -LiteralPath $HashFile -Force -ErrorAction SilentlyContinue
                    return New-OpResult $false ('Update download failed: ' + $_.Exception.Message)
                }

                if ((Get-Item -LiteralPath ([string]$A.Dest)).Length -lt 100KB) {
                    Remove-Item -LiteralPath ([string]$A.Dest) -Force -ErrorAction SilentlyContinue
                    Remove-Item -LiteralPath $HashFile -Force -ErrorAction SilentlyContinue
                    return New-OpResult $false 'The update file looks too small to be valid.'
                }
                $Size = (Get-Item -LiteralPath ([string]$A.Dest)).Length
            }
            else {
                $Source = Join-Path $Folder ([string]$A.File)
                if (-not (Test-Path -LiteralPath $Source)) { return New-OpResult $false ('Update file not found: ' + $Source) }

                $Size = (Get-Item -LiteralPath $Source).Length
                if ($Size -lt 100KB) { return New-OpResult $false 'The update file looks too small to be valid.' }

                Write-Sink $Sink ('  > Copying the update ({0} MB)...' -f [math]::Round($Size / 1MB, 1))
                Copy-Item -LiteralPath $Source -Destination ([string]$A.Dest) -Force -ErrorAction Stop

                if ((Get-Item -LiteralPath ([string]$A.Dest)).Length -ne $Size) { return New-OpResult $false 'The copied file is not complete. Try again.' }

                $HashFile = $Source + '.sha256'
            }

            # Integrity check: a <exe name>.sha256 file (written by Publish-Update.ps1) must sit next to the update.
            # The hash is computed on the LOCAL copy, so the file cannot change between check and install.
            if (-not (Test-Path -LiteralPath $HashFile)) {
                Remove-Item -LiteralPath ([string]$A.Dest) -Force -ErrorAction SilentlyContinue
                return New-OpResult $false ('Update refused: the hash file was not found (' + $HashFile + '). Publish the update again with Publish-Update.ps1.')
            }

            $Expected = ''
            try {
                $HashText = ([System.IO.File]::ReadAllText($HashFile)).Trim()
                $Token = @($HashText -split '\s+')[0]
                if ($Token -match '^[0-9a-fA-F]{64}$') { $Expected = $Token.ToLowerInvariant() }
            } catch { }

            if ($Online) { Remove-Item -LiteralPath $HashFile -Force -ErrorAction SilentlyContinue }

            if ($Expected.Length -eq 0) {
                Remove-Item -LiteralPath ([string]$A.Dest) -Force -ErrorAction SilentlyContinue
                return New-OpResult $false 'Update refused: the hash file is not valid (it must start with a 64-character SHA256 hash).'
            }

            $Sha = [System.Security.Cryptography.SHA256]::Create()
            $Stream = $null
            try {
                $Stream = [System.IO.File]::OpenRead([string]$A.Dest)
                $Actual = ([System.BitConverter]::ToString($Sha.ComputeHash($Stream))).Replace('-', '').ToLowerInvariant()
            }
            finally {
                if ($null -ne $Stream) { $Stream.Dispose() }
                $Sha.Dispose()
            }

            if ($Actual -ne $Expected) {
                Remove-Item -LiteralPath ([string]$A.Dest) -Force -ErrorAction SilentlyContinue
                return New-OpResult $false ('Update refused: the file does not match its SHA256 hash. It may be damaged or changed. Nothing was installed.' + "`n" + 'Expected: ' + $Expected + "`n" + 'Actual:   ' + $Actual)
            }

            Write-Sink $Sink ('  > SHA256 verified: ' + $Actual)
            return New-OpResult $true 'Update downloaded and verified.' '' ([string]$A.Dest)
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
                finally { try { $Client.Close() } catch { }; try { $Client.Dispose() } catch { } }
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

    if ($null -ne $script:UI.txtStatus) { $script:UI.txtStatus.Text = (Get-UiString $Text) }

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
    $Text = Get-UiString $Text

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

    $Text = Get-UiString $Text
    $Title = Get-UiString $Title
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
    $Message = Get-UiString $Message
    $Title = Get-UiString $Title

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

    Show-AppMessage ("'{0}' needs Administrator rights.`n`nUse 'Restart as Administrator' at the top of the window." -f (Get-UiString $Action)) 'Administrator required' 'Warning'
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

    $Dialog = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader ([xml](ConvertTo-ArXaml $DialogXaml.OuterXml))))
    $Dialog.Title = Get-UiString $Title
    $Dialog.Owner = $script:Window
    if ($script:LangCode -eq 'ar') { $Dialog.FlowDirection = [System.Windows.FlowDirection]::RightToLeft }

    $Label  = $Dialog.FindName('lblPrompt'); $Label.Text = Get-UiString $Prompt
    $Pw1    = $Dialog.FindName('pw1')
    $Pw2    = $Dialog.FindName('pw2')
    $ErrorL = $Dialog.FindName('lblError')
    $Ok     = $Dialog.FindName('btnOk')

    $Ok.Add_Click({
        if ($Pw1.Password.Length -lt 1) { $ErrorL.Text = Get-UiString 'Enter a password.'; return }
        if ($Pw1.Password -ne $Pw2.Password) { $ErrorL.Text = Get-UiString 'The passwords do not match.'; return }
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
    foreach ($Name in $script:DeviceTesterHelperNames) { $Names.Add($Name) }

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

    $Title = Get-UiString $Title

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
    $script:UI.txtMonitor.Text  = [string]$Data.Monitor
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
        -Buttons @('btnDiagnostics') -StatusText 'Running system diagnostics...'

    if (-not $Started) { $script:UI.txtDiagnostics.AppendText("Diagnostics are already running.`r`n") }
}

function Copy-OutputText {
    param([string]$BoxName)
    try {
        if (-not $script:UI.ContainsKey($BoxName)) { return }
        $Text = [string]$script:UI[$BoxName].Text
        if ([string]::IsNullOrEmpty($Text)) { Set-Status 'Nothing to copy.'; return }
        [System.Windows.Clipboard]::SetText($Text)
        Set-Status 'Output copied to the clipboard.'
    }
    catch { Set-Status ('Could not copy: ' + $_.Exception.Message) }
}

function Copy-DiagnosticsText {
    Copy-OutputText 'txtDiagnostics'
}

$script:LogView = $null

# ---- 8.1a Quick fixes ----

$script:Playbooks = @(
    [pscustomobject]@{ Id = 'internet';  Name = 'No or slow internet';            Desc = 'Checks the adapter, router, internet and DNS and gives a diagnosis.'; Admin = $false },
    [pscustomobject]@{ Id = 'dns';       Name = 'Websites do not open (DNS)';     Desc = 'Tests every DNS server (read only).';                                                 Admin = $false },
    [pscustomobject]@{ Id = 'wifi';      Name = 'Wi-Fi will not connect';         Desc = 'Reads the Wi-Fi state, restarts the WLAN service and checks the adapter.';              Admin = $true  },
    [pscustomobject]@{ Id = 'printer';   Name = 'Printer not printing';           Desc = 'Checks and restarts Print Spooler, counts queued files and lists printer states.';    Admin = $true  },
    [pscustomobject]@{ Id = 'winupdate'; Name = 'Windows Update stuck';           Desc = 'Checks update services, pending reboot flags and the download cache size.';           Admin = $true  },
    [pscustomobject]@{ Id = 'slowpc';    Name = 'PC is slow';                     Desc = 'Reports uptime, memory, heaviest programs, disk space and startup programs (read only).'; Admin = $false },
    [pscustomobject]@{ Id = 'diskfull';  Name = 'Disk almost full';               Desc = 'Cleans temporary files older than 2 days and shows the big folders.';                  Admin = $true  },
    [pscustomobject]@{ Id = 'audio';     Name = 'No sound';                       Desc = 'Restarts the Windows Audio services and lists the sound devices.';                     Admin = $true  }
)

$script:FixButtons = @('btnFixRun')
$script:LastFix = $null

function Update-FixList {
    $script:UI.dgFixes.ItemsSource = ConvertTo-DataView @($script:Playbooks | ForEach-Object { [pscustomobject]@{ Id = $_.Id; Name = (Get-UiString ([string]$_.Name)); Desc = (Get-UiString ([string]$_.Desc)) } }) @('Id', 'Name', 'Desc')
}

function Start-QuickFix {
    $Row = Get-SelectedRow 'dgFixes'
    if ($null -eq $Row) { Show-AppMessage 'Select a problem from the list first.' 'Quick fixes' 'Information'; return }

    Start-QuickFixById ([string]$Row['Id'])
}

function Start-QuickFixById {
    param([string]$Id, [switch]$GoToPage)

    $Fix = $script:Playbooks | Where-Object { $_.Id -eq $Id } | Select-Object -First 1
    if ($null -eq $Fix) { return }

    if ($Fix.Admin -and -not (Test-AdminOrWarn $Fix.Name)) { return }
    $Question = Get-UiString ("Run this fix?`n`n{0}`n{1}" -f $Fix.Name, $Fix.Desc)
    $Note = ''
    if ($Fix.Id -eq 'diskfull') { $Note = Get-OtherUserNote }
    if ($Note) { $Question += "`n`n" + $Note }
    if (-not (Confirm-AppAction $Question 'Quick fix' -Force:([bool]$Note))) { return }

    $script:LastFix = $Fix
    if ($GoToPage) { Show-AppPage 'Fixes' }

    [void](Invoke-AppTask -Name 'QuickFix' -Worker 'Invoke-WorkerPlaybook' -Box 'txtFixOutput' -Title $Fix.Name `
        -Arguments @{ Id = $Fix.Id; Name = $Fix.Name } -Buttons $script:FixButtons -Group 'Fix')
}

function Add-FixToLog {
    if ($null -eq $script:LastFix) { Show-AppMessage 'Run a quick fix first.' 'Quick fixes' 'Information'; return }

    $script:UI.txtLogIssue.Text  = [string]$script:LastFix.Name
    $script:UI.txtLogAction.Text = Get-UiString ('Ran the quick fix "{0}" (see the result in IT Help Desk Pro).' -f $script:LastFix.Name)
    $script:UI.rbLogDone.IsChecked = $true
    Show-AppPage 'Log'
    Set-Status 'The fix was copied to the Service Log form. Press Add Entry to save it.'
}

# ---- 8.1b Service log and device report ----

$script:LogButtons = @('btnReportGenerate', 'btnInventory', 'btnDtQuick', 'btnDtStandard', 'btnDtFull', 'btnDtGuided')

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

function Start-InventoryReport {
    # The user name field (pre-filled from the Windows profile, editable) names the report files.
    $UserName = ([string]$script:UI.txtInvUser.Text).Trim()
    if (-not $UserName) { $UserName = [string]$env:USERNAME; $script:UI.txtInvUser.Text = $UserName }

    $Folder = Join-Path (Get-AppStoragePaths).Base 'Inventory'
    try { if (-not (Test-Path -LiteralPath $Folder)) { [void](New-Item -ItemType Directory -Path $Folder -Force -ErrorAction Stop) } }
    catch { Show-AppMessage ('The inventory folder could not be created: ' + $_.Exception.Message); return }

    $Files = Get-InventoryFilePaths -Folder $Folder -UserName $UserName
    $ReportArgs = @{
        Path     = $Files.Html
        CsvPath  = $Files.Csv
        XlsxPath = $Files.Xlsx
        UserName = $UserName
        Date     = (Get-Date -Format 'yyyy-MM-dd HH:mm')
        Client   = $UserName
        Tech     = ([string]$script:UI.txtLogTech.Text).Trim()
        LogoB64  = (Get-LogoBase64)
    }

    $Started = Invoke-AppTask -Name 'Inventory' -Worker 'Invoke-WorkerInventory' -Box 'txtLogOutput' -Title 'Full device inventory' `
        -Arguments $ReportArgs -Buttons $script:LogButtons -Group 'Log' `
        -After { param($Result, $Extra) if ($Result.Ok -and $Result.Data) { Open-PathExternal ([string]$Result.Data) } }

    if ($Started) { Show-AppPage 'Log' }
}

function Get-DtFolder {
    $F = Join-Path (Get-AppStoragePaths).Base 'DeviceTests'
    if (-not (Test-Path -LiteralPath $F)) { [void](New-Item -ItemType Directory -Path $F -Force -ErrorAction Stop) }
    return $F
}

function Start-DeviceTest {
    param([string]$Level = 'Standard')

    try { $Folder = Get-DtFolder } catch { Show-AppMessage ('The device test folder could not be created: ' + $_.Exception.Message); return }
    $Cancel = Join-Path $Folder 'cancel.flag'
    if (Test-Path -LiteralPath $Cancel) { Remove-Item -LiteralPath $Cancel -Force -ErrorAction SilentlyContinue }

    $Claims = @{ CpuText = ([string]$script:UI.txtDtCpu.Text).Trim(); RamGB = ([string]$script:UI.txtDtRam.Text).Trim(); DiskGB = ([string]$script:UI.txtDtDisk.Text).Trim() }
    $TestArgs = @{ Level = $Level; Claims = $Claims; StatePath = (Join-Path $Folder 'state.json'); CancelPath = $Cancel; TempFolder = $Folder; AppRoot = $script:AppRoot }
    $Tech = ([string]$script:UI.txtLogTech.Text).Trim()
    $Lang = 'en'; try { if ([string]$script:Settings.Language -eq 'ar') { $Lang = 'ar' } } catch { }

    $Started = Invoke-AppTask -Name 'DeviceTester' -Worker 'Invoke-WorkerDeviceTester' -Box 'txtLogOutput' -Title ('Device Tester (' + $Level + ')') `
        -Arguments $TestArgs -Buttons $script:LogButtons -Group 'Log' -Extra @{ Folder = $Folder; Tech = $Tech; Lang = $Lang } `
        -After {
            param($Result, $Extra)
            if (-not $Result.Data -or -not $Result.Data.Results) { return }
            $script:DtLastData = $Result.Data
            Write-DtReport -Data $Result.Data -Folder ([string]$Extra.Folder) -Tech ([string]$Extra.Tech) -Lang ([string]$Extra.Lang)
        }
    if ($Started) { Show-AppPage 'Log' }
}

function Get-DtLang {
    $L = 'en'; try { if ([string]$script:Settings.Language -eq 'ar') { $L = 'ar' } } catch { }
    return $L
}

function Write-DtReport {
    param($Data, [string]$Folder, [string]$Tech = '', [string]$Lang = 'en')

    try {
        $Model = Get-DtReportModel -Data $Data -Tech $Tech -LogoB64 (Get-LogoBase64) -Computer $env:COMPUTERNAME -Lang $Lang
        $Files = Get-InventoryFilePaths -Folder $Folder -UserName ('DeviceTest_' + $env:COMPUTERNAME)
        [System.IO.File]::WriteAllText($Files.Html, (ConvertTo-InventoryHtml $Model), (New-Object System.Text.UTF8Encoding($true)))
        ConvertTo-InventoryXlsx -Model $Model -Path $Files.Xlsx
        [void](Save-DtResultsJson -Folder $Folder -Data $Data -Verdict $Model.Verdict)
        Add-Output 'txtLogOutput' ('VERDICT: ' + $Model.Verdict.Verdict)
        foreach ($Rs in $Model.Verdict.Reasons) { Add-Output 'txtLogOutput' ('  - ' + $Rs) }
        Open-PathExternal $Files.Html
    }
    catch { Add-Output 'txtLogOutput' ('The tests finished but the report could not be written: ' + $_.Exception.Message) }
}

function Start-DtGuided {
    # Hands-on tests (windows on this thread). They are added to the last automatic run, or make a run of their own.
    try { $Folder = Get-DtFolder } catch { Show-AppMessage ('The device test folder could not be created: ' + $_.Exception.Message); return }
    Show-AppMessage 'Guided hands-on tests: physical inspection, keyboard, screen, touchpad, speakers, microphone, camera and ports. You can skip any step. A skipped step is reported as not tested, never as a pass.'
    $New = @(Invoke-DtGuidedChecks)
    $Data = $script:DtLastData
    if ($null -eq $Data) { $Data = [pscustomobject]@{ Results = @(); Facts = $null; IsLaptop = (Get-DtIsLaptop); Level = 'Standard'; Cancelled = $false } }
    $Areas = @($New | ForEach-Object { [string]$_.Area } | Sort-Object -Unique)
    $Keep = @($Data.Results | Where-Object { $Areas -notcontains [string]$_.Area })
    $Merged = [pscustomobject]@{ Results = @($Keep + $New); Facts = $Data.Facts; IsLaptop = $Data.IsLaptop; Level = $Data.Level; Cancelled = $Data.Cancelled }
    $script:DtLastData = $Merged
    Write-DtReport -Data $Merged -Folder $Folder -Tech ([string]$script:UI.txtLogTech.Text).Trim() -Lang (Get-DtLang)
}

function Show-DtCompare {
    try { $Folder = Get-DtFolder } catch { Show-AppMessage ('The device test folder could not be created: ' + $_.Exception.Message); return }
    $Pick = {
        param([string]$Title)
        $D = New-Object Microsoft.Win32.OpenFileDialog
        $D.Title = $Title; $D.InitialDirectory = $Folder; $D.Filter = 'Saved device tests (DeviceTest_*.json)|DeviceTest_*.json|All JSON|*.json'
        if ($D.ShowDialog()) { return [string]$D.FileName }
        return ''
    }
    $F1 = & $Pick 'Choose the EARLIER saved test'
    if (-not $F1) { return }
    $F2 = & $Pick 'Choose the LATER saved test'
    if (-not $F2) { return }
    try {
        $A = Get-Content -LiteralPath $F1 -Raw -Encoding UTF8 | ConvertFrom-Json
        $B = Get-Content -LiteralPath $F2 -Raw -Encoding UTF8 | ConvertFrom-Json
        $Model = Get-DtCompareModel -Before $A -After $B -LogoB64 (Get-LogoBase64) -Computer $env:COMPUTERNAME
        $Out = Join-Path $Folder ('Compare_' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.html')
        [System.IO.File]::WriteAllText($Out, (ConvertTo-InventoryHtml $Model), (New-Object System.Text.UTF8Encoding($true)))
        Open-PathExternal $Out
    }
    catch { Show-AppMessage ('The two tests could not be compared: ' + $_.Exception.Message) }
}

function Stop-DeviceTest {
    try { [System.IO.File]::WriteAllText((Join-Path (Get-DtFolder) 'cancel.flag'), 'stop'); Add-Output 'txtLogOutput' 'Stop requested. The test ends at the next safe point.' }
    catch { Show-AppMessage ('Could not request a stop: ' + $_.Exception.Message) }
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

$script:NetCmdButtons = @('btnNetTracert', 'btnNetPing4', 'btnNetPing6', 'btnNetTracert4', 'btnNetTracert6', 'btnNetTracert6Dns', 'btnNetIpconfig', 'btnNetArp', 'btnNetRoute', 'btnNetNetstat')

function Start-AdapterScan {
    $script:UI.txtNetworkAdapters.Text = Get-UiString 'Loading network adapters...'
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

$script:HwButtons = @('btnHwProblems', 'btnHwDriverBackup', 'btnHwBattery', 'btnHwSoftware', 'btnHwErrors', 'btnHwMonitors')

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
    else            { $script:UI.txtDomainInfo.Text = Get-UiString ('Unable to read domain information:' + "`r`n" + $Result.Message) }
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
    $script:UI.txtDomainInfo.Text = Get-UiString 'Loading domain information...'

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
            Name        = (Get-UiString ([string]$Item.name))
            Status      = $Status
            Description = (Get-UiString ([string]$Item.desc))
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

    $Names = @($Items | Select-Object -First 15 | ForEach-Object { '- ' + (Get-UiString ([string]$_.name)) })
    if ($Items.Count -gt 15) { $Names += ('... and {0} more' -f ($Items.Count - 15)) }

    $Caution = @($Items | Where-Object { $_.group -eq 'Advanced' -or $_.group -eq 'Debloat' }).Count

    $Verb = 'Apply'
    if ($Mode -eq 'undo') { $Verb = 'Undo' }

    $Text = "{0} {1} item(s)?`n`n{2}" -f $Verb, $Items.Count, ($Names -join "`n")
    if ($Caution -gt 0 -and $Mode -ne 'undo') { $Text += "`n`n" + (Get-UiString ('{0} item(s) are in the Advanced / Remove Apps groups and change deeper parts of Windows. A restart may be needed.' -f $Caution)) }

    if (($Items | ConvertTo-Json -Depth 6) -match 'HKCU|Env:(LocalAppData|AppData|OneDrive|UserProfile)') {
        $Note = Get-OtherUserNote
        if ($Note) { $Text += "`n`n" + $Note }
    }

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
            $All += [pscustomobject]@{ id = [string]$L.id; name = [string]$L.name; cat = 'My Programs'; desc = [string]$L.desc; icon = [string]$L.icon }
        }
    }
    catch { Write-AppLog -Level WARN -Source 'Programs' -Message $_.Exception.Message }

    return $All
}

function ConvertTo-IconBase64 {
    # picture or program (.exe/.dll/.ico) -> 48x48 PNG as base64 (optional icon of a local program)
    param([string]$Path)

    Add-Type -AssemblyName System.Drawing
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Icon file not found: $Path" }

    $Ext = [IO.Path]::GetExtension($Path).ToLowerInvariant()
    $Source = $null
    $Icon = $null

    if ($Ext -eq '.exe' -or $Ext -eq '.dll' -or $Ext -eq '.ico') {
        $Icon = [System.Drawing.Icon]::ExtractAssociatedIcon($Path)
        if ($null -eq $Icon) { throw 'No icon could be read from that file.' }
        $Source = $Icon.ToBitmap()
    }
    else {
        $Bytes = [System.IO.File]::ReadAllBytes($Path)
        $Source = [System.Drawing.Image]::FromStream((New-Object System.IO.MemoryStream (, $Bytes)))
    }

    $Bmp = New-Object System.Drawing.Bitmap 48, 48
    $G = [System.Drawing.Graphics]::FromImage($Bmp)
    $G.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $G.Clear([System.Drawing.Color]::Transparent)
    $Scale = [Math]::Min(44.0 / $Source.Width, 44.0 / $Source.Height)
    $W = [int][Math]::Max(1, [Math]::Round($Source.Width * $Scale))
    $H = [int][Math]::Max(1, [Math]::Round($Source.Height * $Scale))
    $G.DrawImage($Source, [int]((48 - $W) / 2), [int]((48 - $H) / 2), $W, $H)
    $G.Dispose()

    $Out = New-Object System.IO.MemoryStream
    $Bmp.Save($Out, [System.Drawing.Imaging.ImageFormat]::Png)
    $Result = [Convert]::ToBase64String($Out.ToArray())

    $Out.Dispose(); $Bmp.Dispose(); $Source.Dispose()
    if ($null -ne $Icon) { $Icon.Dispose() }
    return $Result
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
    <TextBox x:Name="dDesc" Height="30" Margin="0,0,0,10"/>
    <TextBlock Text="Icon (optional: .png / .ico / .jpg or a program .exe to take its icon)" Margin="0,0,0,4"/>
    <DockPanel Margin="0,0,0,14">
      <Button x:Name="dIconBrowse" Content="Browse..." Width="90" Height="30" DockPanel.Dock="Right" Margin="8,0,0,0"/>
      <TextBox x:Name="dIcon" Height="30"/>
    </DockPanel>
    <CheckBox x:Name="dCopy" IsChecked="True" Foreground="#E6EAF2" Margin="0,0,0,6" Content="Keep a copy of the installer inside the program's Data folder (works even if the original file is moved or deleted)"/>
    <CheckBox x:Name="dCopyDir" IsChecked="False" Foreground="#E6EAF2" Margin="0,0,0,14" Content="Copy the whole folder of the installer (for installers with extra files, e.g. Office / AutoCAD)"/>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
      <Button x:Name="dOk" Content="Save" Width="100" Height="32" Margin="0,0,8,0" IsDefault="True"/>
      <Button x:Name="dCancel" Content="Cancel" Width="100" Height="32" IsCancel="True"/>
    </StackPanel>
  </StackPanel>
</Window>
'@
    $Win = [System.Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader ([xml](ConvertTo-ArXaml $Xaml))))
    if ($null -ne $script:Window) { $Win.Owner = $script:Window }
    if ($script:LangCode -eq 'ar') { $Win.FlowDirection = [System.Windows.FlowDirection]::RightToLeft }

    $Name = $Win.FindName('dName'); $PathBox = $Win.FindName('dPath'); $ArgBox = $Win.FindName('dArgs'); $DescBox = $Win.FindName('dDesc'); $IconBox = $Win.FindName('dIcon'); $CopyBox = $Win.FindName('dCopy'); $CopyDirBox = $Win.FindName('dCopyDir')
    $Holder = @{ Value = $null }

    $Win.FindName('dBrowse').Add_Click({
        $D = New-Object Microsoft.Win32.OpenFileDialog
        $D.Title = Get-UiString 'Choose the installer'
        $D.Filter = Get-UiString 'Installers|*.exe;*.msi;*.bat;*.cmd|All files|*.*'
        if ($D.ShowDialog() -eq $true) {
            $PathBox.Text = $D.FileName
            if ($Name.Text.Trim() -eq '') { $Name.Text = [IO.Path]::GetFileNameWithoutExtension($D.FileName) }
        }
    }.GetNewClosure())

    $Win.FindName('dIconBrowse').Add_Click({
        $D = New-Object Microsoft.Win32.OpenFileDialog
        $D.Title = Get-UiString 'Choose an icon (optional)'
        $D.Filter = Get-UiString 'Icon sources|*.png;*.ico;*.jpg;*.jpeg;*.bmp;*.exe|All files|*.*'
        if ($D.ShowDialog() -eq $true) { $IconBox.Text = $D.FileName }
    }.GetNewClosure())

    $Win.FindName('dOk').Add_Click({
        if ($Name.Text.Trim() -eq '' -or $PathBox.Text.Trim() -eq '') {
            [void][System.Windows.MessageBox]::Show($Win, (Get-UiString 'Enter the name and choose the installer file.'), (Get-UiString 'Add Local Program'))
            return
        }
        $Holder.Value = @{ Name = $Name.Text.Trim(); Path = $PathBox.Text.Trim().Trim('"'); Args = $ArgBox.Text.Trim(); Desc = $DescBox.Text.Trim(); Icon = $IconBox.Text.Trim().Trim('"'); Copy = [bool]$CopyBox.IsChecked; CopyDir = [bool]$CopyDirBox.IsChecked }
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

    $StoredPath = $R.Path

    if ($R.Copy -or $R.CopyDir) {
        if (-not (Test-Path -LiteralPath $R.Path -PathType Leaf)) { Show-AppMessage ('Installer not found: ' + $R.Path) 'Add Local Program' 'Warning'; return }

        $SrcDir = Split-Path -Parent $R.Path
        if ($R.CopyDir) { $Bytes = (Get-ChildItem -LiteralPath $SrcDir -Recurse -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum }
        else { $Bytes = (Get-Item -LiteralPath $R.Path).Length }
        $MB = [Math]::Round([double]$Bytes / 1MB)

        if (-not (Confirm-AppAction ("Copy {0} MB into the program's Data folder?`n`nFrom: {1}" -f $MB, $(if ($R.CopyDir) { $SrcDir } else { $R.Path })) 'Add Local Program')) { return }

        $Dest = Join-Path (Join-Path (Get-AppStoragePaths).Base 'Installers') $Id
        try {
            $Old = $null
            if ($null -ne $script:Window) { $Old = $script:Window.Cursor; $script:Window.Cursor = [System.Windows.Input.Cursors]::Wait }
            [void](New-Item -ItemType Directory -Path $Dest -Force)
            if ($R.CopyDir) { Copy-Item -Path (Join-Path $SrcDir '*') -Destination $Dest -Recurse -Force -ErrorAction Stop }
            else { Copy-Item -LiteralPath $R.Path -Destination $Dest -Force -ErrorAction Stop }
            $StoredPath = Join-Path (Join-Path 'Installers' $Id) ([IO.Path]::GetFileName($R.Path))
        }
        catch {
            if (Test-Path -LiteralPath $Dest) { Remove-Item -LiteralPath $Dest -Recurse -Force -ErrorAction SilentlyContinue }
            Show-AppMessage ("The installer could not be copied, so nothing was added:`n{0}" -f $_.Exception.Message) 'Add Local Program' 'Warning'
            return
        }
        finally { if ($null -ne $script:Window) { $script:Window.Cursor = $Old } }
    }

    $Desc = $R.Desc
    if ($Desc -eq '') { $Desc = 'Local installer: ' + $StoredPath }

    $IconB64 = ''
    if ($R.Icon -ne '') {
        try { $IconB64 = ConvertTo-IconBase64 $R.Icon }
        catch { Show-AppMessage ("The icon could not be used and was skipped:`n{0}" -f $_.Exception.Message) 'Add Local Program' 'Warning' }
    }

    $Items += [pscustomobject]@{ id = $Id; name = $R.Name; path = $StoredPath; args = $R.Args; desc = $Desc; icon = $IconB64 }
    Write-LocalApps $Items
    Update-AppGrid
    Show-AppMessage ("'{0}' was added under the category 'My Programs'. Tick it and press Install Selected." -f $R.Name) 'Add Local Program' 'Information'
}

function Remove-LocalApp {
    Save-AppSelection
    $Ids = @($script:AppSelected.Keys | Where-Object { ([string]$_).StartsWith('local.') })

    if ($Ids.Count -eq 0) { Show-AppMessage "Tick one or more programs from the 'My Programs' category first." 'Remove Local Program' 'Information'; return }
    if (-not (Confirm-AppAction ("Remove {0} local program(s) from the list? (your original installer files are not deleted; copies kept inside the program's Data folder are)" -f $Ids.Count) 'Remove Local Program')) { return }

    try { $Items = @(Read-LocalApps) } catch { Show-AppMessage $_.Exception.Message 'Remove Local Program' 'Warning'; return }

    $Keep = @($Items | Where-Object { $Ids -notcontains [string]$_.id })
    Write-LocalApps $Keep

    # delete the copies kept inside the Data folder (never anything outside Data\Installers)
    $InstRoot = Join-Path (Get-AppStoragePaths).Base 'Installers'
    foreach ($Id in $Ids) {
        $Copy = Join-Path $InstRoot $Id
        if ((Test-Path -LiteralPath $Copy) -and $Id -match '^local\.[a-z0-9\-]+$') { Remove-Item -LiteralPath $Copy -Recurse -Force -ErrorAction SilentlyContinue }
    }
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
            Description = (Get-UiString ([string]$App.desc))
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
        -Arguments @{ Mode = $Mode; Ids = $Ids; Local = $LocalTable; AppRoot = [string]$script:AppRoot; DataRoot = [string](Get-AppStoragePaths).Base } -Buttons $script:AppButtons -Group 'Programs')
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

    $Question = Get-UiString "Remove the Office update-channel policy keys?`n`nClose Office apps first. Restart Windows afterwards, then run Office setup again."
    $Note = Get-OtherUserNote
    if ($Note) { $Question += "`n`n" + $Note }
    if (-not (Confirm-AppAction $Question 'Confirm Office fix' -Force:([bool]$Note))) { return }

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

    $Question = Get-UiString $Label
    $Note = Get-OtherUserNote
    if ($Note) { $Question += "`n`n" + $Note }
    if (-not (Confirm-AppAction $Question 'Confirm Outlook change' -Force:([bool]$Note))) { return }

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
        $Button.Content = Get-UiString ([string]$Item.name)
        $Button.Tag     = [string]$Item.cmd
        $Button.Height  = 32
        $Button.Margin  = New-Object System.Windows.Thickness(0, 0, 8, 8)
        $Button.Padding = New-Object System.Windows.Thickness(14, 0, 14, 0)
        $Button.SetResourceReference([System.Windows.Controls.Control]::BackgroundProperty, 'BrushNeutral')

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

    try { $Saved = @(Read-AllCommands) }
    catch { return }

    if ($Saved.Count -eq 0) {
        $Hint = New-Object System.Windows.Controls.TextBlock
        $Hint.Text = Get-UiString 'No saved commands yet. Add one from the Custom Commands page and it will appear here.'
        $Hint.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, 'BrushLabel')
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

    Restore-CommandMirror 'CustomCommands.json' $File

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
    Save-CommandMirror 'CustomCommands.json' $Json
}

function Update-CommandList {
    try { $Saved = @(Read-AllCommands) }
    catch { Set-Status $_.Exception.Message; return }

    $Rows = foreach ($Item in @($Saved | Sort-Object Name)) {
        $Line = (([string]$Item.Code) -replace '\s+', ' ').Trim()
        if ($Line.Length -gt 120) { $Line = $Line.Substring(0, 117) + '...' }

        [pscustomobject]@{ Name = [string]$Item.Name; Preview = $Line; Saved = [string]$Item.Saved; Source = [string]$Item.Source }
    }

    $script:UI.dgCommands.ItemsSource = ConvertTo-DataView $Rows @('Name', 'Preview', 'Saved', 'Source')
    Update-TweakCommandButtons
}

function Get-SelectedCommand {
    $Row = Get-SelectedRow 'dgCommands'

    if ($null -eq $Row) {
        Show-AppMessage 'Select a saved command first.' 'Custom commands' 'Information'
        return $null
    }

    $Found = @(Read-AllCommands | Where-Object { [string]$_.Name -eq [string]$Row['Name'] })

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
        # A built-in that was deleted earlier comes back when its name is saved again; renaming a built-in hides the old name.
        $Hidden = @(Read-DeletedBuiltins | Where-Object { $_ -ne $Name })
        if ($script:EditingCommand -and $script:EditingCommand -ne $Name -and (Test-IsBuiltinName $script:EditingCommand)) { $Hidden += $script:EditingCommand }
        Write-DeletedBuiltins $Hidden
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

    # Always show the exact code before it runs, even when "Ask for confirmation" is switched off.
    if (-not (Confirm-AppAction ("Run '{0}' with {1}?`n`n{2}{3}" -f $Title, $Admin, $Shown, $Hint) 'Run custom command' -Force)) { return }

    # Audit line: who ran what, where, with which rights, plus a hash and the start of the code.
    $CodeHash = ''
    try {
        $Sha = [System.Security.Cryptography.SHA256]::Create()
        try { $CodeHash = ([System.BitConverter]::ToString($Sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Code)))).Replace('-', '').Substring(0, 16).ToLowerInvariant() }
        finally { $Sha.Dispose() }
    } catch { }
    $Flat = (($Code.Trim()) -replace '\s+', ' ')
    if ($Flat.Length -gt 200) { $Flat = $Flat.Substring(0, 200) + '...' }
    Write-AppLog -Source 'Commands' -Message ('Run: {0} | user {1}\{2} on {3} | admin={4} | sha256:{5} | code: {6}' -f $Title, $env:USERDOMAIN, $env:USERNAME, $env:COMPUTERNAME, $script:IsAdmin, $CodeHash, $Flat)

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
        Write-DeletedBuiltins @(Read-DeletedBuiltins | Where-Object { $Names -notcontains $_ })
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
        if (Test-IsBuiltinName ([string]$Item.Name)) { Write-DeletedBuiltins (@(Read-DeletedBuiltins) + [string]$Item.Name) }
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

    if ($Rows.Count -eq 0) { $script:UI.txtReportPreview.Text = Get-UiString ('No files in: ' + $Folder) }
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
$script:LangPatterns = $null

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

function Get-UiString {
    # Runtime text (messages, status line, dialogs, list contents): the Arabic text when the program is in Arabic and the table
    # knows it, otherwise the text unchanged. Table keys with {0} {1} ... are templates, so a message with a name or a number
    # inside is translated too. Never throws; unknown text stays as it is.
    param([string]$Text)

    if ($script:LangCode -ne 'ar' -or [string]::IsNullOrEmpty($Text)) { return $Text }
    try {
        $Table = Get-LangTable
        if ($Table.ContainsKey($Text)) { return [string]$Table[$Text] }
        if ($null -eq $script:LangPatterns) {
            $List = New-Object System.Collections.Generic.List[object]
            foreach ($Kv in $Table.GetEnumerator()) {
                $K = [string]$Kv.Key
                if ($K -notmatch '\{\d\}') { continue }
                $Parts = [regex]::Split([string]$K, '\{\d\}')
                $Rx = '^' + (($Parts | ForEach-Object { [regex]::Escape($_) }) -join '(.*?)') + '$'
                $List.Add([pscustomobject]@{ Prefix = [string]$Parts[0]; Rx = (New-Object System.Text.RegularExpressions.Regex ($Rx, [System.Text.RegularExpressions.RegexOptions]::Singleline)); Ar = [string]$Table[$K]; Len = $K.Length })
            }
            $script:LangPatterns = @($List | Sort-Object Len -Descending)
        }
        foreach ($P in $script:LangPatterns) {
            if ($P.Prefix -and -not $Text.StartsWith($P.Prefix)) { continue }
            $M = $P.Rx.Match($Text)
            if (-not $M.Success) { continue }
            $Out = $P.Ar
            for ($I = 1; $I -lt $M.Groups.Count; $I++) { $Out = $Out.Replace('{' + ($I - 1) + '}', $M.Groups[$I].Value) }
            return $Out
        }
    }
    catch { }
    return $Text
}

function ConvertTo-ArXaml {
    # Translates the Text / Content / Title / Header / ToolTip attributes of a small inline-XAML dialog before it is
    # loaded. Only for the dialogs built from a XAML string in code; the main window goes through Set-UiLanguage instead.
    param([string]$Xaml)

    if ($script:LangCode -ne 'ar') { return $Xaml }
    return [regex]::Replace($Xaml, '(Text|Content|Title|Header|ToolTip)="([^"{}&<]+)"', {
        param($M)
        return ($M.Groups[1].Value + '="' + (Get-UiString $M.Groups[2].Value) + '"')
    })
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
        if ($Prop -eq 'Header') { $Owner.Header = $New } elseif ($Prop -eq 'Text') { $Owner.Text = $New } elseif ($Prop -eq 'ToolTip') { $Owner.ToolTip = $New } else { $Owner.Content = $New }
    }
}

function Set-LangOnElement {
    param($El, [hashtable]$Table, [bool]$ToArabic)

    if ($null -eq $El -or $El -is [string]) { return }
    if ($El -isnot [System.Windows.DependencyObject]) { return }

    if ($El -is [System.Windows.Controls.TextBox]) {
        if ($El.ToolTip -is [string] -and -not [string]::IsNullOrEmpty([string]$El.ToolTip)) { Set-LangText $El 'ToolTip' ([string]$El.ToolTip) $Table $ToArabic }
        return
    }

    if ($El -is [System.Windows.Controls.TextBlock]) {
        if (-not [string]::IsNullOrEmpty($El.Text)) { Set-LangText $El 'Text' $El.Text $Table $ToArabic }
    }
    elseif ($El -is [System.Windows.Controls.ContentControl] -and $El.Content -is [string]) {
        Set-LangText $El 'Content' ([string]$El.Content) $Table $ToArabic
    }

    if ($El -is [System.Windows.FrameworkElement] -and $El.ToolTip -is [string] -and -not [string]::IsNullOrEmpty([string]$El.ToolTip)) { Set-LangText $El 'ToolTip' ([string]$El.ToolTip) $Table $ToArabic }
    if ($El -is [System.Windows.Controls.HeaderedContentControl] -and $El.Header -is [string]) { Set-LangText $El 'Header' ([string]$El.Header) $Table $ToArabic }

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
    # lists built from the program's own data (quick fixes, optimizer, programs) are rebuilt in the new language
    foreach ($Pair in @(@('Fixes', 'Update-FixList'), @('Optimizer', 'Update-OptGrid'), @('Programs', 'Update-AppGrid'))) {
        try { if ($script:PageLoaded -and $script:PageLoaded.ContainsKey($Pair[0])) { & $Pair[1] } } catch { }
    }
    # buttons built from catalog data or saved commands are rebuilt too (their text comes from code, not XAML)
    try { if ($null -ne $script:UI['wpPanels'] -and $script:UI['wpPanels'].Children.Count -gt 0) { $script:UI['wpPanels'].Children.Clear(); Update-PanelButtons } } catch { }
    try { if ($null -ne $script:UI['wpTweakCommands'] -and $script:UI['wpTweakCommands'].Children.Count -gt 0) { Update-TweakCommandButtons } } catch { }
    try { if ($script:UI.ContainsKey('wpFavFixes')) { Update-FavoriteFixButtons } } catch { }

    # The translation must never change the name or the founder credit.
    Assert-FounderMark
}

# ---- 8.12 Settings ----

# (program updates are part of Settings)
# ---- 8.12a Program updates ----

$script:UpdateButtons = @('btnUpdateCheck', 'btnUpdateOnline')
$script:UpdateInfo = $null

function Switch-UiLanguage {
    # The language button in the window header: no settings page needed.
    $New = 'ar'
    if ($script:LangCode -eq 'ar') { $New = 'en' }

    Set-UiLanguage $New

    if ($script:LangCode -ne $New) { Set-Status 'Arabic translation is not available.'; return }

    $script:Settings.Language = $New
    if ($script:UI.ContainsKey('rbLangAr')) { $script:UI.rbLangAr.IsChecked = ($New -eq 'ar') }
    if ($script:UI.ContainsKey('rbLangEn')) { $script:UI.rbLangEn.IsChecked = ($New -ne 'ar') }
    try { Save-AppSettings -Settings $script:Settings } catch { }
}

function Set-AppTheme {
    # Recolours every theme brush of the window for the chosen palette (Dark or Light). The XAML uses DynamicResource, so the
    # whole window follows at once. The brush objects already in the window are changed in place (safer than swapping them);
    # a brush that cannot be changed is replaced. Never throws. Returns $true when every brush was applied, else $false and
    # $script:ThemeError holds the reason.
    param([string]$Name)

    $Name = ConvertTo-ValidThemeName $Name
    $script:ThemeError = ''
    $Failed = New-Object System.Collections.Generic.List[string]
    $Palette = Get-ThemePalette $Name
    foreach ($Key in @($Palette.Keys)) {
        try {
            $K = [string]$Key
            $Color = [System.Windows.Media.ColorConverter]::ConvertFromString([string]$Palette[$Key])
            $Cur = $script:Window.Resources[$K]
            if ($Cur -is [System.Windows.Media.SolidColorBrush] -and -not $Cur.IsFrozen) { $Cur.Color = $Color }
            else {
                # A parenthesised New-Object result is stored in the ResourceDictionary as a PSObject, and WPF then fails to cast
                # it to Brush at ShowDialog. A typed variable assignment unwraps it, so the dictionary gets a real brush.
                [System.Windows.Media.SolidColorBrush]$NewBrush = New-Object System.Windows.Media.SolidColorBrush $Color
                $script:Window.Resources[$K] = $NewBrush
            }
        }
        catch { $Failed.Add(([string]$Key + ': ' + $_.Exception.Message)) }
    }
    try {
        # the sidebar text brush is a shared object held by the code
        $script:NavTextBrush.Color = [System.Windows.Media.ColorConverter]::ConvertFromString([string]$Palette['BrushNavText'])
    }
    catch { $Failed.Add('BrushNavText (sidebar): ' + $_.Exception.Message) }
    try {
        # the founder credit carries its own colour in the sealed XAML tag, so it follows the theme from here
        if ($script:UI.ContainsKey('txtFounderCredit')) { $script:UI.txtFounderCredit.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, 'BrushDim') }
    }
    catch { $Failed.Add('founder credit: ' + $_.Exception.Message) }
    $script:ThemeName = $Name
    if ($Failed.Count -gt 0) {
        $script:ThemeError = ($Failed | Select-Object -First 3) -join '; '
        try { Write-AppLog -Level ERROR -Source 'Theme' -Message $script:ThemeError } catch { }
        return $false
    }
    return $true
}

function Switch-Theme {
    # The Dark | Light button in the window header.
    $New = 'Light'
    if ($script:ThemeName -eq 'Light') { $New = 'Dark' }

    $Ok = Set-AppTheme $New
    $script:Settings.Theme = $script:ThemeName
    try { Save-AppSettings -Settings $script:Settings } catch { }
    if ($Ok) { Set-Status ((Get-UiString 'Theme: {0}') -f (Get-UiString $script:ThemeName)) }
    else { Show-AppMessage ('The {0} theme was not fully applied. Reason: {1}' -f (Get-UiString $New), $script:ThemeError) 'IT Help Desk Pro' 'Warning' }
}

function ConvertTo-NormalVersion {
    param([string]$Text)

    $Parts = @(([string]$Text).Trim().Split('.') | Where-Object { $_ -match '^\d+$' })
    while ($Parts.Count -lt 3) { $Parts += '0' }
    return [version]($Parts[0..2] -join '.')
}

function Get-UpdateSource {
    # The online address wins when one is set (Settings or built into the program); otherwise the shared folder.
    $Url = Get-EffectiveUpdateUrl
    $Folder = ([string]$script:Settings.UpdateFolder).Trim()
    if ($Url.Length -gt 0) { return @{ Url = $Url; Folder = ''; Text = 'online' } }
    if ($Folder.Length -gt 0) { return @{ Url = ''; Folder = $Folder; Text = 'the update folder' } }
    return $null
}

function Start-UpdateCheck {
    # Manual check from Settings, or the quiet check at startup (-Quiet). -Mode decides what a found update does.
    param([switch]$Quiet)

    $Mode = Get-UpdateMode
    if ($Mode -eq 'Disabled') {
        if (-not $Quiet) { Show-AppMessage 'Update checks are turned off (Update mode: Disabled). Choose another mode in Settings first.' 'Updates' 'Information' }
        return
    }

    $Source = Get-UpdateSource
    if ($null -eq $Source) {
        if (-not $Quiet) { Show-AppMessage 'Enter an update folder or an online update address first (Settings > Updates).' 'Updates' 'Information' }
        return
    }

    $Args2 = @{ Task = 'check'; Folder = $Source.Folder; Url = $Source.Url }

    if ($Quiet) {
        [void](Start-AppOperation -Name 'UpdateQuiet' -Worker 'Invoke-WorkerUpdate' -Arguments $Args2 `
            -OnOutput { param($Line, $Context) } `
            -OnComplete {
                param($Result, $Context)
                if (-not $Result.Ok) { Write-AppLog -Level WARN -Source 'Update' -Message ('Startup update check: ' + [string]$Result.Message); return }
                if ((ConvertTo-NormalVersion $Result.Data) -le (ConvertTo-NormalVersion $script:AppVersion)) { return }

                $Src = Get-UpdateSource
                if ($null -eq $Src) { return }
                $script:UpdateInfo = @{ Folder = $Src.Folder; Url = $Src.Url; Version = [string]$Result.Data }
                Invoke-UpdateFound -Version ([string]$Result.Data) -Notes ([string]$Result.Text) -Startup
            } -Group 'Update' -StatusText 'Checking for updates...')
        return
    }

    [void](Invoke-AppTask -Name 'UpdateCheck' -Worker 'Invoke-WorkerUpdate' -Box 'txtUpdateOutput' -Title 'Update check' `
        -Arguments $Args2 -Buttons $script:UpdateButtons -Group 'Update' `
        -Extra $Source -After {
            param($Result, $Source)

            if (-not $Result.Ok) { return }

            if ((ConvertTo-NormalVersion $Result.Data) -le (ConvertTo-NormalVersion $script:AppVersion)) {
                Add-Output 'txtUpdateOutput' ('You already have the latest version ({0}).' -f $script:AppVersion) -Plain
                return
            }

            $script:UpdateInfo = @{ Folder = $Source.Folder; Url = $Source.Url; Version = [string]$Result.Data }
            Invoke-UpdateFound -Version ([string]$Result.Data) -Notes ([string]$Result.Text)
        })
}

function Invoke-UpdateFound {
    # A newer version exists. Notify: tell the user and let them choose. Automatic (startup only): install it now.
    param([string]$Version, [string]$Notes, [switch]$Startup)

    $Mode = Get-UpdateMode

    if ($Startup -and $Mode -eq 'Automatic' -and $script:ExePath) {
        Write-AppLog -Source 'Update' -Message ('Automatic update to ' + $Version)
        Set-Status ('Installing update {0}...' -f $Version)
        Start-UpdateDownload
        return
    }

    Set-Status ('A new version ({0}) is available.' -f $Version)
    $Msg = "Version {0} is available (you have {1}).`n`n{2}`n`nInstall it now? The program will restart." -f $Version, $script:AppVersion, $Notes
    if (Confirm-AppAction $Msg 'Update available' -Force) { Start-UpdateDownload }
}

function Start-OnlineUpdate {
    # The "Update Online" button: pulls the update from the online address and updates this copy.
    $Mode = Get-UpdateMode
    if ($Mode -eq 'Disabled') { Show-AppMessage 'Update checks are turned off (Update mode: Disabled).' 'Updates' 'Information'; return }

    $Url = Get-EffectiveUpdateUrl
    if ($Url.Length -eq 0) {
        Show-AppMessage 'No online update address is set yet. Ask your administrator, or enter it in Settings > Updates.' 'Updates' 'Information'
        return
    }

    [void](Invoke-AppTask -Name 'UpdateOnline' -Worker 'Invoke-WorkerUpdate' -Box 'txtUpdateOutput' -Title 'Online update check' `
        -Arguments @{ Task = 'check'; Folder = ''; Url = $Url } -Buttons $script:UpdateButtons -Group 'Update' `
        -Extra $Url -After {
            param($Result, $Url)

            if (-not $Result.Ok) { return }

            if ((ConvertTo-NormalVersion $Result.Data) -le (ConvertTo-NormalVersion $script:AppVersion)) {
                Add-Output 'txtUpdateOutput' ('You already have the latest version ({0}).' -f $script:AppVersion) -Plain
                return
            }

            $script:UpdateInfo = @{ Folder = ''; Url = $Url; Version = [string]$Result.Data }
            Invoke-UpdateFound -Version ([string]$Result.Data) -Notes ([string]$Result.Text)
        })
}

function Start-UpdateDownload {
    if ($null -eq $script:UpdateInfo) { return }

    if (-not $script:ExePath) {
        $Where = [string]$script:UpdateInfo.Folder
        if ($script:UpdateInfo.Url) { $Where = [string]$script:UpdateInfo.Url }
        Show-AppMessage ("Automatic installation works for the compiled program (.exe) only.`n`nThe new version is at:`n{0}" -f $Where) 'Updates' 'Information'
        return
    }

    $Dest = $script:ExePath + '.new'
    $File = [System.IO.Path]::GetFileName($script:ExePath)
    if ($script:UpdateInfo.Url) { $File = 'IT-HelpDeskPro.exe' }

    [void](Invoke-AppTask -Name 'UpdateDownload' -Worker 'Invoke-WorkerUpdate' -Box 'txtUpdateOutput' -Title 'Update download' `
        -Arguments @{ Task = 'download'; Folder = [string]$script:UpdateInfo.Folder; Url = [string]$script:UpdateInfo.Url; File = $File; Dest = $Dest } -Buttons $script:UpdateButtons -Group 'Update' `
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
        'move /y "%HDP_UPDATE_NEW%" "%HDP_UPDATE_EXE%" >nul 2>&1',
        'if errorlevel 1 (',
        '  set /a tries+=1',
        '  if %tries% LSS 30 goto retry',
        '  exit /b 1',
        ')',
        'start "" "%HDP_UPDATE_EXE%"',
        '(goto) 2>nul & del "%~f0"'
    )

    try {
        # The paths are passed as environment variables, not written into the file: they stay Unicode,
        # so a folder with an Arabic name works.
        $env:HDP_UPDATE_NEW = $New
        $env:HDP_UPDATE_EXE = $script:ExePath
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
    $script:UI.txtSetUpdateUrl.Text      = [string]$S.UpdateUrl
    Set-UpdateModeUi (Get-UpdateMode)
    $script:UI.rbLangAr.IsChecked        = ([string]$S.Language -eq 'ar')
    $script:UI.chkSafeMode.IsChecked     = (Test-SafeModeActive)
    $script:UI.chkSafeMode.IsEnabled     = (-not (Test-SafeModeLocked))
    $script:UI.rbLangEn.IsChecked        = ([string]$S.Language -ne 'ar')

    Update-StartPageChoices
    Update-SafeStatusText
    Assert-FounderMark

    $Paths = Get-AppStoragePaths
    $Mode  = 'User profile (%LOCALAPPDATA%)'
    if ($Paths.Portable) { $Mode = 'Portable (next to the application)' }

    $script:UI.txtStorageInfo.Text =
        ("Mode: {0}`nData folder: {1}`nSettings: {2}`nLogs: {3}" -f
            $Mode, $Paths.Base, (Join-Path $Paths.Config 'Settings.json'), $Paths.Logs)

    $script:UI.txtAbout.Text =
        ("IT Help Desk Pro v{0}`nPowerShell {1} | {2}`nAdministrator: {3}" -f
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

    $UrlProblem = Test-UpdateUrl ([string]$script:UI.txtSetUpdateUrl.Text)
    if ($UrlProblem) { $Errors.Add($UrlProblem) }

    if ($Errors.Count -gt 0) {
        Show-AppMessage ($Errors -join "`n") 'Settings not saved' 'Warning'
        return
    }

    $StartPage = 'Dashboard'
    $Picked = $script:UI.cmbStartPage.SelectedItem
    if ($null -ne $Picked -and $null -ne $Picked.Tag -and $script:Pages.ContainsKey([string]$Picked.Tag)) { $StartPage = [string]$Picked.Tag }

    $script:Settings.ConfirmActions      = ($script:UI.chkConfirm.IsChecked -eq $true)
    $script:Settings.CreateRestorePoint  = ($script:UI.chkRestorePoint.IsChecked -eq $true)
    $script:Settings.AutoScanOnStart     = ($script:UI.chkAutoScan.IsChecked -eq $true)
    $script:Settings.DefaultPingHost     = $PingHost
    $script:Settings.DefaultDnsHost      = $DnsHost
    $script:Settings.LogRetentionDays    = $LogDays
    $script:Settings.ReportRetentionDays = $ReportDays
    $script:Settings.UpdateFolder        = ([string]$script:UI.txtSetUpdate.Text).Trim()
    $script:Settings.UpdateUrl           = ([string]$script:UI.txtSetUpdateUrl.Text).Trim().TrimEnd('/')
    $script:Settings.UpdateMode          = (Get-UpdateModeFromUi)
    $script:Settings.StartPage           = $StartPage
    if (-not (Test-SafeModeLocked)) { $script:Settings.SafeMode = ($script:UI.chkSafeMode.IsChecked -eq $true) }
    $script:Settings.Language            = $(if ($script:UI.rbLangAr.IsChecked -eq $true) { 'ar' } else { 'en' })

    try {
        Save-AppSettings -Settings $script:Settings
        Write-AppLog -Source 'Settings' -Message 'Settings saved.'
        Set-UiLanguage ([string]$script:Settings.Language)
        Update-SafeModeUi
        Assert-FounderMark
        Update-SafeStatusText
        Update-UpdateModeUi
        Set-Status 'Settings saved.'
    }
    catch { Show-AppMessage ('Could not save settings:' + "`n" + $_.Exception.Message) 'Settings' 'Error' }
}

function Reset-SettingsToDefault {
    if (-not (Confirm-AppAction 'Restore all settings to their defaults? Safe mode stays as it is.' 'Restore defaults' -Force)) { return }

    # Safe mode is kept: a reset must not switch safe mode off.
    $script:Settings = Get-ResetSettings $script:Settings (Get-AppDefaultSettings)

    try { Save-AppSettings -Settings $script:Settings } catch { }

    Show-SettingsPage
    Set-UiLanguage 'en'
    Update-SafeModeUi
    Assert-FounderMark
    Set-Status 'Default settings restored.'
}

# ==========================================================
# 9. NAVIGATION
# ==========================================================

function Invoke-PageEnter {
    param([string]$PageName)

    switch ($PageName) {

        'Network' {
            if ([string]::IsNullOrWhiteSpace([string]$script:UI.txtScanRange.Text)) { $script:UI.txtScanRange.Text = (Get-DefaultScanBase) + '.0/24' }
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

function Set-NetworkTab {
    # The Network page has two panes: Network Tools and Network Scanner.
    param([ValidateSet('Tools', 'Scanner')][string]$Tab)

    $Scanner = ($Tab -eq 'Scanner')
    $script:UI.paneNetTools.Visibility   = $(if ($Scanner) { [System.Windows.Visibility]::Collapsed } else { [System.Windows.Visibility]::Visible })
    $script:UI.paneNetScanner.Visibility = $(if ($Scanner) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed })
    if ($Scanner) { $script:UI.btnNetTabTools.SetResourceReference([System.Windows.Controls.Control]::BackgroundProperty, 'BrushNeutral'); $script:UI.btnNetTabScanner.Background = $script:AccentBrush }
    else { $script:UI.btnNetTabScanner.SetResourceReference([System.Windows.Controls.Control]::BackgroundProperty, 'BrushNeutral'); $script:UI.btnNetTabTools.Background = $script:AccentBrush }
}

function Show-AppPage {
    param([string]$PageName)

    # Old name kept as an alias: the scanner is now a tab of the Network page.
    if ($PageName -eq 'Scanner') { $PageName = 'Network'; Set-NetworkTab 'Scanner' }

    if (-not $script:Pages.ContainsKey($PageName)) { return }

    if (Test-PageBlockedBySafeMode $PageName) {
        Set-Status 'This page is hidden for the current mode or profile. Ask your administrator.'
        return
    }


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

$script:ThemeName = 'Dark'
$script:NavTextBrush = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString('#C9D1DC'))
$script:AccentBrush  = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString('#1877C9'))

$script:ClickActions = @{
    # Dashboard
    btnRefreshDashboard        = { Start-DashboardScan }

    # System diagnostics
    btnDiagnostics             = { Start-Diagnostics }
    btnCopyDiagnostics         = { Copy-DiagnosticsText }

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
    btnRemoteCopy              = { Copy-OutputText 'txtRemoteOutput' }

    # Quick fixes
    btnFixRun                  = { Start-QuickFix }
    btnFixLog                  = { Add-FixToLog }
    btnFixPin                  = { Switch-FavoriteFix }
    btnLogCopyTicket           = { Copy-LogTicketText }
    btnUpdateFolderCheck       = { Start-UpdateFolderCheck }
    btnExportSettings          = { Export-AppSettingsFile }
    btnImportSettings          = { Import-AppSettingsFile }
    btnOpenLogs                = { Open-LogsFolder }
    btnFixClear                = { Clear-Output 'txtFixOutput' }
    btnFixCopy                 = { Copy-OutputText 'txtFixOutput' }

    # Service log and device report
    btnLogAdd                  = { Add-LogEntry }
    btnLogUpdate               = { Edit-LogEntry }
    btnLogClearForm            = { Clear-LogForm }
    btnLogLoad                 = { Copy-LogEntryToForm }
    btnLogDelete               = { Remove-LogEntry }
    btnLogExport               = { Export-ServiceLog }
    btnReportGenerate          = { Start-DeviceReport }
    btnInventory               = { Start-InventoryReport }
    btnDtQuick                 = { Start-DeviceTest 'Quick' }
    btnDtStandard              = { Start-DeviceTest 'Standard' }
    btnDtFull                  = { Start-DeviceTest 'Full' }
    btnDtGuided                = { Start-DtGuided }
    btnDtCompare               = { Show-DtCompare }
    btnDtCancel                = { Stop-DeviceTest }

    # Network tools
    btnScanRun                 = { Start-NetScan }
    btnPortCheck               = { Start-PortCheck }
    btnSpeedTest               = { Start-SpeedTest }
    btnScanClear               = { Clear-Output 'txtScanOutput' }
    btnScanCopy                = { Copy-OutputText 'txtScanOutput' }

    # Hardware and drivers
    btnHwProblems              = { Start-HardwareTask -Task 'problems' -Title 'Problem devices' }
    btnHwDriverBackup          = { Start-HardwareDriverBackup }
    btnHwBackupFolder          = { Open-DriverBackupFolder }
    btnHwBattery               = { Start-HardwareBattery }
    btnHwSoftware              = { Start-HardwareSoftware }
    btnHwErrors                = { Start-HardwareTask -Task 'errors' -Title 'Recent system errors' }
    btnHwMonitors              = { Start-HardwareTask -Task 'monitors' -Title 'Monitors' }
    btnHwClear                 = { Clear-Output 'txtHwOutput' }
    btnHwCopy                  = { Copy-OutputText 'txtHwOutput' }
    btnRefreshAdapters         = { Start-AdapterScan }
    btnConnectivity            = { Start-Connectivity }
    btnPing                    = { Start-Ping }
    btnDnsLookup               = { Start-DnsLookup }
    btnDnsCloudflare           = { Start-SetDns 'Cloudflare' }
    btnDnsGoogle               = { Start-SetDns 'Google' }
    btnDnsAuto                 = { Start-SetDns 'Auto' }
    btnFlushDns                = { Start-FlushDns }
    btnClearNetworkOutput      = { Clear-Output 'txtNetworkOutput' }
    btnCopyNetworkOutput       = { Copy-OutputText 'txtNetworkOutput' }
    btnDnsApplyProvider        = { Start-DnsProvider }
    btnNetTracert              = { Start-NetCommand 'tracert.exe' 'google.com' }
    btnNetPing4                = { Start-NetCommand 'ping.exe' '-4 google.com' }
    btnNetPing6                = { Start-NetCommand 'ping.exe' '-6 google.com' }
    btnNetTracert4             = { Start-NetCommand 'tracert.exe' '-4 google.com' }
    btnNetTracert6             = { Start-NetCommand 'tracert.exe' '-6 google.com' }
    btnNetTracert6Dns          = { Start-NetCommand 'tracert.exe' '-6 2001:4860:4860::8888' }
    btnNetIpconfig             = { Start-NetCommand 'ipconfig.exe' '/all' }
    btnNetArp                  = { Start-NetCommand 'arp.exe' '-a' }
    btnNetRoute                = { Start-NetCommand 'route.exe' 'print' }
    btnNetNetstat              = { Start-NetCommand 'netstat.exe' '-ano' }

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
    btnCopyMaint               = { Copy-OutputText 'txtMaintOutput' }

    # Printer management
    btnPrinterRefresh          = { Start-PrinterRefresh }
    btnSetDefault              = { Start-SetDefaultPrinter }
    btnTestPage                = { Start-TestPage }
    btnSpoolerRestart          = { Start-SpoolerRestart }
    btnClearQueue              = { Start-ClearQueue }
    btnFix11b                  = { Start-Fix11b }
    btnClearPrinter            = { Clear-Output 'txtPrinterOutput' }
    btnCopyPrinter             = { Copy-OutputText 'txtPrinterOutput' }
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
    btnCopySecurity            = { Copy-OutputText 'txtSecurityOutput' }

    # Accounts and Active Directory
    btnDomainRefresh           = { Start-DomainInfo }
    btnWhoami                  = { Start-DomainTool -Kind 'whoami' -Title 'Current user & groups' }
    btnGpUpdate                = { Start-DomainTool -Kind 'gpupdate' -Title 'gpupdate /force' }
    btnGpResult                = { Start-DomainTool -Kind 'gpresult' -Title 'gpresult' }
    btnSecureChannel           = { Start-DomainTool -Kind 'secure' -Title 'Secure channel test' }
    btnAdLookup                = { Start-AdLookup }
    btnUsersRefresh            = { Start-UsersRefresh }
    btnToggleUser              = { Start-ToggleUser }
    btnResetPassword           = { Start-ResetPassword }
    btnClearAd                 = { Clear-Output 'txtAdOutput' }
    btnCopyAd                  = { Copy-OutputText 'txtAdOutput' }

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
    btnCopyTweaks              = { Copy-OutputText 'txtTweaksOutput' }

    # Custom commands
    btnCmdSave                 = { Save-CustomCommand }
    btnCmdRunNow               = { Start-CustomCommandCode -Title 'Unsaved command' -Code ([string]$script:UI.txtCmdCode.Text) }
    btnCmdNew                  = { $script:UI.txtCmdName.Text = ''; $script:UI.txtCmdCode.Text = ''; $script:EditingCommand = '' }
    btnCmdExport               = { Export-CustomCommands }
    btnLangToggle              = { Switch-UiLanguage }
    btnThemeToggle             = { Switch-Theme }
    btnNetTabTools             = { Set-NetworkTab 'Tools' }
    btnNetTabScanner           = { Set-NetworkTab 'Scanner' }
    btnCmdExportBuiltin        = { Export-BuiltinCommandSet }
    btnCmdImport               = { Import-CustomCommands }
    btnCmdFolder               = { Open-PathExternal ((Get-AppStoragePaths).Config) }
    btnCmdRun                  = { Start-SavedCommand }
    btnCmdEdit                 = { Edit-SavedCommand }
    btnCmdDelete               = { Remove-SavedCommand }
    btnClearCmd                = { Clear-Output 'txtCmdOutput' }
    btnCopyCmd                 = { Copy-OutputText 'txtCmdOutput' }

    # Reports and logs
    btnReportsRefresh          = { Update-ReportList }
    btnReportOpen              = { Open-SelectedReport }
    btnReportDelete            = { Remove-SelectedReport }
    btnPurgeOld                = { Remove-OldReports }
    btnReportsFolder           = { Open-PathExternal (Get-ReportFolder) }

    # Settings
    btnUpdateCheck             = { Start-UpdateCheck }
    btnUpdateOnline            = { Start-OnlineUpdate }
    btnSaveSettings            = { Save-SettingsFromUI }
    btnResetSettings           = { Reset-SettingsToDefault }
    btnOpenData                = { Open-PathExternal ((Get-AppStoragePaths).Base) }

    # Window
    btnElevate                 = { Restart-AsAdministrator }
}

# ==========================================================
# 11. MAIN
# ==========================================================

function Start-ITHelpDeskApp {

    # ---- load XAML ----
    $XamlPath = Join-Path $script:AppRoot 'UI\MainWindow.xaml'

    if (-not (Test-Path -LiteralPath $XamlPath)) {
        Show-FatalError "Interface file not found:`n$XamlPath"
        return
    }

    $XamlText = Get-Content -LiteralPath $XamlPath -Raw -Encoding UTF8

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

    if ($script:UI.ContainsKey('txtInvUser') -and [string]::IsNullOrWhiteSpace([string]$script:UI.txtInvUser.Text)) { $script:UI.txtInvUser.Text = [string]$env:USERNAME }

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

    foreach ($Name in @('Dashboard', 'Diagnostics', 'Fixes', 'Log', 'Network', 'Hardware', 'Remote', 'Maintenance', 'Security', 'Printers', 'AD', 'Tweaks', 'Commands', 'Optimizer', 'Programs', 'Reports', 'Settings')) {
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

    # ---- logo ----
    foreach ($File in @('Assets\Logo.png', 'Assets\Logo.jpg', 'Assets\logo.png')) {
        $LogoPath = Join-Path $script:AppRoot $File
        if (-not (Test-Path -LiteralPath $LogoPath)) { continue }

        try {
            $Bitmap = New-Object System.Windows.Media.Imaging.BitmapImage
            $Bitmap.BeginInit()
            $Bitmap.UriSource = New-Object System.Uri($LogoPath)
            $Bitmap.DecodePixelWidth = 256
            $Bitmap.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
            $Bitmap.EndInit()
            $Bitmap.Freeze()

            if ($script:UI.ContainsKey('imgLogo')) { $script:UI.imgLogo.Source = $Bitmap }
            $script:Window.Icon = $Bitmap
        }
        catch { Write-AppLog -Level WARN -Source 'Startup' -Message ('Logo not loaded: ' + $_.Exception.Message) }

        break
    }

    # ---- initial values ----
    foreach ($Box in $script:OutputBoxes) { $script:UI[$Box].Tag = $null }

    $script:UI.txtPingHost.Text = [string]$script:Settings.DefaultPingHost
    $script:UI.txtDnsHost.Text  = [string]$script:Settings.DefaultDnsHost
    $script:UI.txtFwFolder.Text = [string]$script:Settings.LastFirewallFolder
    $script:UI.txtVersion.Text  = 'v' + $script:AppVersion
    Set-AppTheme ([string]$script:Settings.Theme)
    try { Set-UiLanguage ([string]$script:Settings.Language) } catch { try { Write-AppLog -Level ERROR -Source 'Language' -Message $_.Exception.Message } catch { } }

    if ($script:IsAdmin) {
        $script:UI.bannerAdmin.Visibility = [System.Windows.Visibility]::Collapsed
        $script:UI.txtPrivilege.Text = Get-UiString 'Administrator'
    }
    else {
        $script:UI.bannerAdmin.Visibility = [System.Windows.Visibility]::Visible
        $script:UI.txtPrivilege.Text = Get-UiString 'Standard user'
    }

    Initialize-Branding -XamlText $XamlText
    Update-UpdateModeUi
    Initialize-NavTools
    Update-SafeModeUi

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

        # These stop a Windows service and start it again at the end: closing now could leave it stopped.
        $Critical = @($script:ActiveOps.Keys | Where-Object { @('ClearQueue', 'WUCache', 'ResetWU') -contains $_ })
        if ($Critical.Count -gt 0 -and -not $script:ForceExit) {
            Show-AppMessage 'A repair that stopped a Windows service is still running. Wait for it to finish, then close the program.' 'IT Help Desk Pro' 'Warning'
            $E.Cancel = $true
            return
        }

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

        Assert-FounderMark
        Show-AppPage (Get-StartPage)
        if ([bool]$script:Settings.AutoScanOnStart) { Start-DashboardScan }
        # Update mode: Notify and Automatic check when the program opens; Manual and Disabled do not.
        if ((Get-UpdateMode) -in @('Notify', 'Automatic')) { try { Start-UpdateCheck -Quiet } catch { } }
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
