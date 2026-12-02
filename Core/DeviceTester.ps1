# ==========================================================
# DEVICE TESTER ENGINE (one-click test of a laptop or PC)
#   Part 1: result model, verdict rules, pure calculations (all testable without Windows).
#   Part 2: collectors (read-only Windows reads), stress tests, state file, report model.
#   Rules that never change:
#     - every test gives ONE status: PASS, WARN, FAIL, SKIPPED (not run) or UNABLE (could not be tested, with the reason);
#     - a failed read is never a pass: it is UNABLE, and an important area that is UNABLE or SKIPPED makes the verdict INCOMPLETE;
#     - nothing is repaired, deleted or changed. Stress tests only load CPU, memory and a temporary file that is removed.
#   Dot-sourced by IT-HelpDeskPro.ps1 and inlined by build/bundle.py. Worker runspaces get the names in $script:DeviceTesterHelperNames.
# ==========================================================


function New-TestResult {
    # Area: Identity, Locks, Storage, Memory, Cooling, Stability, Battery, Errors, Devices, Windows, Security, Keyboard, Screen, Graphics, Camera, Audio, Ports, Touchpad, Physical
    param([string]$Area, [string]$Name, [string]$Status, [string]$Summary = '', [string]$Detail = '', [string]$Source = '')

    if (@('PASS', 'WARN', 'FAIL', 'SKIPPED', 'UNABLE') -notcontains $Status) { $Status = 'UNABLE'; if (-not $Summary) { $Summary = 'Invalid status given to the test result.' } }
    return [pscustomobject]@{ Area = $Area; Name = $Name; Status = $Status; Summary = $Summary; Detail = $Detail; Source = $Source }
}

function Get-DtRequiredAreas {
    # The areas that must have a real answer (not only UNABLE/SKIPPED) before the verdict may say anything other than INCOMPLETE.
    param([string]$Level = 'Standard', [bool]$IsLaptop = $true)

    $Need = New-Object System.Collections.Generic.List[string]
    foreach ($A in 'Identity', 'Storage', 'Memory', 'Errors') { $Need.Add($A) }
    if ($IsLaptop) { $Need.Add('Battery') }
    if ($Level -eq 'Standard' -or $Level -eq 'Full') {
        $Need.Add('Stability')
        $Need.Add('Keyboard')
        $Need.Add('Screen')
    }
    if ($Level -eq 'Full') {
        foreach ($A in 'Graphics', 'Audio', 'Ports') { $Need.Add($A) }
        if ($IsLaptop) { $Need.Add('Camera') }
    }
    return @($Need.ToArray())
}

function Get-TestVerdict {
    # Order of precedence: any FAIL -> DO NOT BUY; else an important area with no real answer -> INCOMPLETE; else any WARN -> BUY WITH CAUTION; else GOOD TO BUY.
    # Returns Verdict, Reasons (why), NotTested (every UNABLE/SKIPPED item), Counts.
    param($Results, [string]$Level = 'Standard', [bool]$IsLaptop = $true)

    $All = @($Results | Where-Object { $null -ne $_ })
    $Reasons = New-Object System.Collections.Generic.List[string]
    $NotTested = New-Object System.Collections.Generic.List[string]
    $Counts = [ordered]@{ PASS = 0; WARN = 0; FAIL = 0; SKIPPED = 0; UNABLE = 0 }

    foreach ($R in $All) {
        $Counts[[string]$R.Status] = [int]$Counts[[string]$R.Status] + 1
        if ($R.Status -eq 'UNABLE' -or $R.Status -eq 'SKIPPED') { $NotTested.Add(('{0} / {1} ({2}): {3}' -f $R.Area, $R.Name, $R.Status, $R.Summary)) }
    }

    $Fails = @($All | Where-Object { $_.Status -eq 'FAIL' })
    $Warns = @($All | Where-Object { $_.Status -eq 'WARN' })
    $Missing = New-Object System.Collections.Generic.List[string]
    foreach ($Area in (Get-DtRequiredAreas -Level $Level -IsLaptop $IsLaptop)) {
        $Real = @($All | Where-Object { $_.Area -eq $Area -and ($_.Status -eq 'PASS' -or $_.Status -eq 'WARN' -or $_.Status -eq 'FAIL') })
        if ($Real.Count -eq 0) { $Missing.Add($Area) }
    }

    $Verdict = 'GOOD TO BUY'
    if ($Fails.Count -gt 0) {
        $Verdict = 'DO NOT BUY'
        foreach ($F in $Fails) { $Reasons.Add(('{0}: {1}' -f $F.Area, $F.Summary)) }
    }
    elseif ($Missing.Count -gt 0) {
        $Verdict = 'INCOMPLETE'
        $Reasons.Add('Not enough was tested to decide. Missing areas: ' + ($Missing -join ', ') + '.')
        foreach ($W in $Warns) { $Reasons.Add(('{0}: {1}' -f $W.Area, $W.Summary)) }
    }
    elseif ($Warns.Count -gt 0) {
        $Verdict = 'BUY WITH CAUTION'
        foreach ($W in $Warns) { $Reasons.Add(('{0}: {1}' -f $W.Area, $W.Summary)) }
    }
    else { $Reasons.Add('Every test that ran passed.') }

    return [pscustomobject]@{
        Verdict      = $Verdict
        Reasons      = @($Reasons.ToArray())
        NotTested    = @($NotTested.ToArray())
        MissingAreas = @($Missing.ToArray())
        Counts       = $Counts
        Level        = $Level
    }
}

# ---------- small pure calculations ----------

function Get-BatteryHealth {
    # Health % = full-charge capacity / design capacity. Returns $null when a number is missing or not plausible.
    param($Design, $Full)

    $D = 0.0; $F = 0.0
    if (-not [double]::TryParse([string]$Design, [ref]$D)) { return $null }
    if (-not [double]::TryParse([string]$Full, [ref]$F)) { return $null }
    if ($D -le 0 -or $F -le 0) { return $null }
    $P = [math]::Round(($F / $D) * 100, 0)
    if ($P -gt 130) { return $null }
    if ($P -gt 100) { $P = 100 }
    return [int]$P
}

function Get-BatteryResult {
    param($HealthPct, $Cycles, [bool]$Present = $true, [bool]$IsLaptop = $true)

    if (-not $IsLaptop -and -not $Present) { return (New-TestResult 'Battery' 'Battery health' 'SKIPPED' 'This is a desktop, no battery.') }
    if (-not $Present) { return (New-TestResult 'Battery' 'Battery health' 'WARN' 'No battery was detected in a laptop. It may be missing, dead or replaced with a part Windows cannot read.') }
    if ($null -eq $HealthPct) { return (New-TestResult 'Battery' 'Battery health' 'UNABLE' 'The battery does not report its design and full-charge capacity.' 'Some replaced or third-party batteries hide these numbers.') }

    $Cy = ''
    if ($null -ne $Cycles -and [string]$Cycles -ne '') { $Cy = (', {0} charge cycles' -f $Cycles) }
    if ($HealthPct -lt 50) { return (New-TestResult 'Battery' 'Battery health' 'FAIL' ('Battery health is {0}% (limit 50%){1}. Expect a replacement soon.' -f $HealthPct, $Cy)) }
    if ($HealthPct -lt 70) { return (New-TestResult 'Battery' 'Battery health' 'WARN' ('Battery health is {0}% (50 to 70% is worn){1}.' -f $HealthPct, $Cy)) }
    $C = 0
    if ($null -ne $Cycles -and [int]::TryParse([string]$Cycles, [ref]$C) -and $C -gt 800) { return (New-TestResult 'Battery' 'Battery health' 'WARN' ('Battery health is {0}% but it has {1} charge cycles (heavily used).' -f $HealthPct, $C)) }
    return (New-TestResult 'Battery' 'Battery health' 'PASS' ('Battery health is {0}%{1}.' -f $HealthPct, $Cy))
}

function Get-DiskHealthResult {
    # P: Model, MediaType, HealthStatus, OperationalStatus, SizeGB, Wear (percent used, SSD), PowerOnHours, TemperatureC, ReadErrors, Reallocated, Pending, Uncorrectable, CriticalWarning, Source
    param($P)

    $Name = ('Drive: ' + [string]$P.Model)
    $Src = [string]$P.Source
    $Bad = New-Object System.Collections.Generic.List[string]
    $Warn = New-Object System.Collections.Generic.List[string]
    $Info = New-Object System.Collections.Generic.List[string]

    function Num { param($V) $N = 0.0; if ($null -ne $V -and [double]::TryParse([string]$V, [ref]$N)) { return $N }; return $null }

    $H = [string]$P.HealthStatus
    if ($H -and $H -ne 'Healthy' -and $H -ne 'Unknown') { $Bad.Add(('Windows reports the drive as "{0}"' -f $H)) }
    $Op = [string]$P.OperationalStatus
    if ($Op -and $Op -notmatch 'OK' -and $Op -ne 'Unknown') { $Bad.Add(('operational status "{0}"' -f $Op)) }
    $Re = Num $P.Reallocated; if ($null -ne $Re -and $Re -gt 0) { if ($Re -ge 50) { $Bad.Add(('{0} reallocated sectors' -f $Re)) } else { $Warn.Add(('{0} reallocated sectors' -f $Re)) } }
    $Pe = Num $P.Pending; if ($null -ne $Pe -and $Pe -gt 0) { $Bad.Add(('{0} pending (unreadable) sectors' -f $Pe)) }
    $Un = Num $P.Uncorrectable; if ($null -ne $Un -and $Un -gt 0) { $Bad.Add(('{0} uncorrectable errors' -f $Un)) }
    $Rd = Num $P.ReadErrors; if ($null -ne $Rd -and $Rd -gt 0) { $Warn.Add(('{0} read errors' -f $Rd)) }
    $Cw = Num $P.CriticalWarning; if ($null -ne $Cw -and $Cw -gt 0) { $Bad.Add('the drive raises a critical warning flag') }
    $W = Num $P.Wear
    if ($null -ne $W) { if ($W -ge 95) { $Bad.Add(('{0}% of the SSD life is used' -f [int]$W)) } elseif ($W -ge 80) { $Warn.Add(('{0}% of the SSD life is used' -f [int]$W)) } else { $Info.Add(('SSD wear {0}%' -f [int]$W)) } }
    $T = Num $P.TemperatureC; if ($null -ne $T -and $T -gt 0) { if ($T -ge 70) { $Warn.Add(('drive temperature {0} C' -f [int]$T)) } else { $Info.Add(('{0} C' -f [int]$T)) } }
    $Hr = Num $P.PowerOnHours; if ($null -ne $Hr) { $Info.Add(('{0} power-on hours' -f [int]$Hr)); if ($Hr -gt 35000) { $Warn.Add(('very long use ({0} hours)' -f [int]$Hr)) } }
    if ($null -eq $W -and $null -eq $Re -and $null -eq $Pe -and $null -eq $Un -and $null -eq $Rd -and -not $H) {
        return (New-TestResult 'Storage' $Name 'UNABLE' 'Windows did not give any health data for this drive.' '' $Src)
    }

    $Detail = ($Info -join ', ')
    if ($Bad.Count -gt 0) { return (New-TestResult 'Storage' $Name 'FAIL' (($Bad + $Warn) -join '; ') $Detail $Src) }
    if ($Warn.Count -gt 0) { return (New-TestResult 'Storage' $Name 'WARN' ($Warn -join '; ') $Detail $Src) }
    $Msg = 'Healthy'
    if ($Detail) { $Msg += ': ' + $Detail }
    if ($null -eq $W -and $null -eq $Re) { return (New-TestResult 'Storage' $Name 'PASS' ($Msg + ' (Windows summary only; no detailed SMART data was available).') '' $Src) }
    return (New-TestResult 'Storage' $Name 'PASS' $Msg '' $Src)
}

