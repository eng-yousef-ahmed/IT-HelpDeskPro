<#
  Bumps the version in every place it lives. Run from the repo root:
    pwsh -File build/Set-Version.ps1 -Version 9.9
  Places: IT-HelpDeskPro.ps1 ($script:AppVersion), UI/MainWindow.xaml (sidebar text), README.md, README.txt,
  build/README-build.txt, build/Build-Exe.ps1 (exe file version X.Y.0.0).
  Then run build/bundle.py, tests/Check-Static.ps1, and build on Windows (docs/RELEASE.md).
#>
param([Parameter(Mandatory)][ValidatePattern('^\d+\.\d+$')][string]$Version)
$Root = Split-Path -Parent $PSScriptRoot
$Old = ([regex]::Match((Get-Content -LiteralPath (Join-Path $Root 'IT-HelpDeskPro.ps1') -Raw), "AppVersion = '(\d+\.\d+)'")).Groups[1].Value
if (-not $Old) { throw 'Current version not found.' }
$Map = @(
    @('IT-HelpDeskPro.ps1',       "AppVersion = '$Old'",  "AppVersion = '$Version'"),
    @('UI/MainWindow.xaml',       "Text=`"v$Old`"",       "Text=`"v$Version`""),
    @('README.md',                "Version $Old",         "Version $Version"),
    @('README.txt',               "Pro v$Old",            "Pro v$Version"),
    @('build/README-build.txt',   "(v$Old)",              "(v$Version)"),
    @('build/Build-Exe.ps1',      "-version '$Old.0.0'",  "-version '$Version.0.0'")
)
foreach ($M in $Map) {
    $P = Join-Path $Root $M[0]
    $T = [System.IO.File]::ReadAllText($P)
    if (-not $T.Contains($M[1])) { Write-Warning ("not found in " + $M[0]); continue }
    [System.IO.File]::WriteAllText($P, $T.Replace($M[1], $M[2]), (New-Object System.Text.UTF8Encoding($true)))
    Write-Host ("updated " + $M[0])
}
Write-Host "Version $Old -> $Version"
