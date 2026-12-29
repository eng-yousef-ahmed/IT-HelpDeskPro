<#
  Local developer verification script (run before committing or tagging a release):
    powershell -NoProfile -ExecutionPolicy Bypass -File build\Invoke-ReleaseCheck.ps1
  Steps:
    1. Rebuild build\IT-HelpDeskPro-Single.ps1 via build\bundle.py (unless -SkipBundle).
    2. Verify UTF-8 BOM on every .ps1 file containing non-ASCII characters.
    3. Run tests\Check-Static.ps1.
    4. Run PSScriptAnalyzer for Error-severity issues if the module is installed.
#>
param(
    [switch]$SkipBundle
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot

if (-not $SkipBundle) {
    Write-Host '=== 1/4 Rebuilding single-file bundle ===' -ForegroundColor Cyan
    $Py = Get-Command python3 -All -ErrorAction SilentlyContinue | Where-Object { $_.Source -notlike '*\Microsoft\WindowsApps\*' } | Select-Object -First 1
    if (-not $Py) { $Py = Get-Command python -All -ErrorAction SilentlyContinue | Where-Object { $_.Source -notlike '*\Microsoft\WindowsApps\*' } | Select-Object -First 1 }
    if (-not $Py) { throw 'Python not found. Install Python 3 + Pillow, or pass -SkipBundle.' }
    & $Py.Source (Join-Path $Root 'build\bundle.py')
    if ($LASTEXITCODE -ne 0) { throw 'bundle.py failed.' }
}

Write-Host '=== 2/4 Checking UTF-8 BOM on non-ASCII .ps1 files ===' -ForegroundColor Cyan
$MissingBom = @()
foreach ($F in Get-ChildItem -LiteralPath $Root -Recurse -Filter *.ps1 -File) {
    $Bytes = [IO.File]::ReadAllBytes($F.FullName)
    $HasBom = ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF)
    $Text = [IO.File]::ReadAllText($F.FullName, [Text.Encoding]::UTF8)
    if (($Text -match '[^\x00-\x7F]') -and -not $HasBom) {
        $MissingBom += $F.FullName.Substring($Root.Length + 1)
    }
}
if ($MissingBom.Count -gt 0) {
    throw ("Non-ASCII .ps1 file(s) missing UTF-8 BOM: " + ($MissingBom -join ', '))
}
Write-Host 'PASS  UTF-8 BOM check' -ForegroundColor Green

Write-Host '=== 3/4 Running tests\Check-Static.ps1 ===' -ForegroundColor Cyan
& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'tests\Check-Static.ps1')
if ($LASTEXITCODE -ne 0) { throw 'Check-Static.ps1 failed.' }

Write-Host '=== 4/4 PSScriptAnalyzer (optional) ===' -ForegroundColor Cyan
if (Get-Module -ListAvailable -Name PSScriptAnalyzer) {
    $Issues = @()
    foreach ($Target in @((Join-Path $Root 'IT-HelpDeskPro.ps1'), (Join-Path $Root 'Core'), (Join-Path $Root 'build'))) {
        $Issues += @(Invoke-ScriptAnalyzer -Path $Target -Recurse -Severity Error -ExcludeRule PSUseDeclaredVarsMoreThanAssignments)
    }
    if ($Issues.Count -gt 0) {
        $Issues | Format-Table ScriptName, Line, RuleName, Message -AutoSize
        throw ("PSScriptAnalyzer found {0} error(s)." -f $Issues.Count)
    }
    Write-Host 'PASS  PSScriptAnalyzer (0 errors)' -ForegroundColor Green
}
else {
    Write-Host 'SKIP  PSScriptAnalyzer not installed (Install-Module PSScriptAnalyzer -Scope CurrentUser).' -ForegroundColor Yellow
}

Write-Host ''
Write-Host 'All release checks finished successfully.' -ForegroundColor Green