function ConvertFrom-SmartctlJson {
    # Reads the output of "smartctl -a -j <device>" (free smartmontools). Returns the same property names Get-DiskHealthResult uses, or $null.
    param([string]$Json)

    $O = $null
    try { $O = $Json | ConvertFrom-Json -ErrorAction Stop } catch { return $null }
    if ($null -eq $O) { return $null }

    $R = [ordered]@{ Model = ''; HealthStatus = ''; Wear = $null; PowerOnHours = $null; TemperatureC = $null; ReadErrors = $null; Reallocated = $null; Pending = $null; Uncorrectable = $null; CriticalWarning = $null; Source = 'smartctl' }
    if ($O.PSObject.Properties['model_name']) { $R.Model = [string]$O.model_name }
    if ($O.PSObject.Properties['smart_status'] -and $O.smart_status -and $O.smart_status.PSObject.Properties['passed']) {
        if ($O.smart_status.passed) { $R.HealthStatus = 'Healthy' } else { $R.HealthStatus = 'SMART FAILED' }
    }
    if ($O.PSObject.Properties['power_on_time'] -and $O.power_on_time) { $R.PowerOnHours = $O.power_on_time.hours }
    if ($O.PSObject.Properties['temperature'] -and $O.temperature) { $R.TemperatureC = $O.temperature.current }
    $Nv = $null
    if ($O.PSObject.Properties['nvme_smart_health_information_log']) { $Nv = $O.nvme_smart_health_information_log }
    if ($Nv) {
        if ($Nv.PSObject.Properties['percentage_used']) { $R.Wear = $Nv.percentage_used }
        if ($Nv.PSObject.Properties['critical_warning']) { $R.CriticalWarning = $Nv.critical_warning }
        if ($Nv.PSObject.Properties['media_errors']) { $R.Uncorrectable = $Nv.media_errors }
        if ($Nv.PSObject.Properties['power_on_hours'] -and $null -eq $R.PowerOnHours) { $R.PowerOnHours = $Nv.power_on_hours }
    }
    if ($O.PSObject.Properties['ata_smart_attributes'] -and $O.ata_smart_attributes -and $O.ata_smart_attributes.PSObject.Properties['table']) {
        foreach ($A in @($O.ata_smart_attributes.table)) {
            $Raw = $null
            if ($A.raw -and $A.raw.PSObject.Properties['value']) { $Raw = $A.raw.value }
            switch ([int]$A.id) {
                5   { $R.Reallocated = $Raw }
                9   { if ($null -eq $R.PowerOnHours) { $R.PowerOnHours = $Raw } }
                197 { $R.Pending = $Raw }
                198 { $R.Uncorrectable = $Raw }
                177 { if ($null -eq $R.Wear -and $A.PSObject.Properties['value']) { $R.Wear = (100 - [int]$A.value) } }
                231 { if ($null -eq $R.Wear -and $A.PSObject.Properties['value']) { $R.Wear = (100 - [int]$A.value) } }
            }
        }
    }
    return [pscustomobject]$R
}

function Get-MemoryLayoutResults {
    # Modules: objects with Capacity (bytes), Speed (MHz), Manufacturer, Slot. SlotCount = slots on the board (0 = unknown). TotalVisibleKB = what Windows can use.
    param($Modules, [int]$SlotCount = 0, [double]$TotalVisibleKB = 0)

    $Out = New-Object System.Collections.Generic.List[object]
    $Mods = @($Modules | Where-Object { $null -ne $_ })
    if ($Mods.Count -eq 0) { $Out.Add((New-TestResult 'Memory' 'Installed modules' 'UNABLE' 'Windows did not list any memory module.' 'Some systems with soldered memory do not report modules.')); return @($Out.ToArray()) }

    $Total = 0.0
    foreach ($M in $Mods) { $Total += [double]$M.Capacity }
    $TotalGB = [math]::Round($Total / 1GB, 1)
    $Line = ($Mods | ForEach-Object { '{0} GB {1} MHz {2} ({3})' -f ([math]::Round([double]$_.Capacity / 1GB, 0)), $_.Speed, [string]$_.Manufacturer, [string]$_.Slot }) -join '; '
    $Out.Add((New-TestResult 'Memory' 'Installed modules' 'PASS' ('{0} GB in {1} module(s)' -f $TotalGB, $Mods.Count) $Line 'Win32_PhysicalMemory'))

    if ($SlotCount -gt 0) {
        $Free = $SlotCount - $Mods.Count
        if ($Mods.Count -gt $SlotCount) { $Out.Add((New-TestResult 'Memory' 'Slots' 'WARN' ('{0} modules reported for {1} slots (soldered memory or a wrong report).' -f $Mods.Count, $SlotCount))) }
        else { $Out.Add((New-TestResult 'Memory' 'Slots' 'PASS' ('{0} of {1} slots used, {2} free.' -f $Mods.Count, $SlotCount, $Free) '' 'Win32_PhysicalMemoryArray')) }
    }
    else { $Out.Add((New-TestResult 'Memory' 'Slots' 'UNABLE' 'The number of memory slots on the board is not reported.')) }

    $Sizes = @($Mods | ForEach-Object { [double]$_.Capacity } | Sort-Object -Unique)
    $Speeds = @($Mods | ForEach-Object { [string]$_.Speed } | Where-Object { $_ } | Sort-Object -Unique)
    if ($Mods.Count -ge 2 -and ($Sizes.Count -gt 1 -or $Speeds.Count -gt 1)) {
        $Out.Add((New-TestResult 'Memory' 'Module match' 'WARN' 'The memory modules have different sizes or speeds. Dual-channel speed may be lost.' $Line))
    }
    elseif ($Mods.Count -ge 2) { $Out.Add((New-TestResult 'Memory' 'Module match' 'PASS' 'The modules match (same size and speed), so dual-channel is possible.')) }
    elseif ($Mods.Count -eq 1 -and $SlotCount -ge 2) { $Out.Add((New-TestResult 'Memory' 'Module match' 'WARN' 'Only one module is installed, so the memory runs in single-channel mode (slower).')) }

    if ($TotalVisibleKB -gt 0) {
        $VisGB = [math]::Round($TotalVisibleKB / 1MB, 1)
        $Gap = 1 - ($TotalVisibleKB * 1KB) / $Total
        if ($Gap -gt 0.30) { $Out.Add((New-TestResult 'Memory' 'Usable memory' 'WARN' ('Windows can use {0} GB of the {1} GB installed. A large part is reserved (shared graphics) or a module/slot is not working.' -f $VisGB, $TotalGB))) }
        else { $Out.Add((New-TestResult 'Memory' 'Usable memory' 'PASS' ('Windows can use {0} GB of the {1} GB installed.' -f $VisGB, $TotalGB))) }
    }
    return @($Out.ToArray())
}

function Compare-DeviceClaims {
    # Claims: CpuText, RamGB, DiskGB (what the seller advertised; empty = not given). Actual: CpuName, RamGB (installed), DiskGB (largest drive).
    param($Claims, $Actual)

    $Out = New-Object System.Collections.Generic.List[object]
    $Given = 0

    $C = ([string]$Claims.CpuText).Trim()
    if ($C) {
        $Given++
        $Norm = { param($T) (([string]$T).ToLowerInvariant() -replace '\(r\)|\(tm\)|cpu|processor|intel|amd|core|ryzen|@.*$', ' ' -replace '[^a-z0-9\-]+', ' ').Trim() }
        $Want = & $Norm $C
        $Have = & $Norm $Actual.CpuName
        $Tokens = @($Want -split ' ' | Where-Object { $_ })
        $Miss = @($Tokens | Where-Object { $Have -notmatch [regex]::Escape($_) })
        if ($Tokens.Count -eq 0) { $Out.Add((New-TestResult 'Identity' 'Claim: processor' 'UNABLE' 'The advertised processor text could not be compared.')) }
        elseif ($Miss.Count -eq 0) { $Out.Add((New-TestResult 'Identity' 'Claim: processor' 'PASS' ('Matches the advertisement ({0}).' -f $Actual.CpuName))) }
        else { $Out.Add((New-TestResult 'Identity' 'Claim: processor' 'FAIL' ('Advertised "{0}" but the processor is "{1}".' -f $C, $Actual.CpuName))) }
    }

    $Rg = 0.0
    if ([double]::TryParse(([string]$Claims.RamGB).Trim(), [ref]$Rg) -and $Rg -gt 0) {
        $Given++
        $Have = [double]$Actual.RamGB
        if ($Have -le 0) { $Out.Add((New-TestResult 'Identity' 'Claim: memory' 'UNABLE' 'The installed memory size is unknown.')) }
        elseif ($Have -ge ($Rg * 0.97)) { $Out.Add((New-TestResult 'Identity' 'Claim: memory' 'PASS' ('{0} GB installed, advertised {1} GB.' -f $Have, $Rg))) }
        else { $Out.Add((New-TestResult 'Identity' 'Claim: memory' 'FAIL' ('Only {0} GB installed, advertised {1} GB.' -f $Have, $Rg))) }
    }

    $Dg = 0.0
    if ([double]::TryParse(([string]$Claims.DiskGB).Trim(), [ref]$Dg) -and $Dg -gt 0) {
        $Given++
        $Have = [double]$Actual.DiskGB
        # a drive sold as 512 GB shows about 476 GB in Windows (decimal vs binary GB): allow that, not more
        $Low = $Dg * 0.90
        if ($Have -le 0) { $Out.Add((New-TestResult 'Identity' 'Claim: storage' 'UNABLE' 'The drive size is unknown.')) }
        elseif ($Have -ge $Low) { $Out.Add((New-TestResult 'Identity' 'Claim: storage' 'PASS' ('Largest drive {0} GB, advertised {1} GB (Windows shows about 7% less than the sticker size).' -f $Have, $Dg))) }
        else { $Out.Add((New-TestResult 'Identity' 'Claim: storage' 'FAIL' ('Largest drive is {0} GB, advertised {1} GB.' -f $Have, $Dg))) }
    }

    if ($Given -eq 0) { $Out.Add((New-TestResult 'Identity' 'Seller claims' 'SKIPPED' 'No advertised specifications were entered, so nothing was compared.')) }
    return @($Out.ToArray())
}

function Get-EventsResults {
    # Counts over the checked period: KernelPower41, WheaErrors, DiskErrors, BugChecks, LogCleared, Minidumps, OldestEventDays (age of the oldest System event; small = history is short).
    param($C, [int]$Days = 90)

    $Out = New-Object System.Collections.Generic.List[object]
    function N { param($V) $X = 0; if ($null -ne $V -and [int]::TryParse([string]$V, [ref]$X)) { return $X }; return 0 }

    $Kp = N $C.KernelPower41
    if ($Kp -ge 8) { $Out.Add((New-TestResult 'Errors' 'Unexpected shutdowns' 'FAIL' ('{0} unexpected shutdowns or power losses in {1} days. This points to a power, board or overheating fault.' -f $Kp, $Days))) }
    elseif ($Kp -ge 3) { $Out.Add((New-TestResult 'Errors' 'Unexpected shutdowns' 'WARN' ('{0} unexpected shutdowns in {1} days.' -f $Kp, $Days))) }
    else { $Out.Add((New-TestResult 'Errors' 'Unexpected shutdowns' 'PASS' ('{0} unexpected shutdown(s) in {1} days.' -f $Kp, $Days))) }

    $Wh = N $C.WheaErrors
    if ($Wh -ge 3) { $Out.Add((New-TestResult 'Errors' 'Hardware errors (WHEA)' 'FAIL' ('{0} hardware error events from the processor, memory or board in {1} days.' -f $Wh, $Days))) }
    elseif ($Wh -ge 1) { $Out.Add((New-TestResult 'Errors' 'Hardware errors (WHEA)' 'WARN' ('{0} hardware error event(s) in {1} days.' -f $Wh, $Days))) }
    else { $Out.Add((New-TestResult 'Errors' 'Hardware errors (WHEA)' 'PASS' 'No hardware error events.')) }

    $Dk = N $C.DiskErrors
    if ($Dk -ge 5) { $Out.Add((New-TestResult 'Errors' 'Disk errors' 'FAIL' ('{0} disk or file system error events in {1} days.' -f $Dk, $Days))) }
    elseif ($Dk -ge 1) { $Out.Add((New-TestResult 'Errors' 'Disk errors' 'WARN' ('{0} disk or file system error event(s) in {1} days.' -f $Dk, $Days))) }
    else { $Out.Add((New-TestResult 'Errors' 'Disk errors' 'PASS' 'No disk error events.')) }

    $Bc = (N $C.BugChecks) + (N $C.Minidumps)
    if ($Bc -ge 6) { $Out.Add((New-TestResult 'Errors' 'Blue-screen crashes' 'FAIL' ('{0} crash records (blue screens) found.' -f $Bc))) }
    elseif ($Bc -ge 2) { $Out.Add((New-TestResult 'Errors' 'Blue-screen crashes' 'WARN' ('{0} crash records (blue screens) found.' -f $Bc))) }
    else { $Out.Add((New-TestResult 'Errors' 'Blue-screen crashes' 'PASS' ('{0} crash record(s).' -f $Bc))) }

    if ((N $C.LogCleared) -gt 0) { $Out.Add((New-TestResult 'Errors' 'Event log history' 'WARN' 'The Windows event log was cleared. A seller may have erased the history of earlier faults.')) }
    elseif ($null -ne $C.OldestEventDays -and [string]$C.OldestEventDays -ne '' -and (N $C.OldestEventDays) -lt 5) { $Out.Add((New-TestResult 'Errors' 'Event log history' 'WARN' ('The event history only goes back {0} day(s). Windows may have been reinstalled recently, so older faults are not visible.' -f (N $C.OldestEventDays)))) }
    return @($Out.ToArray())
}

