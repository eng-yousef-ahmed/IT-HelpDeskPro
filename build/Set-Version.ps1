<#
  Bumps the version in every place it lives. Run from the repo root:
    pwsh -File build/Set-Version.ps1 -Version 10.1
    pwsh -File build/Set-Version.ps1 -Version 10.1.2 -RebuildBundle
  Places: IT-HelpDeskPro.ps1 ($script:AppVersion), UI/MainWindow.xaml (sidebar text), README.md, README.txt,
  build/README-build.txt, build/Build-Exe.ps1 (default exe file version X.Y.Z.0).
  Then run build/bundle.py (or pass -RebuildBundle), tests/Check-Static.ps1, and tag vX.Y.Z (docs/RELEASE.md).
#>
param(
    [Parameter(Mandatory)][ValidatePattern('^\d+\.\d+(\.\d+)?$')][string]$Version,
    [switch]$RebuildBundle
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$Old = ([regex]::Match((Get-Content -LiteralPath (Join-Path $Root 'IT-HelpDeskPro.ps1') -Raw), "AppVersion = '(\d+\.\d+(?:\.\d+)?)'")).Groups[1].Value
if (-not $Old) { throw 'Current version not found.' }

$OldParts = @($Old.Split('.')); while ($OldParts.Count -lt 4) { $OldParts += '0' }
$NewParts = @($Version.Split('.')); while ($NewParts.Count -lt 4) { $NewParts += '0' }
$Old4 = $OldParts[0..3] -join '.'
$New4 = $NewParts[0..3] -join '.'

$Map = @(
    @('IT-HelpDeskPro.ps1',     "AppVersion = '$Old'",     "AppVersion = '$Version'"),
    @('UI/MainWindow.xaml',     "Text=`"v$Old`"",          "Text=`"v$Version`""),
    @('README.md',              "Version $Old",            "Version $Version"),
    @('README.txt',             "Pro v$Old",               "Pro v$Version"),
    @('build/README-build.txt', "(v$Old)",                 "(v$Version)"),
    @('build/Build-Exe.ps1',    "`$FileVersion = '$Old4'", "`$FileVersion = '$New4'")
)

foreach ($M in $Map) {
    $P = Join-Path $Root $M[0]
    $T = [System.IO.File]::ReadAllText($P, [System.Text.Encoding]::UTF8)
    if (-not $T.Contains($M[1])) { Write-Warning ("not found in " + $M[0]); continue }
    [System.IO.File]::WriteAllText($P, $T.Replace($M[1], $M[2]), (New-Object System.Text.UTF8Encoding($true)))
    Write-Host ("updated " + $M[0])
}

Write-Host "Version $Old -> $Version (exe $New4)"

if ($RebuildBundle) {
    $Py = Get-Command python3 -All -ErrorAction SilentlyContinue | Where-Object { $_.Source -notlike '*\Microsoft\WindowsApps\*' } | Select-Object -First 1
    if (-not $Py) { $Py = Get-Command python -All -ErrorAction SilentlyContinue | Where-Object { $_.Source -notlike '*\Microsoft\WindowsApps\*' } | Select-Object -First 1 }
    if (-not $Py) { throw 'Python not found to rebuild bundle.' }
    & $Py.Source (Join-Path $PSScriptRoot 'bundle.py')
    if ($LASTEXITCODE -ne 0) { throw 'bundle.py failed.' }
}
