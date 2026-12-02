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

# ==========================================================
# MONITORS (manufacturer, model, serial from the screen's EDID)
#   1 WmiMonitorID (root\wmi)        the normal way: text fields already decoded by Windows
#   2 EDID bytes in the registry     HKLM\SYSTEM\CurrentControlSet\Enum\DISPLAY\<model>\<instance>\Device Parameters\EDID
#                                    (only monitors Windows currently has active are used; used alone or to fill a missing serial)
#   3 Win32_DesktopMonitor           name only, last resort (no serial in it)
#   A monitor that does not store a serial (many laptop panels, cheap or old screens, some adapters/KVMs) is reported
#   as "not exposed by this monitor". Placeholder serials are ignored like in the PC serial lookup.
#   Self-contained for the worker runspaces, like the functions above.
# ==========================================================

function ConvertTo-EdidText {
    # Turns a uint16/byte array (as WmiMonitorID gives it) into text, dropping the zero padding.
    param($Chars)

    if ($null -eq $Chars) { return '' }
    $Sb = New-Object System.Text.StringBuilder
    foreach ($V in @($Chars)) {
        $N = [int]$V
        if ($N -le 0) { continue }
        if ($N -ge 32 -and $N -lt 127) { [void]$Sb.Append([char]$N) }
    }
    return $Sb.ToString().Trim()
}

function Get-MonitorMakerName {
    # The 3-letter EDID maker code as a readable name (unknown codes stay as the code).
    param([string]$Code)

    $C = ([string]$Code).Trim().ToUpperInvariant()
    $Map = @{
        'DEL' = 'Dell'; 'DLL' = 'Dell'; 'SAM' = 'Samsung'; 'SEC' = 'Samsung'; 'GSM' = 'LG'; 'LGD' = 'LG Display'; 'ACI' = 'ASUS'; 'AUS' = 'ASUS'
        'AOC' = 'AOC'; 'BNQ' = 'BenQ'; 'HWP' = 'HP'; 'HPN' = 'HP'; 'LEN' = 'Lenovo'; 'LTN' = 'Lenovo'; 'PHL' = 'Philips'; 'ACR' = 'Acer'
        'MSI' = 'MSI'; 'GBT' = 'Gigabyte'; 'VSC' = 'ViewSonic'; 'SNY' = 'Sony'; 'IVM' = 'iiyama'; 'NEC' = 'NEC'; 'EIZ' = 'EIZO'
        'AUO' = 'AU Optronics'; 'BOE' = 'BOE'; 'CMN' = 'Chimei Innolux'; 'CMO' = 'Chi Mei'; 'SHP' = 'Sharp'; 'MEI' = 'Panasonic'
        'PAN' = 'Panasonic'; 'HSD' = 'HannStar'; 'TSB' = 'Toshiba'; 'APP' = 'Apple'; 'HKC' = 'HKC'; 'KOA' = 'KOALA'; 'MSH' = 'Microsoft'
        'TCL' = 'TCL'; 'XMI' = 'Xiaomi'; 'HUA' = 'Huawei'; 'HRE' = 'Huawei'; 'ENC' = 'EIZO'; 'FUS' = 'Fujitsu Siemens'; 'ITE' = 'ITE'
        'IVO' = 'InfoVision'; 'LPL' = 'LG Philips'; 'SDC' = 'Samsung Display'; 'NVD' = 'NVIDIA'; 'OTM' = 'Optoma'; 'VIZ' = 'VIZIO'
    }
    if ($Map.ContainsKey($C)) { return [string]$Map[$C] }
    return $C
}

function Test-MonitorSerialUsable {
    # EDID serials: also reject the numeric placeholders 0, 0x01010101 (16843009) and 0xFFFFFFFF (4294967295).
    param($Value)

    $T = ([string]$Value).Trim()
    if ($T -match '^(0+|16843009|4294967295|1|2|3)$') { return $false }
    return (Test-SerialUsable $T)
}