function Get-StressAnalysis {
    # Samples: objects with Sec, TempC (or $null), PerfPct (processor performance in percent of base clock, or $null), CpuLoad. Completed = the stress ran to the end.
    param($Samples, [bool]$Completed = $true)

    $Out = New-Object System.Collections.Generic.List[object]
    $S = @($Samples | Where-Object { $null -ne $_ })
    if (-not $Completed) { $Out.Add((New-TestResult 'Stability' 'CPU stress' 'FAIL' 'The stress test did not finish (it stopped with an error).')); return @($Out.ToArray()) }
    if ($S.Count -lt 3) { $Out.Add((New-TestResult 'Stability' 'CPU stress' 'UNABLE' 'Too few measurements were collected during the stress test.')); return @($Out.ToArray()) }

    $Out.Add((New-TestResult 'Stability' 'CPU stress' 'PASS' ('Ran {0} seconds at full load without a crash or freeze.' -f [int]$S[-1].Sec)))

    $Temps = @($S | Where-Object { $null -ne $_.TempC -and [double]$_.TempC -gt 0 })
    if ($Temps.Count -ge 3) {
        $Max = [math]::Round((($Temps | ForEach-Object { [double]$_.TempC } | Measure-Object -Maximum).Maximum), 0)
        if ($Max -ge 100) { $Out.Add((New-TestResult 'Cooling' 'Temperature' 'FAIL' ('Reached {0} C under load (limit 100 C). The cooling is not working properly.' -f $Max))) }
        elseif ($Max -ge 92) { $Out.Add((New-TestResult 'Cooling' 'Temperature' 'WARN' ('Reached {0} C under load (above 92 C).' -f $Max))) }
        else { $Out.Add((New-TestResult 'Cooling' 'Temperature' 'PASS' ('Highest temperature under load was {0} C.' -f $Max))) }
    }
    else { $Out.Add((New-TestResult 'Cooling' 'Temperature' 'UNABLE' 'This PC does not expose its temperature to Windows, so the cooling could not be measured.')) }

    $Perf = @($S | Where-Object { $null -ne $_.PerfPct -and [double]$_.PerfPct -gt 0 })
    if ($Perf.Count -ge 6) {
        $Third = [math]::Max(1, [int][math]::Floor($Perf.Count / 3))
        $First = ($Perf[0..($Third - 1)] | ForEach-Object { [double]$_.PerfPct } | Measure-Object -Average).Average
        $Lastp = ($Perf[($Perf.Count - $Third)..($Perf.Count - 1)] | ForEach-Object { [double]$_.PerfPct } | Measure-Object -Average).Average
        $Drop = 0
        if ($First -gt 0) { $Drop = [math]::Round((1 - $Lastp / $First) * 100, 0) }
        $Hot = ($Temps.Count -ge 3 -and (($Temps | ForEach-Object { [double]$_.TempC } | Measure-Object -Maximum).Maximum -ge 85))
        if ($Drop -ge 30) { $Out.Add((New-TestResult 'Cooling' 'Throttling' 'WARN' ('The processor slowed down by {0}% during the test (heat or power limit).' -f $Drop))) }
        elseif ($Drop -ge 15 -and $Hot) { $Out.Add((New-TestResult 'Cooling' 'Throttling' 'WARN' ('The processor slowed down by {0}% while hot.' -f $Drop))) }
        else { $Out.Add((New-TestResult 'Cooling' 'Throttling' 'PASS' 'The processor kept its speed during the test.')) }
    }
    else { $Out.Add((New-TestResult 'Cooling' 'Throttling' 'UNABLE' 'The processor speed could not be measured during the test.')) }
    return @($Out.ToArray())
}

function Get-KeyboardResult {
    # Expected = key names the layout has; Pressed = names detected; Optional = names that do not count as missing (Fn, media keys).
    param($Expected, $Pressed, $Optional = @())

    $P = @{}; foreach ($K in @($Pressed)) { $P[[string]$K] = $true }
    $O = @{}; foreach ($K in @($Optional)) { $O[[string]$K] = $true }
    $Req = @($Expected | Where-Object { -not $O.ContainsKey([string]$_) })
    $Missing = @($Req | Where-Object { -not $P.ContainsKey([string]$_) })
    $Ok = $Req.Count - $Missing.Count
    if ($Req.Count -eq 0) { return (New-TestResult 'Keyboard' 'Keys' 'UNABLE' 'No key list was available.') }
    if ($Missing.Count -eq 0) { return (New-TestResult 'Keyboard' 'Keys' 'PASS' ('All {0} keys were detected.' -f $Req.Count)) }
    $List = ($Missing | Select-Object -First 25) -join ', '
    if ($Missing.Count -ge 4) { return (New-TestResult 'Keyboard' 'Keys' 'FAIL' ('{0} of {1} keys not detected: {2}' -f $Missing.Count, $Req.Count, $List)) }
    return (New-TestResult 'Keyboard' 'Keys' 'WARN' ('{0} of {1} keys not detected: {2}' -f $Missing.Count, $Req.Count, $List))
}

function Get-PhysicalCheckResults {
    # Checked = hashtable key -> $true for each problem the user ticked.
    param($Checked)

    $Table = @(
        @('ScreenCrack', 'FAIL', 'Cracked or badly damaged screen'),
        @('BodyDent', 'WARN', 'Dents or cracks in the body'),
        @('Scratches', 'WARN', 'Visible scratches or wear on the lid, palm rest or screen'),
        @('HingeLoose', 'WARN', 'Loose or cracked hinges'),
        @('ScrewsMissing', 'WARN', 'Missing or damaged screws'),
        @('CoverOpened', 'WARN', 'The bottom cover shows signs of having been opened or repaired'),
        @('Liquid', 'FAIL', 'Signs of liquid damage or corrosion'),
        @('KeysWorn', 'WARN', 'Shiny, worn or replaced keys'),
        @('PortDamage', 'WARN', 'Damaged or loose ports'),
        @('NoCharger', 'WARN', 'No original charger included'),
        @('BiosPassword', 'FAIL', 'BIOS/UEFI setup is password protected (the seller must remove it)'),
        @('Stickers', 'WARN', 'Missing or tampered serial or warranty stickers')
    )
    $Out = New-Object System.Collections.Generic.List[object]
    $Any = $false
    foreach ($Row in $Table) {
        if ($null -ne $Checked -and $Checked.ContainsKey($Row[0]) -and $Checked[$Row[0]]) { $Any = $true; $Out.Add((New-TestResult 'Physical' $Row[2] $Row[1] $Row[2] '' 'user inspection')) }
    }
    if (-not $Any) { $Out.Add((New-TestResult 'Physical' 'Physical inspection' 'PASS' 'No physical problem was ticked in the checklist.' '' 'user inspection')) }
    return @($Out.ToArray())
}

function Get-PortTestResult {
    # Items: objects with Name and Outcome ('OK','Bad','NA')
    param($Items)

    $I = @($Items | Where-Object { $null -ne $_ -and $_.Outcome -ne 'NA' })
    if ($I.Count -eq 0) { return (New-TestResult 'Ports' 'Ports' 'SKIPPED' 'No port was tested.') }
    $Bad = @($I | Where-Object { $_.Outcome -eq 'Bad' })
    if ($Bad.Count -gt 0) { return (New-TestResult 'Ports' 'Ports' 'FAIL' ('Not working: ' + (($Bad | ForEach-Object { $_.Name }) -join ', '))) }
    return (New-TestResult 'Ports' 'Ports' 'PASS' ('{0} port(s) tested and working.' -f $I.Count))
}

function Get-DtText {
    # Fixed words for the Arabic report. Anything not in the table stays as it is.
    param([string]$Text, [string]$Lang = 'en')

    if ($Lang -ne 'ar') { return $Text }
    $T = @{
        'GOOD TO BUY' = 'صالح للشراء'; 'BUY WITH CAUTION' = 'اشترِ بحذر'; 'DO NOT BUY' = 'لا تشتر'; 'INCOMPLETE' = 'غير مكتمل: لا تقرر الآن'
        'PASS' = 'سليم'; 'WARN' = 'تحذير'; 'FAIL' = 'فشل'; 'SKIPPED' = 'تم تخطيه'; 'UNABLE' = 'تعذّر'
        'Identity' = 'هوية الجهاز'; 'Locks' = 'الأقفال والتفعيل'; 'Storage' = 'الهارد'; 'Memory' = 'الرام'; 'Cooling' = 'التبريد'; 'Stability' = 'الثبات تحت الضغط'
        'Battery' = 'البطارية'; 'Errors' = 'أخطاء ويندوز'; 'Devices' = 'الأجهزة'; 'Windows' = 'ويندوز'; 'Security' = 'الأمان'; 'Keyboard' = 'الكيبورد'
        'Screen' = 'الشاشة'; 'Graphics' = 'كرت الشاشة'; 'Camera' = 'الكاميرا'; 'Audio' = 'الصوت'; 'Ports' = 'المنافذ'; 'Touchpad' = 'التاتش باد'; 'Physical' = 'الفحص الخارجي'
        'Area' = 'القسم'; 'Test' = 'الاختبار'; 'Result' = 'النتيجة'; 'Details' = 'التفاصيل'
    }
    if ($T.ContainsKey($Text)) { return $T[$Text] }
    return $Text
}

# ==========================================================
# PART 2: collectors, stress tests, state file (Windows reads, all read-only)
# ==========================================================

