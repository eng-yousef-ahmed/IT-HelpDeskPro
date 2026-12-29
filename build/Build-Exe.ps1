# ==========================================================
# Build-Exe.ps1  -  turns IT-HelpDeskPro-Single.ps1 into ONE .exe
# Run on a Windows PC with internet access (right-click > Run with PowerShell),
# or in CI with:  .\Build-Exe.ps1 -NonInteractive -Version 10.0.0
# Result: IT-HelpDeskPro.exe  (icon, asks for Administrator automatically, no console window)
# ==========================================================
param(
    [string]$Version = '',
    [string]$OutputFile = '',
    [switch]$NonInteractive
)

$ErrorActionPreference = 'Stop'
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path

$Single = Join-Path $Here 'IT-HelpDeskPro-Single.ps1'
foreach ($Need in @($Single, (Join-Path $Here 'Logo.ico'))) {
    if (-not (Test-Path -LiteralPath $Need)) { throw "Missing file: $Need  (run 'python bundle.py' first, or download the repo again)" }
}

if ([string]::IsNullOrWhiteSpace($OutputFile)) {
    $OutputFile = Join-Path $Here 'IT-HelpDeskPro.exe'
}

$FileVersion = '10.0.0.0'
if (-not [string]::IsNullOrWhiteSpace($Version)) {
    $Clean = $Version.Trim().TrimStart('v')
    $Parts = @($Clean.Split('.') | Where-Object { $_ -match '^\d+$' })
    while ($Parts.Count -lt 4) { $Parts += '0' }
    $FileVersion = ($Parts[0..3] -join '.')
}

if (-not (Get-Module -ListAvailable -Name ps2exe)) {
    Write-Host 'Installing the ps2exe module (one time)...'
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope CurrentUser | Out-Null
    Install-Module -Name ps2exe -Scope CurrentUser -Force
}

Import-Module ps2exe

Invoke-ps2exe `
    -inputFile  $Single `
    -outputFile $OutputFile `
    -iconFile   (Join-Path $Here 'Logo.ico') `
    -noConsole -requireAdmin -STA `
    -title 'IT Help Desk Pro' -product 'IT Help Desk Pro' `
    -company 'Eng.Yousef Ahmed' -copyright 'Eng.Yousef Ahmed' -version $FileVersion

if (-not (Test-Path -LiteralPath $OutputFile)) {
    throw "Build failed: $OutputFile was not created."
}

Write-Host ''
Write-Host ("Done: {0} (version {1}) was created." -f $OutputFile, $FileVersion)
Write-Host 'Keep ONLY the .exe for distribution. Do not share the .ps1 files.'
if (-not $NonInteractive) { pause }
