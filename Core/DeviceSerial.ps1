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

# ---- Full device inventory (one button): helpers and worker ----
#   Collects identity, serials, Windows, CPU, RAM modules, disks, GPU, every monitor, network, connections, security, printers and software.
#   Writes an HTML report (print to PDF from a browser) and a one-row CSV. Anything Windows does not expose is written as 'not available'.

function Get-ChassisTypeName {
    # SMBIOS chassis type numbers (Win32_SystemEnclosure.ChassisTypes) as a device kind.
    param($Types)

    $Map = @{
        1 = 'Other'; 2 = 'Unknown'; 3 = 'Desktop'; 4 = 'Low-profile desktop'; 5 = 'Pizza box'; 6 = 'Mini tower'; 7 = 'Tower'
        8 = 'Portable'; 9 = 'Laptop'; 10 = 'Notebook'; 11 = 'Handheld'; 12 = 'Docking station'; 13 = 'All-in-one'; 14 = 'Sub-notebook'
        15 = 'Space-saving PC'; 16 = 'Lunch box'; 17 = 'Main server chassis'; 18 = 'Expansion chassis'; 19 = 'Sub-chassis'; 20 = 'Bus expansion chassis'
        21 = 'Peripheral chassis'; 22 = 'RAID chassis'; 23 = 'Rack-mount server'; 24 = 'Sealed-case PC'; 30 = 'Tablet'; 31 = 'Convertible'
        32 = 'Detachable'; 33 = 'IoT gateway'; 34 = 'Embedded PC'; 35 = 'Mini PC'; 36 = 'Stick PC'
    }
    $Names = New-Object System.Collections.Generic.List[string]
    foreach ($T in @($Types)) {
        if ($null -eq $T) { continue }
        $N = 0
        if ([int]::TryParse([string]$T, [ref]$N) -and $Map.ContainsKey($N)) { $Names.Add([string]$Map[$N]) }
    }
    if ($Names.Count -eq 0) { return 'Not available' }
    return (($Names | Select-Object -Unique) -join ', ')
}

function Get-MemoryTypeName {
    param($Smbios, $Legacy)

    $Map = @{ 20 = 'DDR'; 21 = 'DDR2'; 24 = 'DDR3'; 26 = 'DDR4'; 27 = 'LPDDR'; 28 = 'LPDDR2'; 29 = 'LPDDR3'; 30 = 'LPDDR4'; 34 = 'DDR5'; 35 = 'LPDDR5' }
    $N = 0
    if ([int]::TryParse([string]$Smbios, [ref]$N) -and $Map.ContainsKey($N)) { return [string]$Map[$N] }
    if ([int]::TryParse([string]$Legacy, [ref]$N) -and $Map.ContainsKey($N)) { return [string]$Map[$N] }
    return 'Not available'
}

function New-InventorySection {
    # kind 'kv': Rows = list of @{K;V}.   kind 'table': Columns = names, Items = list of hashtables / objects.
    param([string]$Title, [string]$Kind = 'kv', $Rows = $null, $Columns = $null, $Items = $null, [string]$Note = '')

    # a generic List (even an empty one) is copied with ToArray(); @() on an empty List[object] throws in PowerShell
    function Flat { param($V) if ($null -eq $V) { return ,@() }; if ($V -is [System.Collections.Generic.List[object]]) { return ,$V.ToArray() }; return ,@($V) }
    return [pscustomobject]@{ Title = $Title; Kind = $Kind; Rows = (Flat $Rows); Columns = (Flat $Columns); Items = (Flat $Items); Note = $Note }
}