function Get-DtStressSource {
    # Kept in a function so worker runspaces (which only get functions) can compile it.
    return @'
using System;
using System.IO;
using System.Threading;
public static class HdpStress
{
    public static volatile bool Cancel;
    static volatile bool stop;
    static Thread[] workers;

    public static void StartCpu(int threads)
    {
        stop = false;
        if (threads < 1) threads = 1;
        workers = new Thread[threads];
        for (int i = 0; i < threads; i++)
        {
            workers[i] = new Thread(CpuLoop);
            workers[i].IsBackground = true;
            workers[i].Priority = ThreadPriority.BelowNormal;
            workers[i].Start();
        }
    }
    public static void StopCpu()
    {
        stop = true;
        if (workers != null) { foreach (Thread t in workers) { if (t != null) t.Join(3000); } }
        workers = null;
    }
    static void CpuLoop()
    {
        double x = 1.000001; long n = 0; ulong h = 1469598103934665603UL;
        while (!stop && !Cancel)
        {
            for (int i = 0; i < 20000; i++)
            {
                x = Math.Sin(x) * Math.Cos(x) + Math.Sqrt(x + 1.5) + 1.0000001;
                h ^= (ulong)n; h *= 1099511628211UL; n++;
            }
            if (double.IsNaN(x) || double.IsInfinity(x)) x = 1.000001;
        }
        GC.KeepAlive(h.ToString());
    }

    // Writes patterns into memory and reads them back. Returns the number of wrong values (0 = good). Cancel is checked between blocks.
    public static long MemoryTest(int megabytes, int passes)
    {
        long errors = 0;
        int block = 16 * 1024 * 1024;
        int blocks = Math.Max(1, megabytes / 16);
        byte[][] mem = new byte[blocks][];
        int got = 0;
        try { for (int i = 0; i < blocks; i++) { mem[i] = new byte[block]; got++; } }
        catch (OutOfMemoryException) { }
        ulong[] pats = new ulong[] { 0x5555555555555555UL, 0xAAAAAAAAAAAAAAAAUL, 0x0000000000000000UL, 0xFFFFFFFFFFFFFFFFUL };
        for (int pass = 0; pass < passes && !Cancel; pass++)
        {
            for (int p = 0; p < pats.Length + 2 && !Cancel; p++)
            {
                for (int b = 0; b < got && !Cancel; b++)
                {
                    long[] v = new long[0];
                    byte[] m = mem[b];
                    for (int i = 0; i < m.Length; i += 8)
                    {
                        ulong val;
                        if (p < pats.Length) val = pats[p];
                        else if (p == pats.Length) val = (ulong)(((long)b * block + i) * 2654435761L);
                        else val = ~(ulong)(((long)b * block + i) * 2654435761L);
                        BitConverter.GetBytes(val).CopyTo(m, i);
                    }
                    for (int i = 0; i < m.Length; i += 8)
                    {
                        ulong expect;
                        if (p < pats.Length) expect = pats[p];
                        else if (p == pats.Length) expect = (ulong)(((long)b * block + i) * 2654435761L);
                        else expect = ~(ulong)(((long)b * block + i) * 2654435761L);
                        if (BitConverter.ToUInt64(m, i) != expect) errors++;
                    }
                }
            }
        }
        return errors;
    }
    public static int MemoryTestedMB(int megabytes) { return Math.Max(1, megabytes / 16) * 16; }

    // Writes a temporary file in blocks, reads it back and compares. out results: write MB/s, read MB/s. Returns the number of wrong blocks.
    public static long DiskTest(string path, int megabytes, out double writeMBps, out double readMBps)
    {
        long errors = 0;
        writeMBps = 0; readMBps = 0;
        byte[] buf = new byte[4 * 1024 * 1024];
        Random rnd = new Random(12345);
        rnd.NextBytes(buf);
        int count = Math.Max(1, megabytes / 4);
        System.Diagnostics.Stopwatch sw = System.Diagnostics.Stopwatch.StartNew();
        using (FileStream fs = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.None, 1024 * 1024, FileOptions.WriteThrough))
        {
            for (int i = 0; i < count && !Cancel; i++) { fs.Write(buf, 0, buf.Length); }
            fs.Flush(true);
        }
        sw.Stop();
        if (sw.Elapsed.TotalSeconds > 0) writeMBps = (count * 4.0) / sw.Elapsed.TotalSeconds;
        byte[] back = new byte[buf.Length];
        sw = System.Diagnostics.Stopwatch.StartNew();
        using (FileStream fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.None, 1024 * 1024, FileOptions.SequentialScan))
        {
            for (int i = 0; i < count && !Cancel; i++)
            {
                int read = 0;
                while (read < back.Length) { int r = fs.Read(back, read, back.Length - read); if (r <= 0) break; read += r; }
                if (read != back.Length) { errors++; continue; }
                for (int k = 0; k < back.Length; k += 4096) { if (back[k] != buf[k]) { errors++; break; } }
            }
        }
        sw.Stop();
        if (sw.Elapsed.TotalSeconds > 0) readMBps = (count * 4.0) / sw.Elapsed.TotalSeconds;
        return errors;
    }
}
'@
}

function Initialize-DtStress {
    if (-not ('HdpStress' -as [type])) { Add-Type -TypeDefinition (Get-DtStressSource) -Language CSharp -ErrorAction Stop }
}

function Get-DtCim {
    param([string]$Class, [string]$Namespace = 'root/cimv2')
    try { return @(Get-CimInstance -Namespace $Namespace -ClassName $Class -ErrorAction Stop) } catch { return @() }
}

function Test-DtCancel {
    param([string]$CancelPath)
    if ([string]::IsNullOrWhiteSpace($CancelPath)) { return $false }
    return [bool](Test-Path -LiteralPath $CancelPath)
}

function Get-DtIsLaptop {
    $Enc = @(Get-DtCim 'Win32_SystemEnclosure')
    foreach ($E in $Enc) { foreach ($T in @($E.ChassisTypes)) { if (@(8, 9, 10, 11, 12, 14, 18, 21, 30, 31, 32) -contains [int]$T) { return $true } } }
    if (@(Get-DtCim 'Win32_Battery').Count -gt 0) { return $true }
    return $false
}

function Get-DtState {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop) } catch { return $null }
}

function Save-DtState {
    # Written at the start, after every test and at the end, so a freeze or restart in the middle can be recognised on the next start.
    param([string]$Path, [bool]$Running, [string]$Level, [string]$Phase, $Results, [string]$Started)

    if (-not $Path) { return }
    try {
        $Dir = Split-Path -Parent $Path
        if ($Dir -and -not (Test-Path -LiteralPath $Dir)) { [void](New-Item -ItemType Directory -Path $Dir -Force) }
        $Obj = [pscustomobject]@{ Running = $Running; Level = $Level; Phase = $Phase; Started = $Started; Updated = (Get-Date).ToString('s'); Results = @($Results) }
        [System.IO.File]::WriteAllText($Path, ($Obj | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
    }
    catch { }
}

function Get-InterruptedTestResult {
    # State = the saved state of an earlier run. If it says Running, the run ended without finishing: a freeze, crash or power loss.
    param($State, [int]$UnexpectedShutdownsSince = -1)

    if ($null -eq $State -or -not $State.Running) { return $null }
    $Note = ('The last test (level {0}, stopped during "{1}", started {2}) did not finish.' -f $State.Level, $State.Phase, $State.Started)
    if ($UnexpectedShutdownsSince -gt 0) { return (New-TestResult 'Stability' 'Previous test interrupted' 'FAIL' ($Note + ' Windows logged an unexpected shutdown right after it. The device froze, crashed or lost power under load.')) }
    if ($UnexpectedShutdownsSince -eq 0) { return (New-TestResult 'Stability' 'Previous test interrupted' 'WARN' ($Note + ' No unexpected shutdown was logged, so the program may have been closed by the user.')) }
    return (New-TestResult 'Stability' 'Previous test interrupted' 'WARN' ($Note + ' Whether Windows logged a shutdown could not be checked.'))
}

function Find-Smartctl {
    param([string]$AppRoot = '')

    $Cands = New-Object System.Collections.Generic.List[string]
    if ($AppRoot) { $Cands.Add((Join-Path $AppRoot 'Tools\smartctl.exe')); $Cands.Add((Join-Path $AppRoot 'smartctl.exe')) }
    foreach ($P in @('C:\Program Files\smartmontools\bin\smartctl.exe', 'C:\Program Files (x86)\smartmontools\bin\smartctl.exe')) { $Cands.Add($P) }
    foreach ($C in $Cands) { if (Test-Path -LiteralPath $C) { return $C } }
    try { $G = Get-Command smartctl -ErrorAction Stop; return [string]$G.Source } catch { return '' }
}

function Get-DtIdentityResults {
    # Returns @{ Results; Facts }. Facts feed the claim comparison and the report header.
    param($Claims)

    $Out = New-Object System.Collections.Generic.List[object]
    $F = [ordered]@{ Computer = $env:COMPUTERNAME; Model = ''; Serial = ''; CpuName = ''; RamGB = 0; DiskGB = 0; IsLaptop = (Get-DtIsLaptop); Resolution = '' }

    $CS = Get-DtCim 'Win32_ComputerSystem' | Select-Object -First 1
    $Bios = Get-DtCim 'Win32_BIOS' | Select-Object -First 1
    $Cpu = Get-DtCim 'Win32_Processor' | Select-Object -First 1
    $OS = Get-DtCim 'Win32_OperatingSystem' | Select-Object -First 1

    if ($CS) { $F.Model = ('{0} {1}' -f $CS.Manufacturer, $CS.Model).Trim(); $F.RamGB = [math]::Round([double]$CS.TotalPhysicalMemory / 1GB, 1) }
    if ($F.Model) { $Out.Add((New-TestResult 'Identity' 'Model' 'PASS' $F.Model '' 'Win32_ComputerSystem')) } else { $Out.Add((New-TestResult 'Identity' 'Model' 'UNABLE' 'Windows did not report the manufacturer and model.')) }

    $Ser = $null
    if (Get-Command Get-DeviceSerialInfo -ErrorAction SilentlyContinue) { try { $Ser = Get-DeviceSerialInfo } catch { } }
    if ($Ser -and $Ser.Serial) { $F.Serial = [string]$Ser.Serial; $Out.Add((New-TestResult 'Identity' 'Serial number' 'PASS' ([string]$Ser.Serial) ([string]$Ser.Note) 'serial lookup')) }
    else { $Out.Add((New-TestResult 'Identity' 'Serial number' 'WARN' 'No usable serial number is stored in this device (common on custom builds, but a laptop from a maker should have one).')) }

    if ($Bios) {
        $Bd = $null; try { $Bd = [datetime]$Bios.ReleaseDate } catch { }
        $Txt = ('{0} {1}' -f $Bios.Manufacturer, $Bios.SMBIOSBIOSVersion).Trim()
        if ($Bd) { $Txt += (', dated {0}' -f $Bd.ToString('yyyy-MM-dd')) }
        $Out.Add((New-TestResult 'Identity' 'BIOS' 'PASS' $Txt '' 'Win32_BIOS'))
    }
    else { $Out.Add((New-TestResult 'Identity' 'BIOS' 'UNABLE' 'The BIOS information could not be read.')) }

    if ($Cpu) {
        $F.CpuName = ([string]$Cpu.Name).Trim()
        $Out.Add((New-TestResult 'Identity' 'Processor' 'PASS' ('{0}, {1} cores, {2} threads, up to {3} MHz' -f $F.CpuName, $Cpu.NumberOfCores, $Cpu.NumberOfLogicalProcessors, $Cpu.MaxClockSpeed) '' 'Win32_Processor'))
    }
    else { $Out.Add((New-TestResult 'Identity' 'Processor' 'UNABLE' 'The processor could not be read.')) }

    $Gpus = @(Get-DtCim 'Win32_VideoController')
    if ($Gpus.Count -gt 0) {
        $G = ($Gpus | ForEach-Object { '{0} (driver {1})' -f $_.Name, $_.DriverVersion }) -join '; '
        $F.Resolution = ($Gpus | Where-Object { $_.CurrentHorizontalResolution } | ForEach-Object { '{0}x{1}' -f $_.CurrentHorizontalResolution, $_.CurrentVerticalResolution } | Select-Object -First 1)
        $Out.Add((New-TestResult 'Identity' 'Graphics' 'PASS' $G ('Screen resolution: ' + $F.Resolution) 'Win32_VideoController'))
    }
    else { $Out.Add((New-TestResult 'Identity' 'Graphics' 'UNABLE' 'No graphics adapter was reported.')) }

    if ($OS) {
        $Inst = $null; try { $Inst = [datetime]$OS.InstallDate } catch { }
        if ($Inst -and ((Get-Date) - $Inst).TotalDays -lt 14) { $Out.Add((New-TestResult 'Windows' 'Windows install date' 'WARN' ('Windows was installed only {0} day(s) ago ({1}). A fresh install can hide the earlier history of the device.' -f [int]((Get-Date) - $Inst).TotalDays, $Inst.ToString('yyyy-MM-dd')))) }
        elseif ($Inst) { $Out.Add((New-TestResult 'Windows' 'Windows install date' 'PASS' ('{0}, installed {1}' -f $OS.Caption, $Inst.ToString('yyyy-MM-dd')))) }
    }

    $Disks = @(Get-DtCim 'Win32_DiskDrive')
    $Big = 0.0
    foreach ($D in $Disks) { $S = [double]$D.Size / 1GB; if ($S -gt $Big) { $Big = $S } }
    $F.DiskGB = [math]::Round($Big, 1)

    foreach ($R in @(Compare-DeviceClaims $Claims ([pscustomobject]$F))) { $Out.Add($R) }
    return @{ Results = @($Out.ToArray()); Facts = $F }
}

function Get-DtLockResults {
    $Out = New-Object System.Collections.Generic.List[object]

    $CS = Get-DtCim 'Win32_ComputerSystem' | Select-Object -First 1
    if ($CS -and $CS.PartOfDomain) { $Out.Add((New-TestResult 'Locks' 'Domain membership' 'WARN' ('The device is joined to the domain "{0}". A company device may be remotely managed, locked or wiped by its owner.' -f $CS.Domain))) }
    elseif ($CS) { $Out.Add((New-TestResult 'Locks' 'Domain membership' 'PASS' 'Not joined to a company domain.')) }

    $Mdm = $false
    try {
        foreach ($K in @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Enrollments' -ErrorAction Stop)) {
            $P = Get-ItemProperty -LiteralPath $K.PSPath -ErrorAction SilentlyContinue
            if ($P -and $P.PSObject.Properties['ProviderID'] -and [string]$P.ProviderID -match 'MS DM Server|Intune|AirWatch|MobileIron|Workspace') { $Mdm = $true }
        }
    }
    catch { }
    $Ap = $false
    try { if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Provisioning\Diagnostics\Autopilot') { $Ap = [bool](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Provisioning\Diagnostics\Autopilot' -ErrorAction Stop).PSObject.Properties['CloudAssignedTenantId'] } } catch { }
    if ($Mdm -or $Ap) { $Out.Add((New-TestResult 'Locks' 'Company management (MDM / Autopilot)' 'WARN' 'The device is enrolled in a company management system (Intune/MDM or Autopilot). The owner can lock or wipe it. Ask the seller to remove it from the company.')) }
    else { $Out.Add((New-TestResult 'Locks' 'Company management (MDM / Autopilot)' 'PASS' 'No company management enrolment was found.')) }

    try {
        $Lic = @(Get-DtCim 'SoftwareLicensingProduct' | Where-Object { $_.PartialProductKey -and $_.Name -like 'Windows*' } | Select-Object -First 1)
        if ($Lic.Count -gt 0) {
            if ([int]$Lic[0].LicenseStatus -eq 1) { $Out.Add((New-TestResult 'Locks' 'Windows activation' 'PASS' 'Windows is activated.')) }
            else { $Out.Add((New-TestResult 'Locks' 'Windows activation' 'WARN' ('Windows is not activated (license status {0}).' -f $Lic[0].LicenseStatus))) }
        }
        else { $Out.Add((New-TestResult 'Locks' 'Windows activation' 'UNABLE' 'The Windows license state could not be read.')) }
    }
    catch { $Out.Add((New-TestResult 'Locks' 'Windows activation' 'UNABLE' 'The Windows license state could not be read.')) }

    try {
        $Sb = Confirm-SecureBootUEFI -ErrorAction Stop
        if ($Sb) { $Out.Add((New-TestResult 'Locks' 'Secure Boot' 'PASS' 'Secure Boot is on.')) } else { $Out.Add((New-TestResult 'Locks' 'Secure Boot' 'WARN' 'Secure Boot is off (needed for Windows 11 on most devices).')) }
    }
    catch { $Out.Add((New-TestResult 'Locks' 'Secure Boot' 'UNABLE' 'Secure Boot could not be read (needs Administrator, or the PC uses legacy BIOS).')) }

    try {
        $Bl = @(Get-BitLockerVolume -ErrorAction Stop | Where-Object { $_.ProtectionStatus -eq 'On' })
        if ($Bl.Count -gt 0) { $Out.Add((New-TestResult 'Locks' 'BitLocker' 'WARN' ('BitLocker encryption is ON for {0} drive(s). Make sure the seller gives you the recovery key, or the data and the drive can be locked.' -f $Bl.Count))) }
        else { $Out.Add((New-TestResult 'Locks' 'BitLocker' 'PASS' 'BitLocker is not protecting any drive.')) }
    }
    catch { $Out.Add((New-TestResult 'Locks' 'BitLocker' 'UNABLE' 'BitLocker state could not be read (needs Administrator).')) }

    $Out.Add((New-TestResult 'Locks' 'BIOS / UEFI password' 'UNABLE' 'Windows cannot tell if the BIOS setup has a password. Check by entering the BIOS setup (the physical checklist asks you to tick it).'))
    return @($Out.ToArray())
}

