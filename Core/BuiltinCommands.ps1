# ==========================================================
# BUILT-IN CUSTOM COMMANDS
#   Commands the user adds in "Custom Commands" are saved in Data\Config\CustomCommands.json. A compiled exe cannot
#   rewrite itself, so to make a command permanent on every PC it is promoted to the BUILT-IN SET:
#     1. Custom Commands > "Export as Built-in Set" writes BuiltinCommands.json (built-in + saved commands).
#     2. Put that file in Core\ and rebuild (build/bundle.py inlines it into the exe)  -> permanent, in the exe.
#        or copy it next to the exe on a PC (sidecar, no rebuild)                       -> loaded at start.
#   Built-in commands behave like saved ones (same preview, audit line, Tweaks buttons, safe mode). Deleting one in the
#   program stores its name in Data\Config\DeletedBuiltins.json so it stays hidden on that PC.
#   Saved commands and the deleted list are also mirrored to %LOCALAPPDATA%\ITHelpDeskPro and restored when Data is missing.
#
#   Dot-sourced by IT-HelpDeskPro.ps1 and inlined by build/bundle.py.
# ==========================================================

$script:BuiltinCommandsJson = $null
$script:BuiltinCommandsData = $null

function ConvertFrom-CommandJson {
    # Unrolls the JSON array explicitly (Windows PowerShell 5.1 returns an array as one object) and keeps valid entries only.
    param([string]$Raw)

    $List = New-Object System.Collections.Generic.List[object]
    if ([string]::IsNullOrWhiteSpace($Raw)) { return @() }

    foreach ($Entry in (ConvertFrom-Json -InputObject $Raw)) {
        if ($null -ne $Entry -and $Entry.Name -and $Entry.Code) {
            $List.Add([pscustomobject]@{ Name = [string]$Entry.Name; Code = [string]$Entry.Code; Saved = [string]$Entry.Saved })
        }
    }
    return $List.ToArray()
}

function Merge-CommandSets {
    # Pure logic. Built-in commands not hidden by the deleted list, overridden by saved commands of the same name.
    # Source: 'Built-in' | 'Edited' (saved copy of a built-in name) | 'Local' (saved only).
    param($Builtin = @(), $User = @(), $Deleted = @())

    $Result = New-Object System.Collections.Generic.List[object]
    $Gone   = @($Deleted | ForEach-Object { [string]$_ })
    $UserNames = @($User | ForEach-Object { [string]$_.Name })
    $BuiltinNames = @($Builtin | ForEach-Object { [string]$_.Name })

    foreach ($B in @($Builtin)) {
        $N = [string]$B.Name
        if ($Gone -contains $N -or $UserNames -contains $N) { continue }
        $Result.Add([pscustomobject]@{ Name = $N; Code = [string]$B.Code; Saved = [string]$B.Saved; Source = 'Built-in' })
    }

    foreach ($U in @($User)) {
        $Source = 'Local'
        if ($BuiltinNames -contains [string]$U.Name) { $Source = 'Edited' }
        $Result.Add([pscustomobject]@{ Name = [string]$U.Name; Code = [string]$U.Code; Saved = [string]$U.Saved; Source = $Source })
    }

    return @($Result.ToArray() | Sort-Object Name)
}

function Get-BuiltinCommands {
    # Bundled set (inlined JSON in the single file, Core\BuiltinCommands.json in source mode), then a sidecar file
    # BuiltinCommands.json next to the program; the sidecar wins on the same name.
    if ($null -ne $script:BuiltinCommandsData) { return $script:BuiltinCommandsData }

    $Bundled = @()
    try {
        $Json = $script:BuiltinCommandsJson
        if ([string]::IsNullOrWhiteSpace($Json)) {
            $File = Join-Path $script:AppRoot 'Core\BuiltinCommands.json'
            if (Test-Path -LiteralPath $File) { $Json = Get-Content -LiteralPath $File -Raw -Encoding UTF8 }
        }
        $Bundled = @(ConvertFrom-CommandJson $Json)
    }
    catch { Write-AppLog -Level ERROR -Source 'Commands' -Message ('Built-in commands could not be read: ' + $_.Exception.Message) }

    $Side = @()
    try {
        $SideFile = Join-Path $script:AppRoot 'BuiltinCommands.json'
        if (Test-Path -LiteralPath $SideFile) { $Side = @(ConvertFrom-CommandJson (Get-Content -LiteralPath $SideFile -Raw -Encoding UTF8)) }
    }
    catch { Write-AppLog -Level ERROR -Source 'Commands' -Message ('BuiltinCommands.json next to the program could not be read: ' + $_.Exception.Message) }

    $SideNames = @($Side | ForEach-Object { [string]$_.Name })
    $script:BuiltinCommandsData = @(@($Bundled | Where-Object { $SideNames -notcontains [string]$_.Name }) + $Side)
    return $script:BuiltinCommandsData
}

