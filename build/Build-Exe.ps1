# ==========================================================
# Build-Exe.ps1  -  turns IT-HelpDeskPro-Single.ps1 into ONE .exe
# Run once on a Windows PC with internet access (right-click > Run with PowerShell).
# Result: IT-HelpDeskPro.exe  (icon, asks for Administrator automatically, no console window)
# ==========================================================

$ErrorActionPreference = 'Stop'
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path

$Single = Join-Path $Here 'IT-HelpDeskPro-Single.ps1'
foreach ($Need in @($Single, (Join-Path $Here 'Logo.ico'))) {
    if (-not (Test-Path -LiteralPath $Need)) { throw "Missing file: $Need  (run 'python bundle.py' first, or download the repo again)" }
}

if (-not (Get-Module -ListAvailable -Name ps2exe)) {
    Write-Host 'Installing the ps2exe module (one time)...'
    Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope CurrentUser | Out-Null
    Install-Module -Name ps2exe -Scope CurrentUser -Force
}

Import-Module ps2exe

Invoke-ps2exe `
    -inputFile  (Join-Path $Here 'IT-HelpDeskPro-Single.ps1') `
    -outputFile (Join-Path $Here 'IT-HelpDeskPro.exe') `
    -iconFile   (Join-Path $Here 'Logo.ico') `
    -noConsole -requireAdmin -STA `
    -title 'IT Help Desk Pro' -product 'IT Help Desk Pro' `
    -company 'Eng.Yousef Ahmed' -copyright 'Eng.Yousef Ahmed' -version '10.0.0.0'

Write-Host ''
Write-Host 'Done: IT-HelpDeskPro.exe was created next to this script.'
Write-Host 'Keep ONLY the .exe for distribution. Do not share the .ps1 files.'
pause
