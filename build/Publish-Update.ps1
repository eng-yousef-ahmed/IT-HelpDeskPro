<#
  Publishes a new version of the program to the shared update folder that the program checks
  (Settings > Updates). Run it from an open PowerShell window after building the exe:

    .\Publish-Update.ps1 -Folder \\server\IT\HelpDeskPro -Notes "Added remote computers"
#>
param(
    [Parameter(Mandatory = $true)][string]$Folder,
    [string]$ExePath = (Join-Path $PSScriptRoot 'IT-HelpDeskPro.exe'),
    [string]$Notes = ''
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $ExePath)) { throw "Exe not found: $ExePath (build it first with Build-Exe.ps1)" }
if (-not (Test-Path -LiteralPath $Folder))  { [void](New-Item -ItemType Directory -Path $Folder -Force) }

$Raw = (Get-Item -LiteralPath $ExePath).VersionInfo.FileVersion
$Parts = @(([string]$Raw).Split('.') | Where-Object { $_ -match '^\d+$' })
if ($Parts.Count -lt 3) { throw "The exe has no usable file version: '$Raw'" }
$Version = ($Parts[0..2] -join '.')

Copy-Item -LiteralPath $ExePath -Destination (Join-Path $Folder ([System.IO.Path]::GetFileName($ExePath))) -Force
[System.IO.File]::WriteAllText((Join-Path $Folder 'version.txt'), $Version)
if ($Notes) { [System.IO.File]::WriteAllText((Join-Path $Folder 'notes.txt'), $Notes) }

Write-Host "Published version $Version to $Folder" -ForegroundColor Green