function Get-CommandMirrorPath {
    param([string]$FileName)
    $Base = $env:LOCALAPPDATA
    if ([string]::IsNullOrWhiteSpace($Base)) { $Base = [Environment]::GetFolderPath('LocalApplicationData') }
    if ([string]::IsNullOrWhiteSpace($Base)) { return $null }
    return (Join-Path (Join-Path $Base 'ITHelpDeskPro') $FileName)
}

function Save-CommandMirror {
    param([string]$FileName, [string]$Json)
    try {
        $Path = Get-CommandMirrorPath $FileName
        if (-not $Path) { return }
        $Dir = Split-Path -Parent $Path
        if (-not (Test-Path -LiteralPath $Dir)) { [void](New-Item -ItemType Directory -Path $Dir -Force) }
        [System.IO.File]::WriteAllText($Path, $Json, (New-Object System.Text.UTF8Encoding($true)))
    }
    catch { }
}

function Restore-CommandMirror {
    # When the Data file is missing but the local mirror exists, copy it back (first run after Data was lost/moved).
    param([string]$FileName, [string]$Target)
    try {
        if (Test-Path -LiteralPath $Target) { return }
        $Path = Get-CommandMirrorPath $FileName
        if ($Path -and (Test-Path -LiteralPath $Path)) {
            Copy-Item -LiteralPath $Path -Destination $Target -Force -ErrorAction Stop
            Write-AppLog -Source 'Commands' -Message ('Restored ' + $FileName + ' from the local mirror.')
        }
    }
    catch { }
}

function Get-DeletedBuiltinFile { return (Join-Path (Get-AppStoragePaths).Config 'DeletedBuiltins.json') }

function Read-DeletedBuiltins {
    $File = Get-DeletedBuiltinFile
    Restore-CommandMirror 'DeletedBuiltins.json' $File
    if (-not (Test-Path -LiteralPath $File)) { return @() }

    try {
        $Raw = Get-Content -LiteralPath $File -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($Raw)) { return @() }
        $List = New-Object System.Collections.Generic.List[string]
        foreach ($N in (ConvertFrom-Json -InputObject $Raw)) { if ($N) { $List.Add([string]$N) } }
        return $List.ToArray()
    }
    catch { return @() }
}

function Write-DeletedBuiltins {
    param($Names)
    $Json = ConvertTo-Json -InputObject @(@($Names) | Sort-Object -Unique) -Depth 2
    [System.IO.File]::WriteAllText((Get-DeletedBuiltinFile), $Json, (New-Object System.Text.UTF8Encoding($true)))
    Save-CommandMirror 'DeletedBuiltins.json' $Json
}

function Read-AllCommands {
    # Built-in + saved commands, as shown in the Custom Commands list and the Windows Tweaks buttons.
    return @(Merge-CommandSets -Builtin @(Get-BuiltinCommands) -User @(Read-CustomCommands) -Deleted @(Read-DeletedBuiltins))
}

function Test-IsBuiltinName {
    param([string]$Name)
    return (@(Get-BuiltinCommands | Where-Object { [string]$_.Name -eq $Name }).Count -gt 0)
}

function Export-BuiltinCommandSet {
    $Items = @(Read-AllCommands)
    if ($Items.Count -eq 0) { Show-AppMessage 'There are no commands to export.' 'Custom commands' 'Information'; return }

    $Dialog = New-Object Microsoft.Win32.SaveFileDialog
    $Dialog.Filter   = 'JSON file (*.json)|*.json'
    $Dialog.FileName = 'BuiltinCommands.json'

    if ($Dialog.ShowDialog() -ne $true) { return }

    try {
        $Out = @($Items | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Code = $_.Code; Saved = $_.Saved } })
        [System.IO.File]::WriteAllText($Dialog.FileName, (ConvertTo-Json -InputObject $Out -Depth 3), (New-Object System.Text.UTF8Encoding($true)))
        Write-AppLog -Source 'Commands' -Message ('Exported built-in command set: {0} command(s) to {1}' -f $Items.Count, $Dialog.FileName)
        Show-AppMessage (("{0} command(s) exported as the built-in set.`n`nTo make them permanent in the program: save this file as Core\BuiltinCommands.json in the source, then rebuild (build\bundle.py, Build-Exe.ps1).`nTo use them on a PC without rebuilding: copy this file next to the exe (keep the name BuiltinCommands.json) and restart the program.") -f $Items.Count) 'Custom commands' 'Information'
    }
    catch { Show-AppMessage ('Export failed:' + "`n" + $_.Exception.Message) 'Custom commands' 'Error' }
}