function Get-DtDiskSpeedResult {
    param([string]$Folder, [int]$MB, [string]$MediaType, $CancelPath = '')

    try {
        Initialize-DtStress
        $F = Join-Path $Folder ('hdp-disktest-' + [guid]::NewGuid().ToString('N') + '.tmp')
        $Free = (New-Object System.IO.DriveInfo ([System.IO.Path]::GetPathRoot($Folder))).AvailableFreeSpace / 1MB
        if ($Free -lt ($MB * 3)) { return (New-TestResult 'Storage' 'Drive speed' 'UNABLE' 'Not enough free space on the drive for the speed test.') }
        [HdpStress]::Cancel = $false
        $W = 0.0; $R = 0.0
        $Err = 0
        try { $Err = [HdpStress]::DiskTest($F, $MB, [ref]$W, [ref]$R) } finally { if (Test-Path -LiteralPath $F) { Remove-Item -LiteralPath $F -Force -ErrorAction SilentlyContinue } }
        $Txt = ('write {0} MB/s, read {1} MB/s' -f [int]$W, [int]$R)
        if ($Err -gt 0) { return (New-TestResult 'Storage' 'Drive speed' 'FAIL' ('{0} blocks were read back wrong from the drive ({1}).' -f $Err, $Txt)) }
        $Slow = 60
        if ($MediaType -match 'SSD|NVMe|Solid') { $Slow = 150 }
        if ($W -lt $Slow -or $R -lt $Slow) { return (New-TestResult 'Storage' 'Drive speed' 'WARN' ('The drive is slow for its type: ' + $Txt + '. Reads may be partly cached, so a low number is a real sign.')) }
        return (New-TestResult 'Storage' 'Drive speed' 'PASS' ($Txt + ', all data read back correctly.'))
    }
    catch { return (New-TestResult 'Storage' 'Drive speed' 'UNABLE' ('The speed test could not run: ' + $_.Exception.Message)) }
}

function Get-DtStorageResults {
    param([string]$Level = 'Standard', [string]$TempFolder = '', [string]$SmartctlPath = '', $Sink = $null, [string]$CancelPath = '')

    $Out = New-Object System.Collections.Generic.List[object]
    $Disks = @()
    try { $Disks = @(Get-PhysicalDisk -ErrorAction Stop) } catch { }
    if ($Disks.Count -eq 0) {
        $Win = @(Get-DtCim 'Win32_DiskDrive')
        if ($Win.Count -eq 0) { $Out.Add((New-TestResult 'Storage' 'Drives' 'UNABLE' 'No drive information could be read.')); return @($Out.ToArray()) }
        foreach ($W in $Win) {
            $St = [string]$W.Status
            $H = 'Healthy'; if ($St -and $St -ne 'OK') { $H = $St }
            $Out.Add((Get-DiskHealthResult ([pscustomobject]@{ Model = [string]$W.Model; HealthStatus = $H; OperationalStatus = $St; Source = 'Win32_DiskDrive (basic)' })))
        }
        return @($Out.ToArray())
    }

    $Index = 0
    foreach ($D in $Disks) {
        $P = [ordered]@{ Model = [string]$D.FriendlyName; MediaType = [string]$D.MediaType; HealthStatus = [string]$D.HealthStatus; OperationalStatus = (@($D.OperationalStatus) -join ','); SizeGB = [math]::Round([double]$D.Size / 1GB, 0)
            Wear = $null; PowerOnHours = $null; TemperatureC = $null; ReadErrors = $null; Reallocated = $null; Pending = $null; Uncorrectable = $null; CriticalWarning = $null; Source = 'Windows storage' }
        try {
            $C = Get-StorageReliabilityCounter -PhysicalDisk $D -ErrorAction Stop
            if ($C) {
                if ($null -ne $C.Wear) { $P.Wear = $C.Wear }
                if ($null -ne $C.PowerOnHours) { $P.PowerOnHours = $C.PowerOnHours }
                if ($null -ne $C.Temperature) { $P.TemperatureC = $C.Temperature }
                if ($null -ne $C.ReadErrorsTotal) { $P.ReadErrors = $C.ReadErrorsTotal }
                if ($null -ne $C.ReadErrorsUncorrected -and [int]$C.ReadErrorsUncorrected -gt 0) { $P.Uncorrectable = $C.ReadErrorsUncorrected }
            }
        }
        catch { }

        if ($SmartctlPath) {
            Write-Sink $Sink ('  > Reading SMART data with smartctl for drive ' + $Index + '...')
            try {
                $Dev = '/dev/sd' + [char](97 + $Index)
                $Raw = & $SmartctlPath -a -j $Dev 2>$null | Out-String
                $Sm = ConvertFrom-SmartctlJson $Raw
                if ($Sm) {
                    foreach ($K in 'Wear', 'PowerOnHours', 'TemperatureC', 'ReadErrors', 'Reallocated', 'Pending', 'Uncorrectable', 'CriticalWarning') { if ($null -ne $Sm.$K) { $P[$K] = $Sm.$K } }
                    if ($Sm.HealthStatus -eq 'SMART FAILED') { $P.HealthStatus = 'SMART FAILED' }
                    $P.Source = 'Windows storage + smartctl'
                }
            }
            catch { }
        }
        $Out.Add((Get-DiskHealthResult ([pscustomobject]$P)))
        $Index++
    }

    if ($Level -ne 'Quick' -and $TempFolder) {
        $MB = 256; if ($Level -eq 'Full') { $MB = 1024 }
        $Media = ''; if ($Disks.Count -gt 0) { $Media = [string]$Disks[0].MediaType }
        Write-Sink $Sink ('  > Drive speed and read-back test (' + $MB + ' MB temporary file)...')
        $Out.Add((Get-DtDiskSpeedResult -Folder $TempFolder -MB $MB -MediaType $Media -CancelPath $CancelPath))
    }
    return @($Out.ToArray())
}