function ConvertFrom-EdidBytes {
    # Reads the 128-byte EDID block. Returns $null when it is not a valid EDID.
    param([byte[]]$Bytes)

    if ($null -eq $Bytes -or $Bytes.Length -lt 128) { return $null }
    $Header = @(0, 255, 255, 255, 255, 255, 255, 0)
    for ($I = 0; $I -lt 8; $I++) { if ($Bytes[$I] -ne $Header[$I]) { return $null } }

    $Word  = ([int]$Bytes[8] -shl 8) -bor [int]$Bytes[9]
    $Maker = '' + [char](64 + (($Word -shr 10) -band 31)) + [char](64 + (($Word -shr 5) -band 31)) + [char](64 + ($Word -band 31))
    $Product = ([int]$Bytes[11] -shl 8) -bor [int]$Bytes[10]
    $Num = [uint64]([int]$Bytes[12]) + ([uint64]([int]$Bytes[13]) * 256) + ([uint64]([int]$Bytes[14]) * 65536) + ([uint64]([int]$Bytes[15]) * 16777216)

    $Name = ''; $SerialText = ''
    foreach ($Start in 54, 72, 90, 108) {
        if ($Bytes[$Start] -eq 0 -and $Bytes[$Start + 1] -eq 0 -and $Bytes[$Start + 2] -eq 0) {
            $Tag = [int]$Bytes[$Start + 3]
            if ($Tag -eq 252 -or $Tag -eq 255) {
                $Sb = New-Object System.Text.StringBuilder
                for ($J = $Start + 5; $J -lt $Start + 18; $J++) {
                    $B = [int]$Bytes[$J]
                    if ($B -eq 10 -or $B -eq 0) { break }
                    if ($B -ge 32 -and $B -lt 127) { [void]$Sb.Append([char]$B) }
                }
                if ($Tag -eq 252 -and -not $Name)       { $Name = $Sb.ToString().Trim() }
                if ($Tag -eq 255 -and -not $SerialText) { $SerialText = $Sb.ToString().Trim() }
            }
        }
    }

    $Year = 0
    if ($Bytes[17] -gt 0) { $Year = 1990 + [int]$Bytes[17] }

    return [pscustomobject]@{
        MakerCode = $Maker
        Model     = $Name
        Product   = ('{0:X4}' -f $Product)
        Serial    = $SerialText
        SerialNum = [string]$Num
        Year      = $Year
    }
}

function New-MonitorRecord {
    param([string]$Maker, [string]$Model, [string]$Product, [string]$Serial, [string]$SerialNum, $Year, [string]$Connection, [string]$Source, [string]$Id)

    $Name = ([string]$Model).Trim()
    if (-not $Name) { $Name = 'Model code ' + $Product }
    $Real = ''
    if (Test-MonitorSerialUsable $Serial) { $Real = ([string]$Serial).Trim() }
    elseif (Test-MonitorSerialUsable $SerialNum) { $Real = ([string]$SerialNum).Trim() }

    return [pscustomobject]@{
        Maker      = (Get-MonitorMakerName $Maker)
        Model      = $Name
        Serial     = $Real
        HasSerial  = ($Real.Length -gt 0)
        SerialText = $(if ($Real) { $Real } else { 'not exposed by this monitor' })
        Year       = $(if ($Year) { [string]$Year } else { '' })
        Connection = $Connection
        Source     = $Source
        Id         = $Id
    }
}

