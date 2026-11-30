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

$Target = Join-Path $Folder ([System.IO.Path]::GetFileName($ExePath))
Copy-Item -LiteralPath $ExePath -Destination $Target -Force

# SHA256 of the file now in the folder; the program refuses to install an update that does not match.
# Written BEFORE version.txt, so a client never sees a new version without its hash.
$Sha = [System.Security.Cryptography.SHA256]::Create()
$Stream = [System.IO.File]::OpenRead($Target)
try { $Hash = ([System.BitConverter]::ToString($Sha.ComputeHash($Stream))).Replace('-', '').ToLowerInvariant() }
finally { $Stream.Dispose(); $Sha.Dispose() }
[System.IO.File]::WriteAllText(($Target + '.sha256'), ($Hash + '  ' + [System.IO.Path]::GetFileName($Target)), (New-Object System.Text.UTF8Encoding($false)))
Write-Host "SHA256: $Hash" -ForegroundColor Cyan

[System.IO.File]::WriteAllText((Join-Path $Folder 'version.txt'), $Version)
if ($Notes) { [System.IO.File]::WriteAllText((Join-Path $Folder 'notes.txt'), $Notes) }

Write-Host "Published version $Version to $Folder" -ForegroundColor Green