function Get-DtMemoryResults {
    param([string]$Level = 'Standard', $Sink = $null, [string]$CancelPath = '')

    $Out = New-Object System.Collections.Generic.List[object]
    $Mods = @(Get-DtCim 'Win32_PhysicalMemory' | ForEach-Object { [pscustomobject]@{ Capacity = $_.Capacity; Speed = $(if ($_.ConfiguredClockSpeed) { $_.ConfiguredClockSpeed } else { $_.Speed }); Manufacturer = $_.Manufacturer; Slot = $(if ($_.DeviceLocator) { $_.DeviceLocator } else { $_.BankLabel }) } })
    $Arr = Get-DtCim 'Win32_PhysicalMemoryArray' | Select-Object -First 1
    $Slots = 0; if ($Arr -and $Arr.MemoryDevices) { $Slots = [int]$Arr.MemoryDevices }
    $Os = Get-DtCim 'Win32_OperatingSystem' | Select-Object -First 1
    $Vis = 0.0; if ($Os) { $Vis = [double]$Os.TotalVisibleMemorySize }
    foreach ($R in @(Get-MemoryLayoutResults -Modules $Mods -SlotCount $Slots -TotalVisibleKB $Vis)) { $Out.Add($R) }

    $FreeMB = 0; if ($Os) { $FreeMB = [int]([double]$Os.FreePhysicalMemory / 1KB) }
    $Want = 256; $Passes = 1
    if ($Level -eq 'Standard') { $Want = 1024; $Passes = 1 }
    if ($Level -eq 'Full') { $Want = 4096; $Passes = 2 }
    if (-not [Environment]::Is64BitProcess) { $Want = [math]::Min($Want, 512) }
    $Use = [math]::Min($Want, [int]($FreeMB * 0.5))
    $Use = [int]([math]::Floor($Use / 16) * 16)
    if ($Use -lt 64) { $Out.Add((New-TestResult 'Memory' 'Memory pattern test' 'UNABLE' ('Not enough free memory to run the test (free: {0} MB). Close other programs and run again.' -f $FreeMB))); return @($Out.ToArray()) }

    try {
        Initialize-DtStress
        [HdpStress]::Cancel = $false
        Write-Sink $Sink ('  > Memory pattern test on {0} MB ({1} pass(es))...' -f $Use, $Passes)
        $Sw = [System.Diagnostics.Stopwatch]::StartNew()
        $Err = [HdpStress]::MemoryTest($Use, $Passes)
        $Sw.Stop()
        $Cov = ''
        if ($Os) { $Cov = (' This covers about {0}% of the installed memory; the rest is used by Windows. The full test (Windows Memory Diagnostic, after a restart) covers all of it.' -f [int][math]::Min(100, ($Use / ([double]$Os.TotalVisibleMemorySize / 1KB)) * 100)) }
        if ($Err -gt 0) { $Out.Add((New-TestResult 'Memory' 'Memory pattern test' 'FAIL' ('{0} wrong values were read back from memory. The RAM is faulty.' -f $Err))) }
        else { $Out.Add((New-TestResult 'Memory' 'Memory pattern test' 'PASS' ('{0} MB tested in {1} s with 6 patterns, no errors.{2}' -f $Use, [int]$Sw.Elapsed.TotalSeconds, $Cov))) }
    }
    catch { $Out.Add((New-TestResult 'Memory' 'Memory pattern test' 'UNABLE' ('The memory test could not run: ' + $_.Exception.Message))) }

    try {
        $Ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-MemoryDiagnostics-Results' } -MaxEvents 3 -ErrorAction Stop)
        if ($Ev.Count -gt 0) {
            $Txt = [string]$Ev[0].Message
            if ($Txt -match 'did not detect any errors|no errors') { $Out.Add((New-TestResult 'Memory' 'Windows Memory Diagnostic (earlier run)' 'PASS' ('Last result ({0}): no errors.' -f $Ev[0].TimeCreated.ToString('yyyy-MM-dd')))) }
            else { $Out.Add((New-TestResult 'Memory' 'Windows Memory Diagnostic (earlier run)' 'FAIL' ('The last Windows memory test ({0}) reported a problem.' -f $Ev[0].TimeCreated.ToString('yyyy-MM-dd')) $Txt)) }
        }
    }
    catch { }
    return @($Out.ToArray())
}

function Get-DtBatteryResults {
    param([bool]$IsLaptop = $true)

    $Out = New-Object System.Collections.Generic.List[object]
    $B = @(Get-DtCim 'Win32_Battery')
    $Design = $null; $Full = $null; $Cycles = $null
    $S = @(Get-DtCim 'BatteryStaticData' 'root/wmi'); if ($S.Count -gt 0) { $Design = $S[0].DesignedCapacity }
    $Fc = @(Get-DtCim 'BatteryFullChargedCapacity' 'root/wmi'); if ($Fc.Count -gt 0) { $Full = $Fc[0].FullChargedCapacity }
    $Cc = @(Get-DtCim 'BatteryCycleCount' 'root/wmi'); if ($Cc.Count -gt 0) { $Cycles = $Cc[0].CycleCount; if ([int]$Cycles -le 0) { $Cycles = $null } }
    $Out.Add((Get-BatteryResult -HealthPct (Get-BatteryHealth $Design $Full) -Cycles $Cycles -Present ($B.Count -gt 0) -IsLaptop $IsLaptop))
    if ($B.Count -gt 0) {
        $St = [int]$B[0].BatteryStatus
        $Chg = [int]$B[0].EstimatedChargeRemaining
        $Out.Add((New-TestResult 'Battery' 'Charger and charge level' $(if ($St -eq 1) { 'WARN' } else { 'PASS' }) $(if ($St -eq 1) { ('Running on battery ({0}%). Plug in the original charger to test it.' -f $Chg) } else { ('Charger connected, charge {0}%.' -f $Chg) }) 'Windows cannot read the charger wattage; check that the charger label matches the laptop.'))
    }
    return @($Out.ToArray())
}

function Get-DtEventCounts {
    param([int]$Days = 90)

    $Since = (Get-Date).AddDays(-$Days)
    $C = [ordered]@{ KernelPower41 = 0; WheaErrors = 0; DiskErrors = 0; BugChecks = 0; LogCleared = 0; Minidumps = 0; OldestEventDays = $null; Read = $true }
    function Cnt { param($Filter) try { return @(Get-WinEvent -FilterHashtable $Filter -ErrorAction Stop).Count } catch { return 0 } }
    $C.KernelPower41 = Cnt @{ LogName = 'System'; Id = 41; StartTime = $Since }
    $C.WheaErrors = Cnt @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WHEA-Logger'; Level = 1, 2; StartTime = $Since }
    $C.DiskErrors = (Cnt @{ LogName = 'System'; ProviderName = 'disk'; Id = 7, 11, 153; StartTime = $Since }) + (Cnt @{ LogName = 'System'; ProviderName = 'Ntfs'; Id = 55, 98; StartTime = $Since })
    $C.BugChecks = Cnt @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-WER-SystemErrorReporting'; Id = 1001; StartTime = $Since }
    $C.LogCleared = Cnt @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Eventlog'; Id = 104 }
    try { $C.Minidumps = @(Get-ChildItem -LiteralPath (Join-Path $env:SystemRoot 'Minidump') -Filter '*.dmp' -ErrorAction Stop | Where-Object { $_.LastWriteTime -gt $Since }).Count } catch { }
    try { $Old = Get-WinEvent -LogName System -Oldest -MaxEvents 1 -ErrorAction Stop; $C.OldestEventDays = [int]((Get-Date) - $Old.TimeCreated).TotalDays } catch { $C.Read = $false }
    return [pscustomobject]$C
}

function Get-DtErrorResults {
    $Out = New-Object System.Collections.Generic.List[object]
    try {
        $C = Get-DtEventCounts -Days 90
        if (-not $C.Read) { $Out.Add((New-TestResult 'Errors' 'Windows event log' 'UNABLE' 'The Windows event log could not be read (run the program as Administrator).')); return @($Out.ToArray()) }
        foreach ($R in @(Get-EventsResults $C 90)) { $Out.Add($R) }
    }
    catch { $Out.Add((New-TestResult 'Errors' 'Windows event log' 'UNABLE' ('The event log could not be read: ' + $_.Exception.Message))) }

    try {
        $Bad = @(Get-PnpDevice -PresentOnly -ErrorAction Stop | Where-Object { $_.Status -eq 'Error' })
        if ($Bad.Count -gt 0) { $Out.Add((New-TestResult 'Devices' 'Device Manager errors' 'WARN' ('{0} device(s) report an error: {1}' -f $Bad.Count, (($Bad | Select-Object -First 8 | ForEach-Object { $_.FriendlyName }) -join '; ')))) }
        else { $Out.Add((New-TestResult 'Devices' 'Device Manager errors' 'PASS' 'No device reports an error.')) }
    }
    catch { $Out.Add((New-TestResult 'Devices' 'Device Manager errors' 'UNABLE' 'The device list could not be read.')) }
    return @($Out.ToArray())
}

function Get-DtDevicePresenceResults {
    param([bool]$IsLaptop = $true)

    $Out = New-Object System.Collections.Generic.List[object]
    function Has { param($Classes) try { return @(Get-PnpDevice -PresentOnly -Class $Classes -ErrorAction Stop).Count } catch { return -1 } }
    $Items = @(@('Camera', 'Camera', @('Camera', 'Image'), $true), @('Bluetooth', 'Bluetooth', @('Bluetooth'), $true), @('Audio', 'Sound device', @('MEDIA', 'AudioEndpoint'), $false))
    foreach ($I in $Items) {
        $N = Has $I[2]
        $Area = $I[0]; $Label = $I[1]
        if ($N -lt 0) { $Out.Add((New-TestResult $Area ($Label + ' present') 'UNABLE' 'The device list could not be read.')) }
        elseif ($N -gt 0) { $Out.Add((New-TestResult $Area ($Label + ' present') 'PASS' ('{0} found.' -f $Label))) }
        elseif ($I[3] -and -not $IsLaptop) { $Out.Add((New-TestResult $Area ($Label + ' present') 'SKIPPED' ('No {0} (not required on a desktop).' -f $Label.ToLower()))) }
        else { $Out.Add((New-TestResult $Area ($Label + ' present') 'WARN' ('No {0} was found. It may be missing, disabled or damaged.' -f $Label.ToLower()))) }
    }
    try {
        $Wifi = @(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object { $_.PhysicalMediaType -match '802.11|Wireless' -or $_.InterfaceDescription -match 'Wi-?Fi|Wireless' })
        if ($Wifi.Count -gt 0) { $Out.Add((New-TestResult 'Devices' 'Wi-Fi adapter' 'PASS' ('Found: ' + $Wifi[0].InterfaceDescription))) }
        elseif ($IsLaptop) { $Out.Add((New-TestResult 'Devices' 'Wi-Fi adapter' 'WARN' 'No Wi-Fi adapter was found in a laptop.')) }
        else { $Out.Add((New-TestResult 'Devices' 'Wi-Fi adapter' 'SKIPPED' 'No Wi-Fi adapter (a desktop may not have one).')) }
    }
    catch { $Out.Add((New-TestResult 'Devices' 'Wi-Fi adapter' 'UNABLE' 'The network adapters could not be read.')) }
    return @($Out.ToArray())
}

function Get-DtWindowsSecurityResults {
    $Out = New-Object System.Collections.Generic.List[object]

    try {
        $Mp = Get-MpComputerStatus -ErrorAction Stop
        if ($Mp.AntivirusEnabled -and $Mp.RealTimeProtectionEnabled) { $Out.Add((New-TestResult 'Security' 'Windows Defender' 'PASS' 'Defender is on with real-time protection.')) }
        else { $Out.Add((New-TestResult 'Security' 'Windows Defender' 'WARN' 'Windows Defender or its real-time protection is off (another antivirus may be installed).')) }
    }
    catch { $Out.Add((New-TestResult 'Security' 'Windows Defender' 'UNABLE' 'Defender status could not be read.')) }

    $Tools = 'AnyDesk|TeamViewer|UltraViewer|RustDesk|ScreenConnect|ConnectWise|LogMeIn|Splashtop|VNC|Ammyy|Supremo|RemotePC|Radmin|NinjaRMM|Atera|Datto|N-able|Kaseya|ManageEngine'
    try {
        $Found = New-Object System.Collections.Generic.List[string]
        foreach ($Key in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*') {
            foreach ($P in @(Get-ItemProperty $Key -ErrorAction SilentlyContinue)) { if ($P.PSObject.Properties['DisplayName'] -and [string]$P.DisplayName -match $Tools) { $Found.Add([string]$P.DisplayName) } }
        }
        if ($Found.Count -gt 0) { $Out.Add((New-TestResult 'Security' 'Remote-access software' 'WARN' ('Remote-control or management software is installed: ' + (($Found | Select-Object -Unique) -join ', ') + '. The previous owner or a company may still be able to connect.'))) }
        else { $Out.Add((New-TestResult 'Security' 'Remote-access software' 'PASS' 'No remote-control or management software was found.')) }
    }
    catch { $Out.Add((New-TestResult 'Security' 'Remote-access software' 'UNABLE' 'The installed programs could not be read.')) }

    try {
        $Cur = $env:USERNAME
        $Prof = @(Get-ChildItem 'C:\Users' -Directory -ErrorAction Stop | Where-Object { $_.Name -notin @('Public', 'Default', 'Default User', 'All Users', $Cur) -and $_.Name -notlike 'defaultuser*' })
        if ($Prof.Count -gt 0) { $Out.Add((New-TestResult 'Security' 'Leftover user data' 'WARN' ('{0} other user profile(s) are on the drive: {1}. The seller should wipe the device (Reset this PC) before you buy.' -f $Prof.Count, (($Prof | Select-Object -First 5 | ForEach-Object { $_.Name }) -join ', ')))) }
        else { $Out.Add((New-TestResult 'Security' 'Leftover user data' 'PASS' 'No other user profile was found.')) }
    }
    catch { $Out.Add((New-TestResult 'Security' 'Leftover user data' 'UNABLE' 'The user profiles could not be listed.')) }

    try {
        $Px = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction Stop
        if ($Px.ProxyEnable -eq 1) { $Out.Add((New-TestResult 'Security' 'Proxy setting' 'WARN' ('A proxy server is set ({0}). Network traffic may be redirected.' -f $Px.ProxyServer))) }
        else { $Out.Add((New-TestResult 'Security' 'Proxy setting' 'PASS' 'No proxy is set.')) }
    }
    catch { }

    try {
        $Hosts = @(Get-Content -LiteralPath (Join-Path $env:SystemRoot 'System32\drivers\etc\hosts') -ErrorAction Stop | Where-Object { $_ -and $_ -notmatch '^\s*#' -and $_ -notmatch '^\s*$' })
        if ($Hosts.Count -gt 0) { $Out.Add((New-TestResult 'Security' 'Hosts file' 'WARN' ('The hosts file has {0} custom entr(ies), which can redirect websites.' -f $Hosts.Count))) }
        else { $Out.Add((New-TestResult 'Security' 'Hosts file' 'PASS' 'The hosts file has no custom entries.')) }
    }
    catch { }

    try {
        $Wl = & netsh wlan show profiles 2>$null | Where-Object { $_ -match 'All User Profile|Profile\s*:' }
        $N = @($Wl).Count
        if ($N -gt 0) { $Out.Add((New-TestResult 'Security' 'Saved Wi-Fi networks' 'WARN' ('{0} saved Wi-Fi network(s) from the previous owner. A clean reset removes them.' -f $N))) }
    }
    catch { }
    return @($Out.ToArray())
}