function Get-MonitorInfo {
    # Never throws. Returns an array of records (empty when no monitor could be read).
    $Found = New-Object System.Collections.Generic.List[object]

    # registry EDIDs (active monitors only), used as a fallback and to fill a missing serial
    $Reg = New-Object System.Collections.Generic.List[object]
    try {
        foreach ($Model in @(Get-ChildItem -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Enum\DISPLAY' -ErrorAction Stop)) {
            foreach ($Inst in @(Get-ChildItem -LiteralPath $Model.PSPath -ErrorAction SilentlyContinue)) {
                try {
                    if (-not (Test-Path -LiteralPath (Join-Path $Inst.PSPath 'Control'))) { continue }   # not connected now
                    $Edid = (Get-ItemProperty -LiteralPath (Join-Path $Inst.PSPath 'Device Parameters') -Name EDID -ErrorAction Stop).EDID
                    $P = ConvertFrom-EdidBytes ([byte[]]$Edid)
                    if ($null -ne $P) { $Reg.Add([pscustomobject]@{ Hw = $Model.PSChildName.ToUpperInvariant(); Inst = $Inst.PSChildName; Edid = $P }) }
                } catch { }
            }
        }
    } catch { }

    # connection type per instance (laptop panels report an internal connection)
    $Internal = @{}
    try {
        foreach ($Cp in @(Get-CimInstance -Namespace 'root\wmi' -ClassName WmiMonitorConnectionParams -ErrorAction Stop)) {
            $Tech = [int64]$Cp.VideoOutputTechnology
            if ($Tech -eq 2147483648 -or $Tech -eq -2147483648 -or $Tech -eq 11 -or $Tech -eq 13) { $Internal[([string]$Cp.InstanceName).ToUpperInvariant()] = $true }
        }
    } catch { }

    # 1) WmiMonitorID
    $Used = @{}
    try {
        foreach ($M in @(Get-CimInstance -Namespace 'root\wmi' -ClassName WmiMonitorID -ErrorAction Stop)) {
            $Inst  = ([string]$M.InstanceName).ToUpperInvariant()
            $Maker = ConvertTo-EdidText $M.ManufacturerName
            $Model = ConvertTo-EdidText $M.UserFriendlyName
            $Prod  = ConvertTo-EdidText $M.ProductCodeID
            $Ser   = ConvertTo-EdidText $M.SerialNumberID
            $Year  = [string]$M.YearOfManufacture
            $SerNum = ''
            $Hw = ''
            $Parts = $Inst -split '\\'
            if ($Parts.Count -ge 2) { $Hw = $Parts[1] }

            if (-not (Test-MonitorSerialUsable $Ser) -or -not $Model) {
                foreach ($R in $Reg) {
                    if ($R.Hw -eq $Hw -and -not $Used.ContainsKey($R.Inst)) {
                        if (-not (Test-MonitorSerialUsable $Ser)) { $Ser = [string]$R.Edid.Serial; $SerNum = [string]$R.Edid.SerialNum }
                        if (-not $Model) { $Model = [string]$R.Edid.Model }
                        $Used[$R.Inst] = $true
                        break
                    }
                }
            }
            $Conn = 'external'
            if ($Internal.ContainsKey($Inst)) { $Conn = 'laptop panel' }
            $Found.Add((New-MonitorRecord $Maker $Model $Prod $Ser $SerNum $Year $Conn 'WmiMonitorID' $Inst))
        }
    } catch { }

    # 2) registry only
    if ($Found.Count -eq 0) {
        foreach ($R in $Reg) {
            $Conn = 'external'
            if ($R.Hw -match '^(LGD|AUO|BOE|CMN|CMO|SDC|IVO|LPL|SHP|HSD)') { $Conn = 'laptop panel (probably)' }
            $Found.Add((New-MonitorRecord $R.Edid.MakerCode $R.Edid.Model $R.Edid.Product $R.Edid.Serial $R.Edid.SerialNum $R.Edid.Year $Conn 'registry EDID' $R.Hw))
        }
    }

    # 3) names only
    if ($Found.Count -eq 0) {
        try {
            foreach ($D in @(Get-CimInstance Win32_DesktopMonitor -ErrorAction Stop)) {
                $N = [string]$D.Name
                if (-not $N -or $N -match 'Default Monitor') { continue }
                $Found.Add([pscustomobject]@{ Maker = [string]$D.MonitorManufacturer; Model = $N; Serial = ''; HasSerial = $false; SerialText = 'not exposed by this monitor'; Year = ''; Connection = 'unknown'; Source = 'Win32_DesktopMonitor'; Id = [string]$D.PNPDeviceID })
            }
        } catch { }
    }

    return @($Found.ToArray())
}

function Get-MonitorLines {
    # Text lines for a report or the dashboard. $Short = one line per monitor.
    param($Monitors, [switch]$Short)

    $Out = New-Object System.Collections.Generic.List[string]
    $List = @($Monitors)
    if ($List.Count -eq 0) {
        $Out.Add('No monitor information could be read (the screen or the graphics driver does not report it).')
        return @($Out.ToArray())
    }
    $N = 0
    foreach ($M in $List) {
        $N++
        $Name = (('{0} {1}' -f $M.Maker, $M.Model) -replace '\s+', ' ').Trim()
        if ($M.Maker -and $M.Model -like ($M.Maker + '*')) { $Name = [string]$M.Model }
        if ($Short) {
            $Out.Add(('{0} - S/N {1}' -f $Name, $M.SerialText))
        }
        else {
            $Out.Add(('Monitor {0} ({1}): {2}' -f $N, $M.Connection, $Name))
            $Out.Add(('  Serial number: {0}' -f $M.SerialText))
            if ($M.Year) { $Out.Add(('  Year of manufacture: {0}' -f $M.Year)) }
            $Out.Add(('  Read from: {0}' -f $M.Source))
            if (-not $M.HasSerial) { $Out.Add('  This monitor does not store a serial number (common for laptop panels, older or low-cost screens, and some adapters or KVM switches).') }
        }
    }
    return @($Out.ToArray())
}
