# ==========================================================
# DEVICE SERIAL NUMBER (robust lookup with fallbacks)
#   Branded PCs and laptops usually keep their serial in the BIOS. Custom builds and many desktops do not: the maker
#   leaves a placeholder ("To be filled by O.E.M.", "Default string", all zeros ...). So the lookup tries several
#   places in order, throws away placeholders, and says honestly when the hardware has no serial at all.
#
#   Order:  1 BIOS (system serial)   2 System product (CIM)   3 System enclosure / chassis   4 Motherboard (baseboard)
#           5 the same BIOS / board / chassis through WMI (Get-WmiObject)   6 wmic.exe (older Windows)   7 registry
#   Custom build with no OEM serial: the motherboard (baseboard) serial is the best identifier, when the board has one.
#
#   The functions below are copied into the worker runspaces (see $script:SharedHelperNames), so each one is
#   self-contained: no script variables, no other helper than the ones named in that list.
#   Dot-sourced by IT-HelpDeskPro.ps1 and inlined by build/bundle.py.
# ==========================================================

function Test-SerialUsable {
    # $true when the text looks like a real serial number and not a maker placeholder.
    param($Value)

    $Text = ([string]$Value).Trim().Trim('"').Trim()
    if ($Text.Length -lt 3) { return $false }

    $Flat = ($Text -replace '[\s_\-\.:/\\]+', ' ').Trim().ToLowerInvariant()
    if ($Flat.Length -lt 3) { return $false }

    # one repeated character: 0000000, FFFFFFFF, xxxxxxxx, ........
    if ($Flat -match '^(.)\1+$') { return $false }
    if ($Text -match '^[0\s\-\.]+$') { return $false }

    # simple sequences
    if ($Flat -match '^(0?123456789|1234567890|123456|1234567|12345678|987654321)$') { return $false }

    $Placeholders = @(
        'to be filled by o e m', 'to be filled by oem', 'to be filled', 'be filled by o e m', 'default string', 'default',
        'system serial number', 'serial number', 'serialnumber', 'chassis serial number', 'chassis serial', 'base board serial number',
        'baseboard serial number', 'board serial number', 'type2 board serial number', 'type1 serial number',
        'not specified', 'not applicable', 'not available', 'not set', 'not defined', 'n a', 'na', 'none', 'null', 'nil', 'unknown',
        'undefined', 'invalid', 'empty', 'o e m', 'oem', 'system manufacturer', 'system product name', 'x x x', 'xxxxxxxxxx',
        'serial', 'sn', 'sn 1234567', 'tbd', 'to be determined', 'no asset information', 'no asset tag', 'ffffffff', 'ffffffffffff',
        'chassis serial number 0', '0123456789abcdef'
    )
    if ($Placeholders -contains $Flat) { return $false }
    if ($Flat -match 'to be filled|default string|o e m$|serial number$|not specified|system serial|chassis serial|base ?board serial') { return $false }

    return $true
}

function Select-DeviceSerial {
    # $Candidates: items with .Source and .Value, in order of preference. Returns the first usable one.
    param($Candidates)

    foreach ($C in $Candidates) {
        if ($null -eq $C) { continue }
        if (Test-SerialUsable $C.Value) {
            return [pscustomobject]@{ Found = $true; Serial = ([string]$C.Value).Trim(); Source = [string]$C.Source }
        }
    }
    return [pscustomobject]@{ Found = $false; Serial = ''; Source = '' }
}