function Get-DtSample {
    # One measurement during stress: temperature in C, processor performance in % of the base clock, CPU load.
    param([double]$Sec)

    $T = $null; $Perf = $null; $Load = $null
    try {
        $Cs = Get-Counter -Counter '\Thermal Zone Information(*)\Temperature', '\Processor Information(_Total)\% Processor Performance', '\Processor Information(_Total)\% Processor Utility' -ErrorAction Stop
        $Temps = New-Object System.Collections.Generic.List[double]
        foreach ($S in $Cs.CounterSamples) {
            if ($S.Path -match 'thermal zone') { $K = [double]$S.CookedValue; if ($K -gt 200) { $Temps.Add($K - 273.15) } }
            elseif ($S.Path -match 'processor performance') { $Perf = [double]$S.CookedValue }
            elseif ($S.Path -match 'processor utility') { $Load = [double]$S.CookedValue }
        }
        if ($Temps.Count -gt 0) { $T = ($Temps | Measure-Object -Maximum).Maximum }
    }
    catch { }
    if ($null -eq $T) {
        try {
            $Z = @(Get-CimInstance -Namespace root/wmi -ClassName MSAcpi_ThermalZoneTemperature -ErrorAction Stop)
            $V = @($Z | ForEach-Object { [double]$_.CurrentTemperature / 10 - 273.15 } | Where-Object { $_ -gt 0 -and $_ -lt 150 })
            if ($V.Count -gt 0) { $T = ($V | Measure-Object -Maximum).Maximum }
        }
        catch { }
    }
    return [pscustomobject]@{ Sec = $Sec; TempC = $T; PerfPct = $Perf; CpuLoad = $Load }
}

function Invoke-DtCpuStress {
    # Runs the CPU load for $Seconds, taking a sample every ~3 seconds. Stops early if the cancel file appears or the temperature reaches 105 C.
    param([int]$Seconds, $Sink = $null, [string]$CancelPath = '', [string]$StatePath = '', [string]$Level = '', $Results = @(), [string]$Started = '')

    Initialize-DtStress
    [HdpStress]::Cancel = $false
    $Samples = New-Object System.Collections.Generic.List[object]
    $Threads = [Environment]::ProcessorCount
    $Aborted = ''
    [HdpStress]::StartCpu($Threads)
    $Sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        while ($Sw.Elapsed.TotalSeconds -lt $Seconds) {
            if (Test-DtCancel $CancelPath) { $Aborted = 'cancelled'; break }
            $S = Get-DtSample $Sw.Elapsed.TotalSeconds
            $Samples.Add($S)
            if ($null -ne $S.TempC -and [double]$S.TempC -ge 105) { $Aborted = 'too hot'; break }
            Write-Sink $Sink ('    {0,4} s   temp {1}   speed {2}   load {3}' -f [int]$S.Sec, $(if ($null -ne $S.TempC) { ('{0:N0} C' -f $S.TempC) } else { 'n/a' }), $(if ($null -ne $S.PerfPct) { ('{0:N0}%' -f $S.PerfPct) } else { 'n/a' }), $(if ($null -ne $S.CpuLoad) { ('{0:N0}%' -f $S.CpuLoad) } else { 'n/a' }))
            Save-DtState -Path $StatePath -Running $true -Level $Level -Phase ('CPU stress ' + [int]$Sw.Elapsed.TotalSeconds + ' s') -Results $Results -Started $Started
            Start-Sleep -Milliseconds 1500
        }
    }
    finally { [HdpStress]::StopCpu() }
    return [pscustomobject]@{ Samples = @($Samples.ToArray()); Aborted = $Aborted; Seconds = [int]$Sw.Elapsed.TotalSeconds }
}

function Get-DtOnBattery {
    $B = @(Get-DtCim 'Win32_Battery')
    if ($B.Count -eq 0) { return $false }
    return ([int]$B[0].BatteryStatus -eq 1)
}

function Invoke-DtStabilityTests {
    # Level: Quick = 60 s CPU. Standard = 5 min CPU. Full = 20 min CPU, then 10 min combined (CPU + memory + drive).
    param([string]$Level = 'Standard', $Sink = $null, [string]$CancelPath = '', [string]$StatePath = '', $Results = @(), [string]$Started = '', [string]$TempFolder = '')

    $Out = New-Object System.Collections.Generic.List[object]
    if ($Level -ne 'Quick' -and (Get-DtOnBattery)) {
        $Out.Add((New-TestResult 'Stability' 'CPU stress' 'SKIPPED' 'The laptop is running on battery. Plug in the charger and run the test again (long stress tests are blocked on battery).'))
        return @($Out.ToArray())
    }
    $Secs = 60; if ($Level -eq 'Standard') { $Secs = 300 }; if ($Level -eq 'Full') { $Secs = 1200 }
    Write-Sink $Sink ('  > CPU stress test, {0} seconds on {1} threads (the PC will get warm; the fan will speed up)...' -f $Secs, [Environment]::ProcessorCount)
    try {
        $R = Invoke-DtCpuStress -Seconds $Secs -Sink $Sink -CancelPath $CancelPath -StatePath $StatePath -Level $Level -Results $Results -Started $Started
        if ($R.Aborted -eq 'cancelled') { $Out.Add((New-TestResult 'Stability' 'CPU stress' 'SKIPPED' 'The stress test was cancelled before it finished.')); return @($Out.ToArray()) }
        if ($R.Aborted -eq 'too hot') { $Out.Add((New-TestResult 'Cooling' 'Temperature' 'FAIL' 'The test was stopped at 105 C to protect the device. The cooling is not working properly.')) }
        foreach ($A in @(Get-StressAnalysis -Samples $R.Samples -Completed $true)) { if ($R.Aborted -eq 'too hot' -and $A.Area -eq 'Cooling' -and $A.Name -eq 'Temperature') { continue }; $Out.Add($A) }
    }
    catch { $Out.Add((New-TestResult 'Stability' 'CPU stress' 'FAIL' ('The stress test stopped with an error: ' + $_.Exception.Message))) }

    if ($Level -eq 'Full' -and -not (Test-DtCancel $CancelPath)) {
        Write-Sink $Sink '  > Combined stress, 10 minutes: processor, memory and drive together...'
        try {
            Initialize-DtStress
            [HdpStress]::Cancel = $false
            [HdpStress]::StartCpu([Environment]::ProcessorCount)
            $Sw = [System.Diagnostics.Stopwatch]::StartNew()
            $Errs = 0L; $Round = 0
            try {
                while ($Sw.Elapsed.TotalSeconds -lt 600 -and -not (Test-DtCancel $CancelPath)) {
                    $Round++
                    $Errs += [HdpStress]::MemoryTest(256, 1)
                    if ($TempFolder) {
                        $W = 0.0; $Rd = 0.0
                        $F = Join-Path $TempFolder ('hdp-combined-' + [guid]::NewGuid().ToString('N') + '.tmp')
                        try { $Errs += [HdpStress]::DiskTest($F, 128, [ref]$W, [ref]$Rd) } finally { if (Test-Path -LiteralPath $F) { Remove-Item -LiteralPath $F -Force -ErrorAction SilentlyContinue } }
                    }
                    $S = Get-DtSample $Sw.Elapsed.TotalSeconds
                    Write-Sink $Sink ('    {0,4} s   round {1}   errors {2}   temp {3}' -f [int]$Sw.Elapsed.TotalSeconds, $Round, $Errs, $(if ($null -ne $S.TempC) { ('{0:N0} C' -f $S.TempC) } else { 'n/a' }))
                    Save-DtState -Path $StatePath -Running $true -Level $Level -Phase ('Combined stress ' + [int]$Sw.Elapsed.TotalSeconds + ' s') -Results $Results -Started $Started
                }
            }
            finally { [HdpStress]::StopCpu() }
            if ($Errs -gt 0) { $Out.Add((New-TestResult 'Stability' 'Combined stress' 'FAIL' ('{0} data errors under combined load (memory or drive).' -f $Errs))) }
            elseif (Test-DtCancel $CancelPath) { $Out.Add((New-TestResult 'Stability' 'Combined stress' 'SKIPPED' 'Cancelled before it finished.')) }
            else { $Out.Add((New-TestResult 'Stability' 'Combined stress' 'PASS' ('{0} rounds of processor + memory + drive load for 10 minutes, no errors, no crash.' -f $Round))) }
        }
        catch { $Out.Add((New-TestResult 'Stability' 'Combined stress' 'FAIL' ('The combined stress stopped with an error: ' + $_.Exception.Message))) }
    }
    return @($Out.ToArray())
}

# ---------- report model (UI thread; reuses the inventory HTML / Excel writers) ----------

