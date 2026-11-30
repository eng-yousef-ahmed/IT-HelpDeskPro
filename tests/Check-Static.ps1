<#
  Static + logic checks that run WITHOUT Windows (PowerShell 7 on Linux/macOS/Windows) and without changing anything.
  What it covers:
    1. Every .ps1 parses with the PowerShell parser (syntax only).
    2. Core\Lang.ar.json is valid JSON, MainWindow.xaml is valid XML.
    3. Update hash check (Invoke-WorkerUpdate 'download'): missing hash / wrong hash / invalid hash file are
       refused and the .new file is deleted; correct hash (lower or upper case) is accepted.
    4. Safe mode logic (settings flag, safe-mode.flag file, hidden page list).
  What it does NOT cover: the WPF window, ps2exe, Windows cmdlets, UAC. Test those on Windows.

  Run:  pwsh -NoProfile -File tests/Check-Static.ps1
#>
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$Fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host ("PASS  " + $Name) -ForegroundColor Green }
    else { $script:Fail++; Write-Host ("FAIL  " + $Name + "  " + $Detail) -ForegroundColor Red }
}

# 1. syntax
foreach ($F in Get-ChildItem -LiteralPath $Root -Recurse -Include *.ps1) {
    $T = $null; $E = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($F.FullName, [ref]$T, [ref]$E)
    Check ('parse ' + $F.FullName.Substring($Root.Length + 1)) ($E.Count -eq 0) (($E | Select-Object -First 1 | ForEach-Object { 'line ' + $_.Extent.StartLineNumber + ': ' + $_.Message }) -join '')
}

# 2. data files
try { Get-Content -LiteralPath (Join-Path $Root 'Core/Lang.ar.json') -Raw -Encoding UTF8 | ConvertFrom-Json | Out-Null; Check 'Lang.ar.json is valid JSON' $true } catch { Check 'Lang.ar.json is valid JSON' $false $_.Exception.Message }
try { [void][xml](Get-Content -LiteralPath (Join-Path $Root 'UI/MainWindow.xaml') -Raw -Encoding UTF8); Check 'MainWindow.xaml is valid XML' $true } catch { Check 'MainWindow.xaml is valid XML' $false $_.Exception.Message }

# 3. update hash check: load the real functions from the main script
$Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root 'IT-HelpDeskPro.ps1'), [ref]$null, [ref]$null)
foreach ($Name in 'New-OpResult', 'Invoke-WorkerUpdate') {
    $Def = $Ast.Find({ param($X) $X -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $X.Name -eq $Name }, $true)
    Invoke-Expression $Def.Extent.Text
}
function Write-Sink { param($Sink, $Text) }

$Tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('hdp-test-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $Tmp)
try {
    $Share = Join-Path $Tmp 'share'; [void](New-Item -ItemType Directory -Path $Share)
    $Bytes = New-Object byte[] 200000; (New-Object System.Random 7).NextBytes($Bytes)
    [System.IO.File]::WriteAllBytes((Join-Path $Share 'App.exe'), $Bytes)
    $Dest = Join-Path $Tmp 'App.exe.new'
    $Hash = (Get-FileHash -LiteralPath (Join-Path $Share 'App.exe') -Algorithm SHA256).Hash.ToLowerInvariant()
    $HashFile = Join-Path $Share 'App.exe.sha256'
    function Run { Remove-Item -LiteralPath $Dest -ErrorAction SilentlyContinue; Invoke-WorkerUpdate -A @{ Task = 'download'; Folder = $Share; File = 'App.exe'; Dest = $Dest } -Sink $null }

    $R = Run;                                                              Check 'hash: missing .sha256 is refused' (-not $R.Ok -and -not (Test-Path $Dest))
    [System.IO.File]::WriteAllText($HashFile, "$Hash  App.exe");           $R = Run; Check 'hash: correct hash is accepted' ($R.Ok -and (Test-Path $Dest))
    [System.IO.File]::WriteAllText($HashFile, $Hash.ToUpperInvariant());   $R = Run; Check 'hash: upper-case bare hash is accepted' $R.Ok
    [System.IO.File]::WriteAllText($HashFile, ('0' * 64) + '  App.exe');    $R = Run; Check 'hash: wrong hash is refused and .new deleted' (-not $R.Ok -and -not (Test-Path $Dest))
    [System.IO.File]::WriteAllText($HashFile, 'not a hash');               $R = Run; Check 'hash: invalid hash file is refused' (-not $R.Ok -and -not (Test-Path $Dest))
    [System.IO.File]::WriteAllText($HashFile, "$Hash  App.exe")
    $Bytes[5] = $Bytes[5] -bxor 1; [System.IO.File]::WriteAllBytes((Join-Path $Share 'App.exe'), $Bytes)
    $R = Run;                                                              Check 'hash: exe changed after publishing is refused' (-not $R.Ok)

    # 4. safe mode logic
    . (Join-Path $Root 'Core/SafeMode.ps1')
    $script:AppRoot = Join-Path $Tmp 'app'; [void](New-Item -ItemType Directory -Path $script:AppRoot)
    $script:Settings = @{ SafeMode = $false }
    Check 'safe mode: off by default' (-not (Test-SafeModeActive))
    Check 'safe mode: Tweaks page not blocked when off' (-not (Test-PageBlockedBySafeMode 'Tweaks'))
    $script:Settings.SafeMode = $true
    Check 'safe mode: on from setting' (Test-SafeModeActive)
    Check 'safe mode: Tweaks, Optimizer, Commands blocked' ((Test-PageBlockedBySafeMode 'Tweaks') -and (Test-PageBlockedBySafeMode 'Optimizer') -and (Test-PageBlockedBySafeMode 'Commands'))
    Check 'safe mode: Dashboard and Fixes still allowed' (-not (Test-PageBlockedBySafeMode 'Dashboard') -and -not (Test-PageBlockedBySafeMode 'Fixes'))
    $script:Settings.SafeMode = $false
    [System.IO.File]::WriteAllText((Join-Path $script:AppRoot 'safe-mode.flag'), '')
    Check 'safe mode: flag file forces it on and locks it' ((Test-SafeModeActive) -and (Test-SafeModeLocked))
}
finally { Remove-Item -LiteralPath $Tmp -Recurse -Force -ErrorAction SilentlyContinue }

if ($Fail -gt 0) { Write-Host "$Fail check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.' -ForegroundColor Green