function Get-DeviceSerialInfo {
    # Never throws. Result: Serial (text for the screen), Found, Source, Note (one honest sentence), Details (every place tried).
    $Cands   = New-Object System.Collections.Generic.List[object]
    $Details = New-Object System.Collections.Generic.List[string]
    $Uuid    = ''

    function AddCand { param($List, [string]$Source, $Value) $List.Add([pscustomobject]@{ Source = $Source; Value = [string]$Value }) }

    $Bios = $null; $Prod = $null; $Chassis = $null; $Board = $null
    try { $Bios    = Get-CimInstance Win32_BIOS -ErrorAction Stop | Select-Object -First 1 } catch { }
    try { $Prod    = Get-CimInstance Win32_ComputerSystemProduct -ErrorAction Stop | Select-Object -First 1 } catch { }
    try { $Chassis = @(Get-CimInstance Win32_SystemEnclosure -ErrorAction Stop) } catch { $Chassis = @() }
    try { $Board   = Get-CimInstance Win32_BaseBoard -ErrorAction Stop | Select-Object -First 1 } catch { }

    if ($Bios)  { AddCand $Cands 'BIOS' $Bios.SerialNumber }
    if ($Prod)  { AddCand $Cands 'system product' $Prod.IdentifyingNumber; $Uuid = [string]$Prod.UUID }
    foreach ($E in $Chassis) { AddCand $Cands 'chassis' $E.SerialNumber }
    if ($Board) { AddCand $Cands 'motherboard' $Board.SerialNumber }

    $Pick = Select-DeviceSerial $Cands

    if (-not $Pick.Found -and (Get-Command -Name Get-WmiObject -ErrorAction SilentlyContinue)) {
        $W = New-Object System.Collections.Generic.List[object]
        try { AddCand $W 'BIOS (WMI)'        (Get-WmiObject Win32_BIOS -ErrorAction Stop | Select-Object -First 1).SerialNumber } catch { }
        try { AddCand $W 'chassis (WMI)'     (Get-WmiObject Win32_SystemEnclosure -ErrorAction Stop | Select-Object -First 1).SerialNumber } catch { }
        try { AddCand $W 'motherboard (WMI)' (Get-WmiObject Win32_BaseBoard -ErrorAction Stop | Select-Object -First 1).SerialNumber } catch { }
        foreach ($X in $W) { $Cands.Add($X) }
        $Pick = Select-DeviceSerial $W
    }

    if (-not $Pick.Found) {
        foreach ($Item in @(@('BIOS (wmic)', 'bios'), @('motherboard (wmic)', 'baseboard'), @('chassis (wmic)', 'systemenclosure'))) {
            if ($Pick.Found) { break }
            try {
                $Exe = Get-Command -Name wmic.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1
                $Out = @(& $Exe.Source $Item[1] get serialnumber 2>$null | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ -and $_ -ne 'SerialNumber' })
                if ($Out.Count -gt 0) {
                    AddCand $Cands $Item[0] $Out[0]
                    if (Test-SerialUsable $Out[0]) { $Pick = [pscustomobject]@{ Found = $true; Serial = [string]$Out[0]; Source = $Item[0] } }
                }
            } catch { }
        }
    }

    if (-not $Pick.Found) {
        $RegC = New-Object System.Collections.Generic.List[object]
        foreach ($Key in @('HKLM:\HARDWARE\DESCRIPTION\System\BIOS', 'HKLM:\SYSTEM\CurrentControlSet\Control\SystemInformation')) {
            try {
                $Props = Get-ItemProperty -LiteralPath $Key -ErrorAction Stop
                foreach ($P in $Props.PSObject.Properties) {
                    if ($P.Name -match 'serial') { AddCand $RegC ('registry ' + $P.Name) $P.Value }
                }
            } catch { }
        }
        foreach ($X in $RegC) { $Cands.Add($X) }
        $Pick = Select-DeviceSerial $RegC
    }

    foreach ($C in $Cands) {
        $Shown = ([string]$C.Value).Trim()
        if ([string]::IsNullOrWhiteSpace($Shown)) { $Shown = '(empty)' }
        if (Test-SerialUsable $C.Value) { $Details.Add(('{0}: {1}' -f $C.Source, $Shown)) }
        else                             { $Details.Add(('{0}: {1} (placeholder, ignored)' -f $C.Source, $Shown)) }
    }

    $UuidOk = (-not [string]::IsNullOrWhiteSpace($Uuid)) -and ($Uuid -notmatch '^[0\-]+$') -and ($Uuid -notmatch '^[Ff\-]+$') -and ($Uuid.Length -ge 8)

    if ($Pick.Found) {
        $Screen = $Pick.Serial
        $Note   = 'Serial number from the ' + $Pick.Source + '.'
        if ($Pick.Source -ne 'BIOS' -and $Pick.Source -ne 'system product') {
            $Screen = '{0} ({1})' -f $Pick.Serial, ($Pick.Source -replace ' \(.*\)$', '')
            $Note   = 'The BIOS has no real serial number (typical for a custom build or a desktop board). The ' + $Pick.Source + ' serial is the best identifier here.'
        }
        return [pscustomobject]@{ Found = $true; Serial = $Screen; Value = $Pick.Serial; Source = $Pick.Source; Note = $Note; Uuid = $Uuid; Details = @($Details) }
    }

    $Screen = 'Not set by the maker'
    $Note   = 'This device has no serial number in its firmware (BIOS, motherboard and chassis only hold placeholders or nothing). That is normal for a custom-built PC, a virtual machine and some desktops.'
    if ($UuidOk) {
        $Screen = 'None in firmware (ID: ' + $Uuid + ')'
        $Note  += ' Machine ID (UUID) ' + $Uuid + ' can identify it instead.'
    }
    return [pscustomobject]@{ Found = $false; Serial = $Screen; Value = ''; Source = ''; Note = $Note; Uuid = $Uuid; Details = @($Details) }
}