function Get-DtReportModel {
    # Data: the object returned by Invoke-WorkerDeviceTester (Results, Facts, IsLaptop, Level, Started, Cancelled).
    param($Data, [string]$Client = '', [string]$Tech = '', [string]$LogoB64 = '', [string]$Computer = '', [string]$Lang = 'en')

    $Results = @($Data.Results | Where-Object { $null -ne $_ })
    $V = Get-TestVerdict $Results ([string]$Data.Level) ([bool]$Data.IsLaptop)
    $Secs = New-Object System.Collections.Generic.List[object]

    $Top = New-Object System.Collections.Generic.List[object]
    $Top.Add([pscustomobject]@{ K = 'Verdict'; V = (Get-DtText $V.Verdict $Lang) })
    $Top.Add([pscustomobject]@{ K = 'Test level'; V = [string]$Data.Level })
    foreach ($K in @('PASS', 'WARN', 'FAIL', 'SKIPPED', 'UNABLE')) { $Top.Add([pscustomobject]@{ K = (Get-DtText $K $Lang); V = [string]$V.Counts[$K] }) }
    $Why = 'Reasons'
    foreach ($Rs in $V.Reasons) { $Top.Add([pscustomobject]@{ K = $Why; V = [string]$Rs }); $Why = '' }
    $Secs.Add((New-InventorySection 'Verdict' 'kv' $Top))

    $Rows = New-Object System.Collections.Generic.List[object]
    $Order = @{ FAIL = 0; WARN = 1; UNABLE = 2; SKIPPED = 3; PASS = 4 }
    foreach ($R in ($Results | Sort-Object @{ Expression = { $Order[[string]$_.Status] } }, Area)) {
        $Rows.Add([ordered]@{ Result = (Get-DtText ([string]$R.Status) $Lang); Area = (Get-DtText ([string]$R.Area) $Lang); Test = [string]$R.Name; Summary = [string]$R.Summary; Detail = [string]$R.Detail; Source = [string]$R.Source })
    }
    $Secs.Add((New-InventorySection 'All test results (problems first)' 'table' $null @('Result', 'Area', 'Test', 'Summary', 'Detail', 'Source') $Rows))

    $NT = New-Object System.Collections.Generic.List[object]
    foreach ($N in $V.NotTested) { $NT.Add([ordered]@{ Item = [string]$N }) }
    $Secs.Add((New-InventorySection 'Not tested (the verdict does not cover these)' 'table' $null @('Item') $NT))

    $Notes = @(
        'The verdict comes from fixed rules: any FAIL = do not buy; a missing important area = incomplete; any WARN = buy with caution; otherwise good to buy.',
        'A test that could not run is shown as "not tested". It is never counted as a pass.',
        'Software tests find most hidden faults but cannot prove a PC is perfect. A random fault can still appear later.',
        'Detail text is in English; the fixed words (verdict, status, area names) follow the report language.'
    )
    if ($Data.Cancelled) { $Notes += 'The test was cancelled before the end, so the stress result is incomplete.' }
    if ($Lang -eq 'ar') { $Computer = $Computer }
    return [pscustomobject]@{
        Title = 'Device Test Report'; Computer = $Computer; Date = (Get-Date -Format 'yyyy-MM-dd HH:mm'); Client = $Client; Tech = $Tech; LogoB64 = $LogoB64
        Sections = $Secs.ToArray(); Notes = $Notes; Verdict = $V
    }
}

function Save-DtResultsJson {
    # Saved per run so two runs can be compared later.
    param([string]$Folder, $Data, $Verdict)

    if (-not (Test-Path -LiteralPath $Folder)) { [void](New-Item -ItemType Directory -Path $Folder -Force -ErrorAction Stop) }
    $Path = Join-Path $Folder ('DeviceTest_{0}.json' -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
    $Obj = [pscustomobject]@{ Saved = (Get-Date).ToString('s'); Level = [string]$Data.Level; Verdict = [string]$Verdict.Verdict; Results = @($Data.Results) }
    [System.IO.File]::WriteAllText($Path, ($Obj | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($true)))
    return $Path
}

function Compare-DtRuns {
    # Two saved runs (objects from Save-DtResultsJson). Returns rows: Area, Test, Before, After, Change (Worse / Better / Same / New / Gone).
    param($Before, $After)

    $Rank = @{ FAIL = 0; WARN = 1; UNABLE = 2; SKIPPED = 2; PASS = 3 }
    $Key = { param($R) ([string]$R.Area + '|' + [string]$R.Name) }
    $B = @{}; foreach ($R in @($Before.Results)) { if ($null -ne $R) { $B[(& $Key $R)] = $R } }
    $A = @{}; foreach ($R in @($After.Results)) { if ($null -ne $R) { $A[(& $Key $R)] = $R } }
    $Rows = New-Object System.Collections.Generic.List[object]
    foreach ($K in (@($B.Keys) + @($A.Keys) | Sort-Object -Unique)) {
        $Old = $B[$K]; $New = $A[$K]
        $Change = 'Same'
        if ($null -eq $Old) { $Change = 'New' }
        elseif ($null -eq $New) { $Change = 'Gone' }
        elseif ([string]$Old.Status -ne [string]$New.Status) {
            if ([int]$Rank[[string]$New.Status] -lt [int]$Rank[[string]$Old.Status]) { $Change = 'Worse' }
            elseif ([int]$Rank[[string]$New.Status] -gt [int]$Rank[[string]$Old.Status]) { $Change = 'Better' }
            else { $Change = 'Changed' }
        }
        $Src = $New; if ($null -eq $Src) { $Src = $Old }
        $Rows.Add([ordered]@{ Area = [string]$Src.Area; Test = [string]$Src.Name; Before = $(if ($Old) { [string]$Old.Status } else { '-' }); After = $(if ($New) { [string]$New.Status } else { '-' }); Change = $Change })
    }
    return @($Rows.ToArray())
}

function Get-DtCompareModel {
    param($Before, $After, [string]$LogoB64 = '', [string]$Computer = '')

    $Rows = @(Compare-DtRuns $Before $After)
    $Order = @{ Worse = 0; Changed = 1; New = 2; Gone = 3; Better = 4; Same = 5 }
    $Sorted = @($Rows | Sort-Object @{ Expression = { $Order[[string]$_.Change] } }, @{ Expression = { $_.Area } })
    $Head = New-Object System.Collections.Generic.List[object]
    $Head.Add([pscustomobject]@{ K = 'Earlier run'; V = ('{0} ({1}) verdict: {2}' -f $Before.Saved, $Before.Level, $Before.Verdict) })
    $Head.Add([pscustomobject]@{ K = 'Later run'; V = ('{0} ({1}) verdict: {2}' -f $After.Saved, $After.Level, $After.Verdict) })
    $Head.Add([pscustomobject]@{ K = 'Got worse'; V = [string]@($Rows | Where-Object { $_.Change -eq 'Worse' }).Count })
    $Head.Add([pscustomobject]@{ K = 'Got better'; V = [string]@($Rows | Where-Object { $_.Change -eq 'Better' }).Count })
    $Secs = @(
        (New-InventorySection 'Summary' 'kv' $Head),
        (New-InventorySection 'Test by test (changes first)' 'table' $null @('Area', 'Test', 'Before', 'After', 'Change') $Sorted)
    )
    return [pscustomobject]@{ Title = 'Device Test Comparison'; Computer = $Computer; Date = (Get-Date -Format 'yyyy-MM-dd HH:mm'); Client = ''; Tech = ''; LogoB64 = $LogoB64; Sections = $Secs; Notes = @('A change from NOT TESTED to a result, or the reverse, is shown as Changed, not as better or worse.') }
}

$script:DeviceTesterHelperNames = @(
    'New-TestResult', 'Get-DtRequiredAreas', 'Get-TestVerdict', 'Get-BatteryHealth', 'Get-BatteryResult', 'Get-DiskHealthResult', 'ConvertFrom-SmartctlJson',
    'Get-MemoryLayoutResults', 'Compare-DeviceClaims', 'Get-EventsResults', 'Get-StressAnalysis', 'Get-KeyboardResult', 'Get-PhysicalCheckResults', 'Get-PortTestResult', 'Get-DtText',
    'Initialize-DtStress', 'Get-DtStressSource', 'Get-DtCim', 'Test-DtCancel', 'Get-DtIsLaptop', 'Get-DtState', 'Save-DtState', 'Get-InterruptedTestResult', 'Find-Smartctl',
    'Get-DtIdentityResults', 'Get-DtLockResults', 'Get-DtDiskSpeedResult', 'Get-DtStorageResults', 'Get-DtMemoryResults', 'Get-DtBatteryResults',
    'Get-DtEventCounts', 'Get-DtErrorResults', 'Get-DtDevicePresenceResults', 'Get-DtWindowsSecurityResults', 'Get-DtSample', 'Invoke-DtCpuStress', 'Get-DtOnBattery', 'Invoke-DtStabilityTests'
)

function Invoke-WorkerDeviceTester {
    # Runs every automatic test, in order. Interactive tests (keyboard, screen, ...) are done by the window afterwards.
    # A: Level, Claims (hashtable), StatePath, CancelPath, TempFolder, AppRoot
    param($A, $Sink)

    $Level = [string]$A.Level
    if (@('Quick', 'Standard', 'Full') -notcontains $Level) { $Level = 'Standard' }
    $Started = (Get-Date).ToString('s')
    $Results = New-Object System.Collections.Generic.List[object]
    $Facts = $null

    function Step {
        param([string]$Title, [scriptblock]$Body)
        if (Test-DtCancel ([string]$A.CancelPath)) { return }
        Write-Sink $Sink ('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Title)
        Save-DtState -Path ([string]$A.StatePath) -Running $true -Level $Level -Phase $Title -Results $Results.ToArray() -Started $Started
        try {
            foreach ($R in @(& $Body)) { if ($null -ne $R -and $null -ne $R.PSObject.Properties['Status']) { $Results.Add($R); Write-Sink $Sink ('    {0,-7} {1}: {2}' -f $R.Status, $R.Name, $R.Summary) } }
        }
        catch { $Results.Add((New-TestResult 'Windows' $Title 'UNABLE' ('This step stopped with an error: ' + $_.Exception.Message))); Write-Sink $Sink ('    UNABLE  ' + $Title + ': ' + $_.Exception.Message) }
    }

    try {
        $Prev = Get-DtState ([string]$A.StatePath)
        if ($Prev -and $Prev.Running) {
            $Kp = -1
            try { $Kp = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 41; StartTime = [datetime]$Prev.Updated } -ErrorAction Stop).Count } catch { if ($_.Exception.Message -match 'No events') { $Kp = 0 } }
            $Ir = Get-InterruptedTestResult -State $Prev -UnexpectedShutdownsSince $Kp
            if ($Ir) { $Results.Add($Ir); Write-Sink $Sink ('  ! ' + $Ir.Summary) }
        }

        $Claims = $A.Claims
        if ($null -eq $Claims) { $Claims = @{} }
        $ClaimsObj = [pscustomobject]@{ CpuText = [string]$Claims.CpuText; RamGB = [string]$Claims.RamGB; DiskGB = [string]$Claims.DiskGB }

        $IsLaptop = Get-DtIsLaptop
        Step 'Identity and advertised specifications' {
            $I = Get-DtIdentityResults $ClaimsObj
            $script:DtFacts = $I.Facts
            $I.Results
        }
        $Facts = $script:DtFacts
        Step 'Locks, management and activation' { Get-DtLockResults }
        $Smart = Find-Smartctl ([string]$A.AppRoot)
        Step 'Storage health' { Get-DtStorageResults -Level $Level -TempFolder ([string]$A.TempFolder) -SmartctlPath $Smart -Sink $Sink -CancelPath ([string]$A.CancelPath) }
        Step 'Memory' { Get-DtMemoryResults -Level $Level -Sink $Sink -CancelPath ([string]$A.CancelPath) }
        Step 'Battery and charger' { Get-DtBatteryResults -IsLaptop $IsLaptop }
        Step 'Windows errors, crashes and device faults (90 days)' { Get-DtErrorResults }
        Step 'Built-in devices' { Get-DtDevicePresenceResults -IsLaptop $IsLaptop }
        Step 'Windows and security' { Get-DtWindowsSecurityResults }
        Step ('Stress test (' + $Level + ')') { Invoke-DtStabilityTests -Level $Level -Sink $Sink -CancelPath ([string]$A.CancelPath) -StatePath ([string]$A.StatePath) -Results $Results.ToArray() -Started $Started -TempFolder ([string]$A.TempFolder) }
        $Cancelled = Test-DtCancel ([string]$A.CancelPath)
        Save-DtState -Path ([string]$A.StatePath) -Running $false -Level $Level -Phase 'Automatic tests finished' -Results $Results.ToArray() -Started $Started
        $Msg = ('Automatic tests finished: {0} results.' -f $Results.Count)
        if ($Cancelled) { $Msg = 'The test was cancelled. ' + $Msg }
        return (New-OpResult $true $Msg ($Results | ForEach-Object { '{0} {1}: {2}' -f $_.Status, $_.Name, $_.Summary } | Out-String) ([pscustomobject]@{ Results = $Results.ToArray(); Facts = $Facts; IsLaptop = $IsLaptop; Level = $Level; Started = $Started; Cancelled = $Cancelled }))
    }
    catch {
        Save-DtState -Path ([string]$A.StatePath) -Running $false -Level $Level -Phase 'Stopped by an error' -Results $Results.ToArray() -Started $Started
        return (New-OpResult $false ('The device test stopped: ' + $_.Exception.Message) '' ([pscustomobject]@{ Results = $Results.ToArray(); Facts = $Facts; IsLaptop = $true; Level = $Level; Started = $Started; Cancelled = $false }))
    }
}