function ConvertTo-InventoryHtml {
    # Model: Computer, Date, Client, Tech, LogoB64, Sections (New-InventorySection items), Notes (list of text).
    param($Model)

    function Enc { param($V) [System.Net.WebUtility]::HtmlEncode([string]$V) }

    $Body = New-Object System.Text.StringBuilder
    foreach ($S in @($Model.Sections)) {
        if ($null -eq $S) { continue }
        [void]$Body.AppendLine('<h2>' + (Enc $S.Title) + '</h2>')
        if ($S.Note) { [void]$Body.AppendLine('<p class="note">' + (Enc $S.Note) + '</p>') }
        if ($S.Kind -eq 'table') {
            if (@($S.Items).Count -eq 0) { [void]$Body.AppendLine('<p class="note">Nothing found.</p>'); continue }
            [void]$Body.Append('<table class="grid"><tr>')
            foreach ($C in @($S.Columns)) { [void]$Body.Append('<th>' + (Enc $C) + '</th>') }
            [void]$Body.AppendLine('</tr>')
            foreach ($I in @($S.Items)) {
                [void]$Body.Append('<tr>')
                foreach ($C in @($S.Columns)) {
                    $V = ''
                    if ($I -is [System.Collections.IDictionary]) { if ($I.Contains($C)) { $V = $I[$C] } }
                    elseif ($null -ne $I.PSObject.Properties[$C]) { $V = $I.PSObject.Properties[$C].Value }
                    [void]$Body.Append('<td>' + (Enc $V) + '</td>')
                }
                [void]$Body.AppendLine('</tr>')
            }
            [void]$Body.AppendLine('</table>')
        }
        else {
            if (@($S.Rows).Count -eq 0) { [void]$Body.AppendLine('<p class="note">Nothing found.</p>'); continue }
            [void]$Body.AppendLine('<table>')
            foreach ($R in @($S.Rows)) { [void]$Body.AppendLine('<tr><th>' + (Enc $R.K) + '</th><td>' + (Enc $R.V) + '</td></tr>') }
            [void]$Body.AppendLine('</table>')
        }
    }

    $Logo = ''
    if ($Model.LogoB64) { $Logo = '<img class="logo" src="data:image/png;base64,' + [string]$Model.LogoB64 + '" alt="">' }
    $Who = ''
    if ($Model.Client) { $Who += '<div>Employee / client: <b>' + (Enc $Model.Client) + '</b></div>' }
    if ($Model.Tech)   { $Who += '<div>Technician: <b>' + (Enc $Model.Tech) + '</b></div>' }
    $NoteHtml = ''
    foreach ($N in @($Model.Notes)) { if ($N) { $NoteHtml += '<li>' + (Enc $N) + '</li>' } }
    if ($NoteHtml) { $NoteHtml = '<h2>Notes about this report</h2><ul class="note">' + $NoteHtml + '</ul>' }

    return @"
<!DOCTYPE html>
<html><head><meta charset="utf-8"><title>Device inventory - $(Enc $Model.Computer)</title>
<style>
body{font-family:Segoe UI,Arial,sans-serif;color:#1f2933;max-width:960px;margin:24px auto;padding:0 18px}
.head{display:flex;align-items:center;gap:16px;border-bottom:3px solid #1877C9;padding-bottom:12px}
.logo{width:72px;height:72px;border-radius:50%}
h1{margin:0;font-size:22px} .sub{color:#5b6672;font-size:13px}
h2{font-size:15px;color:#1877C9;margin:22px 0 6px;border-bottom:1px solid #dde3ea;padding-bottom:3px;page-break-after:avoid}
table{width:100%;border-collapse:collapse;font-size:12.5px;page-break-inside:auto} tr{page-break-inside:avoid}
th{text-align:left;font-weight:600;color:#4a5560;padding:5px 8px;border-bottom:1px solid #eef1f4;vertical-align:top}
table:not(.grid) th{width:30%} td{padding:5px 8px;border-bottom:1px solid #eef1f4;vertical-align:top;word-break:break-word}
table.grid th{background:#f2f6fa;border-bottom:1px solid #dde3ea}
.note{color:#5b6672;font-size:12px}
.foot{margin-top:28px;color:#8a949e;font-size:11px;border-top:1px solid #dde3ea;padding-top:8px}
@media print{body{margin:0;max-width:none}}
</style></head><body>
<div class="head">$Logo<div><h1>$(Enc $(if ($Model.Title) { [string]$Model.Title } else { 'Device Inventory Report' }))</h1>
<div class="sub">$(Enc $Model.Computer) &middot; $(Enc $Model.Date)</div>
<div class="sub">$Who</div></div></div>
$($Body.ToString())
$NoteHtml
<div class="foot">Generated by IT Help Desk Pro &middot; Eng. Yousef Ahmed &middot; To get a PDF: open this file in a browser and choose Print, then Save as PDF.</div>
</body></html>
"@
}

function ConvertTo-InventoryCsv {
    # Two lines: header and one row of values, every field quoted. $Flat = ordered dictionary of column -> value.
    param($Flat)

    $Head = New-Object System.Collections.Generic.List[string]
    $Vals = New-Object System.Collections.Generic.List[string]
    foreach ($K in @($Flat.Keys)) {
        $Head.Add('"' + (([string]$K) -replace '"', '""') + '"')
        $V = ([string]$Flat[$K]) -replace "[\r\n]+", ' | '
        # a cell that starts with = + - @ would be run as a formula by spreadsheet programs
        if ($V -match '^[=+\-@]') { $V = "'" + $V }
        $Vals.Add('"' + ($V -replace '"', '""') + '"')
    }
    return (($Head -join ',') + "`r`n" + ($Vals -join ',') + "`r`n")
}

function ConvertTo-InventoryXlsx {
    # Writes an organised Excel workbook (one sheet): logo, title, header data, then one block per section (key/value block or table).
    # Pure .NET zip + XML, no Excel needed. Model: same object as ConvertTo-InventoryHtml. Never throws on a bad logo (the logo is skipped).
    param($Model, [string]$Path)

    Add-Type -AssemblyName System.IO.Compression
    function X { param($V) $S = [string]$V; $S = [regex]::Replace($S, '[\x00-\x08\x0B\x0C\x0E-\x1F]', ''); return [System.Security.SecurityElement]::Escape($S) }
    function ColName { param([int]$I) return [string][char](64 + $I) }
    $Widths = @(34, 28, 24, 18, 18, 24, 20)
    $Last = 7
    $MergeText = [int](($Widths[1..6] | Measure-Object -Sum).Sum * 1.05)

    function Lines { param([string]$Text, [double]$Width) $N = 0; foreach ($Part in @(([string]$Text) -split "`n")) { $N += [math]::Max(1, [math]::Ceiling($Part.Length / [math]::Max(1, $Width * 1.05))) }; return $N }

    # logo
    $LogoBytes = $null
    try { if ($Model.LogoB64) { $B = [Convert]::FromBase64String([string]$Model.LogoB64); if ($B.Length -gt 8 -and $B[0] -eq 0x89 -and $B[1] -eq 0x50 -and $B[2] -eq 0x4E -and $B[3] -eq 0x47) { $LogoBytes = $B } } } catch { }

    $Rows = New-Object System.Text.StringBuilder
    $Merges = New-Object System.Collections.Generic.List[string]
    $R = 0
    function Cell { param([string]$Ref, [string]$Text, [int]$Style) if ($Text -eq '') { return ('<c r="{0}" s="{1}"/>' -f $Ref, $Style) }; return ('<c r="{0}" s="{1}" t="inlineStr"><is><t xml:space="preserve">{2}</t></is></c>' -f $Ref, $Style, (X $Text)) }

    # header block (rows 1-3)
    $R = 1; [void]$Rows.Append('<row r="1" ht="30" customHeight="1">' + (Cell 'B1' $(if ($Model.Title) { [string]$Model.Title } else { 'Device Inventory Report' }) 1) + '</row>'); $Merges.Add('B1:G1')
    $R = 2; [void]$Rows.Append('<row r="2" ht="18" customHeight="1">' + (Cell 'B2' ('{0}   |   {1}' -f $Model.Computer, $Model.Date) 2) + '</row>'); $Merges.Add('B2:G2')
    $Who = @(); if ($Model.Client) { $Who += ('Employee / client: ' + $Model.Client) }; if ($Model.Tech) { $Who += ('Technician: ' + $Model.Tech) }
    $R = 3; [void]$Rows.Append('<row r="3" ht="18" customHeight="1">' + (Cell 'B3' ($Who -join '   |   ') 2) + '</row>'); $Merges.Add('B3:G3')
    $R = 4

    foreach ($S in @($Model.Sections)) {
        if ($null -eq $S) { continue }
        $R += 2   # one empty row, then the section bar
        $Cells = Cell ('A' + $R) ([string]$S.Title) 3
        for ($C = 2; $C -le $Last; $C++) { $Cells += Cell ((ColName $C) + $R) '' 3 }
        [void]$Rows.Append(('<row r="{0}" ht="22" customHeight="1">{1}</row>' -f $R, $Cells)); $Merges.Add(('A{0}:G{0}' -f $R))
        if ($S.Note) {
            $R++
            $Ht = 15 * (Lines ([string]$S.Note) ($Widths | Measure-Object -Sum).Sum)
            [void]$Rows.Append(('<row r="{0}" ht="{1}" customHeight="1">{2}</row>' -f $R, $Ht, (Cell ('A' + $R) ([string]$S.Note) 8))); $Merges.Add(('A{0}:G{0}' -f $R))
        }
        if ($S.Kind -eq 'table') {
            $Cols = @($S.Columns); $Items = @($S.Items)
            if ($Items.Count -eq 0) { $R++; [void]$Rows.Append(('<row r="{0}">{1}</row>' -f $R, (Cell ('A' + $R) 'Nothing found.' 8))); continue }
            $R++
            $Cells = ''; for ($C = 1; $C -le $Cols.Count; $C++) { $Cells += Cell ((ColName $C) + $R) ([string]$Cols[$C - 1]) 6 }
            [void]$Rows.Append(('<row r="{0}" ht="20" customHeight="1">{1}</row>' -f $R, $Cells))
            foreach ($I in $Items) {
                $R++; $Cells = ''; $Max = 1
                for ($C = 1; $C -le $Cols.Count; $C++) {
                    $V = ''; $Name = [string]$Cols[$C - 1]
                    if ($I -is [System.Collections.IDictionary]) { if ($I.Contains($Name)) { $V = [string]$I[$Name] } }
                    elseif ($null -ne $I.PSObject.Properties[$Name]) { $V = [string]$I.PSObject.Properties[$Name].Value }
                    $Max = [math]::Max($Max, (Lines $V $Widths[$C - 1]))
                    $Cells += Cell ((ColName $C) + $R) $V 7
                }
                [void]$Rows.Append(('<row r="{0}" ht="{1}" customHeight="1">{2}</row>' -f $R, (15 * $Max), $Cells))
            }
        }
        else {
            $Items = @($S.Rows)
            if ($Items.Count -eq 0) { $R++; [void]$Rows.Append(('<row r="{0}">{1}</row>' -f $R, (Cell ('A' + $R) 'Nothing found.' 8))); continue }
            foreach ($I in $Items) {
                $R++
                $Cells = (Cell ('A' + $R) ([string]$I.K) 4) + (Cell ('B' + $R) ([string]$I.V) 5)
                for ($C = 3; $C -le $Last; $C++) { $Cells += Cell ((ColName $C) + $R) '' 5 }
                $Ht = 15 * [math]::Max((Lines ([string]$I.K) $Widths[0]), (Lines ([string]$I.V) $MergeText))
                [void]$Rows.Append(('<row r="{0}" ht="{1}" customHeight="1">{2}</row>' -f $R, $Ht, $Cells)); $Merges.Add(('B{0}:G{0}' -f $R))
            }
        }
    }
    $Notes = @($Model.Notes | Where-Object { $_ })
    if ($Notes.Count -gt 0) {
        $R += 2
        $Cells = Cell ('A' + $R) 'Notes about this report' 3
        for ($C = 2; $C -le $Last; $C++) { $Cells += Cell ((ColName $C) + $R) '' 3 }
        [void]$Rows.Append(('<row r="{0}" ht="22" customHeight="1">{1}</row>' -f $R, $Cells)); $Merges.Add(('A{0}:G{0}' -f $R))
        foreach ($N in $Notes) { $R++; [void]$Rows.Append(('<row r="{0}" ht="{1}" customHeight="1">{2}</row>' -f $R, (15 * (Lines ([string]$N) 160)), (Cell ('A' + $R) ([string]$N) 8))); $Merges.Add(('A{0}:G{0}' -f $R)) }
    }
    $R += 2
    [void]$Rows.Append(('<row r="{0}">{1}</row>' -f $R, (Cell ('A' + $R) 'Generated by IT Help Desk Pro - Eng. Yousef Ahmed' 8))); $Merges.Add(('A{0}:G{0}' -f $R))

    $Ns = 'xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"'
    $ColXml = '<cols>'; for ($C = 1; $C -le $Last; $C++) { $ColXml += ('<col min="{0}" max="{0}" width="{1}" customWidth="1"/>' -f $C, $Widths[$C - 1]) }; $ColXml += '</cols>'
    $MergeXml = '<mergeCells count="' + $Merges.Count + '">' + (($Merges | ForEach-Object { '<mergeCell ref="' + $_ + '"/>' }) -join '') + '</mergeCells>'
    $DrawRef = ''; if ($LogoBytes) { $DrawRef = '<drawing r:id="rId1"/>' }
    $Sheet = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><worksheet ' + $Ns + '><sheetPr><pageSetUpPr fitToPage="1"/></sheetPr><sheetViews><sheetView showGridLines="0" workbookViewId="0"/></sheetViews><sheetFormatPr defaultRowHeight="15"/>' + $ColXml + '<sheetData>' + $Rows.ToString() + '</sheetData>' + $MergeXml + '<pageMargins left="0.4" right="0.4" top="0.5" bottom="0.5" header="0.3" footer="0.3"/><pageSetup paperSize="9" orientation="landscape" fitToWidth="1" fitToHeight="0"/>' + $DrawRef + '</worksheet>'

    $Styles = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">' +
        '<fonts count="6"><font><sz val="10"/><name val="Segoe UI"/></font><font><b/><sz val="10"/><name val="Segoe UI"/></font><font><b/><sz val="18"/><color rgb="FF1877C9"/><name val="Segoe UI"/></font><font><b/><sz val="11"/><color rgb="FFFFFFFF"/><name val="Segoe UI"/></font><font><sz val="10"/><color rgb="FF5B6672"/><name val="Segoe UI"/></font><font><i/><sz val="9"/><color rgb="FF5B6672"/><name val="Segoe UI"/></font></fonts>' +
        '<fills count="4"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill><fill><patternFill patternType="solid"><fgColor rgb="FF1877C9"/><bgColor indexed="64"/></patternFill></fill><fill><patternFill patternType="solid"><fgColor rgb="FFF2F6FA"/><bgColor indexed="64"/></patternFill></fill></fills>' +
        '<borders count="2"><border><left/><right/><top/><bottom/><diagonal/></border><border><left style="thin"><color rgb="FFDDE3EA"/></left><right style="thin"><color rgb="FFDDE3EA"/></right><top style="thin"><color rgb="FFDDE3EA"/></top><bottom style="thin"><color rgb="FFDDE3EA"/></bottom><diagonal/></border></borders>' +
        '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>' +
        '<cellXfs count="9">' +
        '<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>' +
        '<xf numFmtId="0" fontId="2" fillId="0" borderId="0" xfId="0" applyFont="1"><alignment vertical="center"/></xf>' +
        '<xf numFmtId="0" fontId="4" fillId="0" borderId="0" xfId="0" applyFont="1"><alignment vertical="center"/></xf>' +
        '<xf numFmtId="0" fontId="3" fillId="2" borderId="0" xfId="0" applyFont="1" applyFill="1"><alignment vertical="center" indent="1"/></xf>' +
        '<xf numFmtId="0" fontId="1" fillId="3" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1"><alignment vertical="top" wrapText="1"/></xf>' +
        '<xf numFmtId="49" fontId="0" fillId="0" borderId="1" xfId="0" applyBorder="1" applyNumberFormat="1"><alignment vertical="top" wrapText="1"/></xf>' +
        '<xf numFmtId="0" fontId="1" fillId="3" borderId="1" xfId="0" applyFont="1" applyFill="1" applyBorder="1"><alignment vertical="center" wrapText="1"/></xf>' +
        '<xf numFmtId="49" fontId="0" fillId="0" borderId="1" xfId="0" applyBorder="1" applyNumberFormat="1"><alignment vertical="top" wrapText="1"/></xf>' +
        '<xf numFmtId="0" fontId="5" fillId="0" borderId="0" xfId="0" applyFont="1"><alignment vertical="top" wrapText="1"/></xf>' +
        '</cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles></styleSheet>'

    $Rel = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships'
    $Parts = New-Object System.Collections.Generic.List[object]
    $PngDefault = ''; $DrawOverride = ''
    if ($LogoBytes) { $PngDefault = '<Default Extension="png" ContentType="image/png"/>'; $DrawOverride = '<Override PartName="/xl/drawings/drawing1.xml" ContentType="application/vnd.openxmlformats-officedocument.drawing+xml"/>' }
    $Parts.Add(@('[Content_Types].xml', ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/>' + $PngDefault + '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/><Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/><Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>' + $DrawOverride + '</Types>')))
    $Parts.Add(@('_rels/.rels', ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="' + $Rel + '/officeDocument" Target="xl/workbook.xml"/></Relationships>')))
    $Parts.Add(@('xl/workbook.xml', ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><workbook ' + $Ns + '><bookViews><workbookView/></bookViews><sheets><sheet name="Inventory" sheetId="1" r:id="rId1"/></sheets></workbook>')))
    $Parts.Add(@('xl/_rels/workbook.xml.rels', ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="' + $Rel + '/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="' + $Rel + '/styles" Target="styles.xml"/></Relationships>')))
    $Parts.Add(@('xl/styles.xml', $Styles))
    $Parts.Add(@('xl/worksheets/sheet1.xml', $Sheet))
    if ($LogoBytes) {
        $Parts.Add(@('xl/worksheets/_rels/sheet1.xml.rels', ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="' + $Rel + '/drawing" Target="../drawings/drawing1.xml"/></Relationships>')))
        $Parts.Add(@('xl/drawings/_rels/drawing1.xml.rels', ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="' + $Rel + '/image" Target="../media/image1.png"/></Relationships>')))
        $Parts.Add(@('xl/drawings/drawing1.xml', ('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><xdr:oneCellAnchor><xdr:from><xdr:col>0</xdr:col><xdr:colOff>95250</xdr:colOff><xdr:row>0</xdr:row><xdr:rowOff>38100</xdr:rowOff></xdr:from><xdr:ext cx="685800" cy="685800"/><xdr:pic><xdr:nvPicPr><xdr:cNvPr id="2" name="Logo"/><xdr:cNvPicPr><a:picLocks noChangeAspect="1"/></xdr:cNvPicPr></xdr:nvPicPr><xdr:blipFill><a:blip xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" r:embed="rId1"/><a:stretch><a:fillRect/></a:stretch></xdr:blipFill><xdr:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="685800" cy="685800"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></xdr:spPr></xdr:pic><xdr:clientData/></xdr:oneCellAnchor></xdr:wsDr>')))
        $Parts.Add(@('xl/media/image1.png', $LogoBytes))
    }

    $Fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
    try {
        $Zip = New-Object System.IO.Compression.ZipArchive($Fs, [System.IO.Compression.ZipArchiveMode]::Create, $false)
        try {
            foreach ($P in $Parts) {
                $Bytes = $P[1]
                if ($Bytes -is [string]) { $Bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes([string]$Bytes) }
                $Entry = $Zip.CreateEntry([string]$P[0])
                $Out = $Entry.Open()
                try { $Out.Write($Bytes, 0, $Bytes.Length) } finally { $Out.Dispose() }
            }
        }
        finally { $Zip.Dispose() }
    }
    finally { $Fs.Dispose() }
}

function Invoke-WorkerInventory {
    param($A, $Sink)

    $Notes   = New-Object System.Collections.Generic.List[string]
    $Secs    = New-Object System.Collections.Generic.List[object]
    $Flat    = [ordered]@{}
    $Text    = New-Object System.Collections.Generic.List[string]
    $NA      = 'Not available'

    function Row { param($List, [string]$K, $V) $S = [string]$V; if ([string]::IsNullOrWhiteSpace($S)) { $S = 'Not available' }; $List.Add([pscustomobject]@{ K = $K; V = $S }) }
    function Cim { param([string]$Class, [string]$Ns = '') try { if ($Ns) { return @(Get-CimInstance -Namespace $Ns -ClassName $Class -ErrorAction Stop) } else { return @(Get-CimInstance -ClassName $Class -ErrorAction Stop) } } catch { return @() } }
    function Gb { param($Bytes, [int]$Digits = 1) if ($null -eq $Bytes -or [double]$Bytes -le 0) { return 'Not available' }; return ('{0} GB' -f [math]::Round([double]$Bytes / 1GB, $Digits)) }

    $IsAdmin = $false
    try { $IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch { }

    # ---------- identity and serials ----------
    Write-Sink $Sink '  > Device identity and serial numbers...'
    $CS = $null; $Bios = $null; $Board = $null; $Enc = @(); $Prod = $null; $OS = $null
    $CS = Cim 'Win32_ComputerSystem' | Select-Object -First 1
    $Bios = Cim 'Win32_BIOS' | Select-Object -First 1
    $Board = Cim 'Win32_BaseBoard' | Select-Object -First 1
    $Enc = @(Cim 'Win32_SystemEnclosure')
    $Prod = Cim 'Win32_ComputerSystemProduct' | Select-Object -First 1
    $OS = Cim 'Win32_OperatingSystem' | Select-Object -First 1

    $SerialInfo = $null
    try { $SerialInfo = Get-DeviceSerialInfo } catch { }
    $Kind = $NA
    if ($Enc.Count -gt 0) { $Kind = Get-ChassisTypeName $Enc[0].ChassisTypes }
    if ($CS -and [string]$CS.Model -match 'Virtual|VMware|KVM|QEMU|HVM') { $Kind = $Kind + ' (virtual machine)' }

    $Id = New-Object System.Collections.Generic.List[object]
    Row $Id 'Computer name' $env:COMPUTERNAME
    Row $Id 'Windows profile (signed-in user)' $(if ($CS -and $CS.UserName) { $CS.UserName } else { $env:USERNAME })
    Row $Id 'User name for this report' $(if ($A.UserName) { $A.UserName } else { $env:USERNAME })
    Row $Id 'Domain / workgroup' $(if ($CS) { $CS.Domain } else { '' })
    Row $Id 'Device type' $Kind
    Row $Id 'Manufacturer' $(if ($CS) { $CS.Manufacturer } else { '' })
    Row $Id 'Model' $(if ($CS) { $CS.Model } else { '' })
    $SerialShown = $NA; if ($SerialInfo) { $SerialShown = [string]$SerialInfo.Serial }
    Row $Id 'Serial number' $SerialShown
    if ($SerialInfo) { Row $Id 'Serial number: where from' $SerialInfo.Note }
    Row $Id 'Machine ID (UUID)' $(if ($Prod) { $Prod.UUID } else { '' })
    Row $Id 'BIOS' $(if ($Bios) { ('{0} {1}' -f $Bios.Manufacturer, $Bios.SMBIOSBIOSVersion) } else { '' })
    Row $Id 'BIOS date' $(if ($Bios -and $Bios.ReleaseDate) { ([datetime]$Bios.ReleaseDate).ToString('yyyy-MM-dd') } else { '' })
    $BoardSerial = ''
    if ($Board) {
        Row $Id 'Motherboard' ('{0} {1}' -f $Board.Manufacturer, $Board.Product)
        if (Test-SerialUsable $Board.SerialNumber) { $BoardSerial = [string]$Board.SerialNumber }
        Row $Id 'Motherboard serial' $(if ($BoardSerial) { $BoardSerial } else { 'not set by the maker' })
    }
    $AssetTag = ''
    if ($Enc.Count -gt 0 -and (Test-SerialUsable $Enc[0].SMBIOSAssetTag)) { $AssetTag = [string]$Enc[0].SMBIOSAssetTag }
    Row $Id 'Asset tag (firmware)' $(if ($AssetTag) { $AssetTag } else { 'not set' })
    $Secs.Add((New-InventorySection 'Device and serial numbers' 'kv' $Id))

    $Flat['Date']         = $A.Date
    $Flat['Computer']     = $env:COMPUTERNAME
    $Flat['Employee']     = $A.Client
    $Flat['Technician']   = $A.Tech
    $Flat['Report user name'] = [string]$A.UserName
    $Flat['Windows profile'] = $(if ($CS -and $CS.UserName) { [string]$CS.UserName } else { [string]$env:USERNAME })
    $Flat['Device type']  = $Kind
    $Flat['Manufacturer'] = $(if ($CS) { $CS.Manufacturer } else { '' })
    $Flat['Model']        = $(if ($CS) { $CS.Model } else { '' })
    $Flat['Serial']       = $(if ($SerialInfo -and $SerialInfo.Found) { [string]$SerialInfo.Serial } else { '' })
    $Flat['Serial source'] = $(if ($SerialInfo) { $SerialInfo.Source } else { '' })
    $Flat['Motherboard serial'] = $BoardSerial
    $Flat['UUID']         = $(if ($Prod) { $Prod.UUID } else { '' })
    $Flat['Asset tag']    = $AssetTag
    $Text.Add(('User: {0}   Computer: {1}   Type: {2}' -f $A.UserName, $env:COMPUTERNAME, $Kind))
    $Text.Add(('Maker / model: {0} {1}' -f $Flat['Manufacturer'], $Flat['Model']))
    $Text.Add(('Serial number: {0}' -f $SerialShown))

    # ---------- Windows ----------
    Write-Sink $Sink '  > Windows...'
    $Win = New-Object System.Collections.Generic.List[object]
    if ($OS) {
        Row $Win 'Windows' ('{0}' -f $OS.Caption)
        Row $Win 'Version / build' ('{0} (build {1})' -f $OS.Version, $OS.BuildNumber)
        Row $Win 'Architecture' $OS.OSArchitecture
        Row $Win 'Installed on' $(if ($OS.InstallDate) { ([datetime]$OS.InstallDate).ToString('yyyy-MM-dd') } else { '' })
        Row $Win 'Last restart' $(if ($OS.LastBootUpTime) { ([datetime]$OS.LastBootUpTime).ToString('yyyy-MM-dd HH:mm') } else { '' })
    }
    try {
        $Lic = Get-CimInstance SoftwareLicensingProduct -Filter "PartialProductKey IS NOT NULL AND Name LIKE 'Windows%'" -ErrorAction Stop | Select-Object -First 1
        if ($Lic) { Row $Win 'Windows license' $(if ($Lic.LicenseStatus -eq 1) { 'Licensed (activated)' } else { 'Not activated' }) }
    } catch { }
    Row $Win 'Firmware type' $(try { if ($env:firmware_type) { $env:firmware_type } else { (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control' -ErrorAction Stop).PEFirmwareType } } catch { '' })
    $Secs.Add((New-InventorySection 'Windows' 'kv' $Win))
    $Flat['Windows'] = $(if ($OS) { [string]$OS.Caption } else { '' })
    $Flat['Windows build'] = $(if ($OS) { [string]$OS.BuildNumber } else { '' })

    # ---------- processor ----------
    Write-Sink $Sink '  > Processor and memory...'
    $Cpus = @(Cim 'Win32_Processor')
    $CpuRows = New-Object System.Collections.Generic.List[object]
    $CpuName = ''
    foreach ($C in $Cpus) {
        $CpuName = (([string]$C.Name) -replace '\s+', ' ').Trim()
        Row $CpuRows 'Processor' $CpuName
        Row $CpuRows 'Cores / logical processors' ('{0} / {1}' -f $C.NumberOfCores, $C.NumberOfLogicalProcessors)
        Row $CpuRows 'Maximum speed' $(if ($C.MaxClockSpeed) { '{0} MHz' -f $C.MaxClockSpeed } else { '' })
        Row $CpuRows 'Socket' $C.SocketDesignation
        Row $CpuRows 'Cache L2 / L3' ('{0} KB / {1} KB' -f $C.L2CacheSize, $C.L3CacheSize)
        Row $CpuRows 'Virtualization in firmware' $(if ($C.VirtualizationFirmwareEnabled -eq $true) { 'Enabled' } elseif ($C.VirtualizationFirmwareEnabled -eq $false) { 'Disabled' } else { '' })
    }
    $Secs.Add((New-InventorySection 'Processor' 'kv' $CpuRows))
    $Flat['CPU'] = $CpuName
    $Flat['CPU cores'] = $(if ($Cpus.Count -gt 0) { [string]$Cpus[0].NumberOfCores } else { '' })
    $Flat['CPU threads'] = $(if ($Cpus.Count -gt 0) { [string]$Cpus[0].NumberOfLogicalProcessors } else { '' })

    # ---------- memory ----------
    $Mods = New-Object System.Collections.Generic.List[object]
    $TotalBytes = 0
    foreach ($M in (Cim 'Win32_PhysicalMemory')) {
        $TotalBytes += [double]$M.Capacity
        $MSerial = ''; if (Test-SerialUsable $M.SerialNumber) { $MSerial = [string]$M.SerialNumber }
        $Mods.Add([ordered]@{
            Slot = [string]$M.DeviceLocator; Size = (Gb $M.Capacity 0); Type = (Get-MemoryTypeName $M.SMBIOSMemoryType $M.MemoryType)
            Speed = $(if ($M.ConfiguredClockSpeed) { '{0} MT/s' -f $M.ConfiguredClockSpeed } elseif ($M.Speed) { '{0} MT/s' -f $M.Speed } else { '' })
            Maker = (([string]$M.Manufacturer).Trim()); Part = (([string]$M.PartNumber).Trim()); Serial = $MSerial
        })
    }
    $SlotsTotal = ''
    $Arr = Cim 'Win32_PhysicalMemoryArray' | Select-Object -First 1
    if ($Arr -and $Arr.MemoryDevices) { $SlotsTotal = [string]$Arr.MemoryDevices }
    $RamTotal = $NA
    if ($TotalBytes -gt 0) { $RamTotal = Gb $TotalBytes 0 } elseif ($CS) { $RamTotal = Gb $CS.TotalPhysicalMemory 1 }
    $MemNote = ''
    if ($Mods.Count -eq 0) { $MemNote = 'Windows did not list the memory modules (some virtual machines and boards do not expose them). Total memory is taken from the system summary.' }
    $Secs.Add((New-InventorySection ('Memory (RAM): total ' + $RamTotal + $(if ($SlotsTotal) { ', ' + $Mods.Count + ' of ' + $SlotsTotal + ' slots used' } else { '' })) 'table' $null @('Slot', 'Size', 'Type', 'Speed', 'Maker', 'Part', 'Serial') $Mods $MemNote))
    $Flat['RAM'] = $RamTotal
    $Flat['RAM modules'] = [string]$Mods.Count
    $Flat['RAM slots'] = $SlotsTotal
    $Flat['RAM type'] = $(if ($Mods.Count -gt 0) { [string]$Mods[0].Type } else { '' })

    # ---------- storage ----------
    Write-Sink $Sink '  > Disks...'
    $Dsk = New-Object System.Collections.Generic.List[object]
    $PhysOk = $false
    try {
        foreach ($P in @(Get-PhysicalDisk -ErrorAction Stop)) {
            $PhysOk = $true
            $DS = ''; if (Test-SerialUsable $P.SerialNumber) { $DS = ([string]$P.SerialNumber).Trim() }
            $Dsk.Add([ordered]@{ Model = [string]$P.FriendlyName; Serial = $DS; Size = (Gb $P.Size 0); Kind = ('{0} {1}' -f $P.MediaType, $P.BusType).Trim(); Health = [string]$P.HealthStatus })
        }
    } catch { }
    if (-not $PhysOk) {
        foreach ($P in (Cim 'Win32_DiskDrive')) {
            $DS = ''; if (Test-SerialUsable $P.SerialNumber) { $DS = ([string]$P.SerialNumber).Trim() }
            $Dsk.Add([ordered]@{ Model = [string]$P.Model; Serial = $DS; Size = (Gb $P.Size 0); Kind = [string]$P.InterfaceType; Health = [string]$P.Status })
        }
    }
    $Secs.Add((New-InventorySection 'Physical disks' 'table' $null @('Model', 'Serial', 'Size', 'Kind', 'Health') $Dsk))
    $Vols = New-Object System.Collections.Generic.List[object]
    foreach ($D in (Cim 'Win32_LogicalDisk' | Where-Object { $_.DriveType -eq 3 })) {
        if (-not $D.Size) { continue }
        $Vols.Add([ordered]@{ Drive = [string]$D.DeviceID; Label = [string]$D.VolumeName; 'File system' = [string]$D.FileSystem; Size = (Gb $D.Size 0); Free = (Gb $D.FreeSpace 0) })
    }
    $Secs.Add((New-InventorySection 'Volumes' 'table' $null @('Drive', 'Label', 'File system', 'Size', 'Free') $Vols))
    $Flat['Disks'] = (($Dsk | ForEach-Object { '{0} {1}' -f $_.Model, $_.Size }) -join ' + ')
    $Flat['Disk serials'] = (($Dsk | Where-Object { $_.Serial } | ForEach-Object { $_.Serial }) -join ' ; ')

    # ---------- graphics ----------
    Write-Sink $Sink '  > Graphics and monitors...'
    $Gpu = New-Object System.Collections.Generic.List[object]
    $GpuReg = @{}
    try {
        foreach ($K in @(Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11cd-b05e-08002be10318}' -ErrorAction Stop | Where-Object { $_.PSChildName -match '^\d{4}$' })) {
            $P = Get-ItemProperty -LiteralPath $K.PSPath -ErrorAction SilentlyContinue
            if ($P -and $P.DriverDesc -and $P.'HardwareInformation.qwMemorySize') { $GpuReg[[string]$P.DriverDesc] = [double]$P.'HardwareInformation.qwMemorySize' }
        }
    } catch { }
    foreach ($V in (Cim 'Win32_VideoController')) {
        $Mem = ''
        if ($GpuReg.ContainsKey([string]$V.Name)) { $Mem = Gb $GpuReg[[string]$V.Name] 0 } elseif ($V.AdapterRAM) { $Mem = (Gb $V.AdapterRAM 1) + ' (may be capped at 4 GB by Windows)' }
        $Res = ''; if ($V.CurrentHorizontalResolution) { $Res = '{0} x {1}' -f $V.CurrentHorizontalResolution, $V.CurrentVerticalResolution }
        $Gpu.Add([ordered]@{ Graphics = [string]$V.Name; Memory = $Mem; Driver = [string]$V.DriverVersion; 'Current resolution' = $Res })
    }
    $Secs.Add((New-InventorySection 'Graphics' 'table' $null @('Graphics', 'Memory', 'Driver', 'Current resolution') $Gpu))
    $Flat['Graphics'] = (($Gpu | ForEach-Object { $_.Graphics }) -join ' ; ')

    # ---------- monitors ----------
    $Mon = @()
    try { $Mon = @(Get-MonitorInfo) } catch { }
    $MonItems = New-Object System.Collections.Generic.List[object]
    $N = 0
    foreach ($M in $Mon) {
        $N++
        $MonItems.Add([ordered]@{ '#' = [string]$N; Maker = [string]$M.Maker; Model = [string]$M.Model; Serial = [string]$M.SerialText; Year = [string]$M.Year; Connection = [string]$M.Connection })
        if ($N -le 4) {
            $Flat[('Monitor {0} model' -f $N)]  = ('{0} {1}' -f $M.Maker, $M.Model).Trim()
            $Flat[('Monitor {0} serial' -f $N)] = $(if ($M.HasSerial) { [string]$M.Serial } else { '' })
        }
    }
    $MonNote = 'Read from each screen''s EDID. A screen that stores no serial is shown as "not exposed by this monitor". Docks, adapters and KVM switches can hide or replace this data.'
    if ($Mon.Count -eq 0) { $MonNote = 'No monitor information could be read (the screen or the graphics driver does not report it).' }
    $Secs.Add((New-InventorySection ('Monitors (' + $Mon.Count + ')') 'table' $null @('#', 'Maker', 'Model', 'Serial', 'Year', 'Connection') $MonItems $MonNote))
    $Flat['Monitors'] = [string]$Mon.Count
    $Text.Add(('Monitors: {0}' -f $Mon.Count))
    foreach ($Ln in @(Get-MonitorLines $Mon -Short)) { $Text.Add('  ' + $Ln) }

    # ---------- network ----------
    Write-Sink $Sink '  > Network adapters...'
    $Net = New-Object System.Collections.Generic.List[object]
    $Mac1 = ''; $Ip1 = ''
    try {
        $Ips = @{}
        foreach ($C in @(Get-NetIPConfiguration -ErrorAction SilentlyContinue)) { if ($C.IPv4Address) { $Ips[[string]$C.InterfaceAlias] = [string]$C.IPv4Address.IPAddress } }
        foreach ($Ad in @(Get-NetAdapter -Physical -ErrorAction Stop)) {
            $Ip = ''; if ($Ips.ContainsKey([string]$Ad.Name)) { $Ip = $Ips[[string]$Ad.Name] }
            $Net.Add([ordered]@{ Adapter = [string]$Ad.InterfaceDescription; Name = [string]$Ad.Name; MAC = [string]$Ad.MacAddress; Status = [string]$Ad.Status; Speed = [string]$Ad.LinkSpeed; IPv4 = $Ip })
            if (-not $Mac1 -and [string]$Ad.Status -eq 'Up') { $Mac1 = [string]$Ad.MacAddress; $Ip1 = $Ip }
        }
    } catch { }
    if ($Net.Count -eq 0) {
        foreach ($Ad in (Cim 'Win32_NetworkAdapter' | Where-Object { $_.PhysicalAdapter -eq $true })) {
            $Net.Add([ordered]@{ Adapter = [string]$Ad.Name; Name = [string]$Ad.NetConnectionID; MAC = [string]$Ad.MACAddress; Status = [string]$Ad.NetEnabled; Speed = ''; IPv4 = '' })
        }
    }
    $Secs.Add((New-InventorySection 'Network adapters (physical)' 'table' $null @('Adapter', 'Name', 'MAC', 'Status', 'Speed', 'IPv4') $Net))
    $Flat['MAC (active adapter)'] = $Mac1
    $Flat['IPv4'] = $Ip1

    # ---------- capabilities and ports ----------
    Write-Sink $Sink '  > Capabilities and ports...'
    $Cap = New-Object System.Collections.Generic.List[object]
    $Usb = @(Cim 'Win32_USBController')
    $UsbNames = @($Usb | ForEach-Object { [string]$_.Name } | Select-Object -Unique)
    Row $Cap 'USB controllers' $(if ($UsbNames.Count -gt 0) { ('{0}: {1}' -f $Usb.Count, ($UsbNames -join '; ')) } else { '' })
    $Fast = @($UsbNames | Where-Object { $_ -match 'USB4|USB 4|Thunderbolt|3\.[0-2]|xHCI|eXtensible' })
    Row $Cap 'USB 3.x / USB4 / Thunderbolt' $(if ($UsbNames.Count -eq 0) { '' } elseif ($Fast.Count -gt 0) { 'Controller present: ' + ($Fast -join '; ') } else { 'No USB 3.x controller name found' })
    $Pnp = @()
    try { $Pnp = @(Get-PnpDevice -PresentOnly -ErrorAction Stop) } catch { }
    $Bt = @($Pnp | Where-Object { $_.Class -eq 'Bluetooth' -and $_.FriendlyName -notmatch 'Enumerator|RFCOMM|Service|Protocol|Transport|LE ' } | ForEach-Object { [string]$_.FriendlyName } | Select-Object -Unique)
    Row $Cap 'Bluetooth' $(if ($Pnp.Count -eq 0) { '' } elseif ($Bt.Count -gt 0) { 'Yes: ' + ($Bt -join '; ') } else { 'No Bluetooth radio found' })
    $Wifi = @($Net | Where-Object { $_.Adapter -match 'Wi-?Fi|Wireless|802\.11|WLAN' })
    Row $Cap 'Wi-Fi' $(if ($Net.Count -eq 0) { '' } elseif ($Wifi.Count -gt 0) { 'Yes: ' + (($Wifi | ForEach-Object { $_.Adapter }) -join '; ') } else { 'No Wi-Fi adapter found' })
    $Cam = @($Pnp | Where-Object { $_.Class -in @('Camera', 'Image') } | ForEach-Object { [string]$_.FriendlyName } | Select-Object -Unique)
    Row $Cap 'Camera' $(if ($Pnp.Count -eq 0) { '' } elseif ($Cam.Count -gt 0) { 'Yes: ' + ($Cam -join '; ') } else { 'No camera found' })
    $Snd = @(Cim 'Win32_SoundDevice' | ForEach-Object { [string]$_.Name } | Select-Object -Unique)
    Row $Cap 'Audio devices' ($Snd -join '; ')
    $Outputs = @()
    foreach ($Cp in (Cim 'WmiMonitorConnectionParams' 'root\wmi')) {
        $T = [int64]$Cp.VideoOutputTechnology
        $Name = switch ($T) { 0 { 'VGA' } 4 { 'DVI' } 5 { 'HDMI' } 6 { 'LVDS (laptop panel)' } 10 { 'DisplayPort' } 11 { 'DisplayPort (internal)' } 13 { 'UDI (internal)' } 14 { 'UDI' } 15 { 'Miracast' } -2147483648 { 'Internal panel' } 2147483648 { 'Internal panel' } default { 'Other (' + $T + ')' } }
        $Outputs += $Name
    }
    Row $Cap 'Video outputs in use' $(if ($Outputs.Count -gt 0) { ($Outputs -join ', ') } else { '' })
    $Con = @(Cim 'Win32_PortConnector' | Where-Object { $_.ExternalReferenceDesignator } | ForEach-Object { [string]$_.ExternalReferenceDesignator } | Select-Object -Unique)
    Row $Cap 'Physical ports (from firmware)' $(if ($Con.Count -gt 0) { $Con -join '; ' } else { 'The firmware does not list the physical ports (common). Windows cannot count them reliably.' })
    $Bat = Cim 'Win32_Battery' | Select-Object -First 1
    Row $Cap 'Battery' $(if ($Bat) { 'Present, charge ' + $Bat.EstimatedChargeRemaining + '%' } else { 'No battery (desktop or not reported)' })
    try {
        $Tpm = Get-Tpm -ErrorAction Stop
        $TpmVer = ''
        try { $TpmVer = [string]((Get-CimInstance -Namespace 'root\cimv2\security\microsofttpm' -ClassName Win32_Tpm -ErrorAction Stop | Select-Object -First 1).SpecVersion -split ',')[0] } catch { }
        Row $Cap 'TPM' $(if ($Tpm.TpmPresent) { 'Present' + $(if ($TpmVer) { ', version ' + $TpmVer } else { '' }) + ', ready: ' + $Tpm.TpmReady } else { 'Not present' })
    } catch { Row $Cap 'TPM' $(if ($IsAdmin) { '' } else { 'Needs Administrator to read' }) }
    try { Row $Cap 'Secure Boot' $(if (Confirm-SecureBootUEFI -ErrorAction Stop) { 'On' } else { 'Off' }) } catch { Row $Cap 'Secure Boot' 'Not available (legacy BIOS, or Administrator needed)' }
    try { $BL = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop; Row $Cap 'BitLocker (system drive)' ([string]$BL.ProtectionStatus) } catch { Row $Cap 'BitLocker (system drive)' $(if ($IsAdmin) { '' } else { 'Needs Administrator to read' }) }
    try { $M = Get-MpComputerStatus -ErrorAction Stop; Row $Cap 'Antivirus (Defender)' $(if ($M.AntivirusEnabled) { 'Enabled' } else { 'Disabled' }) } catch { Row $Cap 'Antivirus (Defender)' 'Not available (another antivirus may be installed)' }
    $Secs.Add((New-InventorySection 'Capabilities and connections (as far as Windows exposes them)' 'kv' $Cap))
    $Flat['Bluetooth'] = $(if ($Bt.Count -gt 0) { 'Yes' } elseif ($Pnp.Count -gt 0) { 'No' } else { '' })
    $Flat['Wi-Fi'] = $(if ($Wifi.Count -gt 0) { 'Yes' } elseif ($Net.Count -gt 0) { 'No' } else { '' })
    $Flat['Camera'] = $(if ($Cam.Count -gt 0) { 'Yes' } elseif ($Pnp.Count -gt 0) { 'No' } else { '' })
    $Flat['Battery'] = $(if ($Bat) { 'Yes' } else { 'No' })
    if (-not $IsAdmin) { $Notes.Add('The program was not started as Administrator, so TPM, BitLocker and some firmware values may show as unavailable. Run it as Administrator for a complete report.') }

    # ---------- printers ----------
    $Prn = New-Object System.Collections.Generic.List[object]
    try { foreach ($P in @(Get-Printer -ErrorAction Stop)) { $Prn.Add([ordered]@{ Printer = [string]$P.Name; Driver = [string]$P.DriverName; Port = [string]$P.PortName }) } } catch { }
    $Secs.Add((New-InventorySection 'Printers' 'table' $null @('Printer', 'Driver', 'Port') $Prn))

    # ---------- software ----------
    Write-Sink $Sink '  > Installed software...'
    $Soft = New-Object System.Collections.Generic.List[object]
    $Keys = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*')
    $Seen = @{}
    foreach ($K in $Keys) {
        foreach ($I in @(Get-ItemProperty -Path $K -ErrorAction SilentlyContinue)) {
            if ($I.DisplayName -and -not $I.SystemComponent -and -not $I.ParentKeyName) {
                $Key = ('{0}|{1}' -f $I.DisplayName, $I.DisplayVersion)
                if ($Seen.ContainsKey($Key)) { continue }
                $Seen[$Key] = $true
                $Date = [string]$I.InstallDate
                if ($Date -match '^\d{8}$') { $Date = $Date.Substring(0, 4) + '-' + $Date.Substring(4, 2) + '-' + $Date.Substring(6, 2) }
                $Soft.Add([ordered]@{ Name = [string]$I.DisplayName; Version = [string]$I.DisplayVersion; Publisher = [string]$I.Publisher; Installed = $Date })
            }
        }
    }
    $SoftSorted = @($Soft | Sort-Object { $_.Name })
    $Secs.Add((New-InventorySection ('Installed software (' + $SoftSorted.Count + ')') 'table' $null @('Name', 'Version', 'Publisher', 'Installed') $SoftSorted 'Desktop programs from the Windows uninstall list. Store apps and portable programs are not included.'))
    $Flat['Installed programs'] = [string]$SoftSorted.Count
    $Text.Add(('Installed programs: {0}' -f $SoftSorted.Count))

    # ---------- write files ----------
    $Model = [pscustomobject]@{ Computer = $env:COMPUTERNAME; Date = [string]$A.Date; Client = [string]$A.Client; Tech = [string]$A.Tech; LogoB64 = [string]$A.LogoB64; Sections = @($Secs.ToArray()); Notes = @($Notes.ToArray()) }
    $Html = ConvertTo-InventoryHtml $Model
    [System.IO.File]::WriteAllText([string]$A.Path, $Html, (New-Object System.Text.UTF8Encoding($true)))
    $XlsxOk = $false
    if ($A.XlsxPath) {
        try { ConvertTo-InventoryXlsx $Model ([string]$A.XlsxPath); $XlsxOk = $true } catch { $Notes.Add('The Excel file could not be written: ' + $_.Exception.Message) }
    }
    $Csv = ConvertTo-InventoryCsv $Flat
    [System.IO.File]::WriteAllText([string]$A.CsvPath, $Csv, (New-Object System.Text.UTF8Encoding($true)))

    $Text.Add('')
    $Text.Add('HTML report: ' + [string]$A.Path)
    if ($XlsxOk) { $Text.Add('Excel report: ' + [string]$A.XlsxPath) }
    $Text.Add('CSV row (for pasting into an inventory sheet): ' + [string]$A.CsvPath)
    foreach ($Nt in $Notes) { $Text.Add('Note: ' + $Nt) }
    return (New-OpResult $true ('Inventory report saved: ' + [string]$A.Path) ($Text -join "`r`n") $A.Path)
}

function ConvertTo-SafeFileName {
    # Turns a user name into a safe Windows file name (no \ / : * ? " < > | or control characters, no trailing dots/spaces,
    # no reserved device names, at most 80 characters). Never returns an empty name.
    param([string]$Name, [string]$Fallback = 'Unknown-user')

    $Clean = ([string]$Name) -replace '[\\/:*?"<>|\x00-\x1F]', '_'
    $Clean = ($Clean -replace '\s+', ' ').Trim().TrimEnd('.', ' ')
    if ($Clean.Length -gt 80) { $Clean = $Clean.Substring(0, 80).TrimEnd('.', ' ') }
    if ($Clean -notmatch '[^_\s]') { $Clean = '' }
    if ($Clean -match '^(CON|PRN|AUX|NUL|COM\d|LPT\d)(\..*)?$') { $Clean = '_' + $Clean }
    if (-not $Clean) { $Clean = $Fallback }
    return $Clean
}

function Get-InventoryFilePaths {
    # Folder\<user name>.html and .csv. When either file already exists a time stamp is added, so an earlier report is never overwritten.
    param([string]$Folder, [string]$UserName, [datetime]$Now = (Get-Date))

    $Base = ConvertTo-SafeFileName $UserName
    $Html = Join-Path $Folder ($Base + '.html')
    $Csv  = Join-Path $Folder ($Base + '.csv')
    $Xlsx = Join-Path $Folder ($Base + '.xlsx')
    if ((Test-Path -LiteralPath $Html) -or (Test-Path -LiteralPath $Csv) -or (Test-Path -LiteralPath $Xlsx)) {
        $Base = '{0}_{1}' -f $Base, $Now.ToString('yyyyMMdd_HHmmss')
        $Html = Join-Path $Folder ($Base + '.html')
        $Csv  = Join-Path $Folder ($Base + '.csv')
        $Xlsx = Join-Path $Folder ($Base + '.xlsx')
    }
    return [pscustomobject]@{ Html = $Html; Csv = $Csv; Xlsx = $Xlsx; Name = $Base }
}
