<#
  Signs IT-HelpDeskPro.exe with a code-signing certificate, so any change to the file breaks the signature
  and Windows shows who published it.

  Run from an open PowerShell window (not by double-click):

    # 1) you have a code-signing certificate (.pfx) from a trusted authority
    .\Sign-Exe.ps1 -PfxPath C:\certs\mycert.pfx

    # 2) no certificate yet: create a self-signed one for your own PCs (see the notes printed at the end)
    .\Sign-Exe.ps1 -CreateSelfSigned
#>
param(
    [string]$ExePath = (Join-Path $PSScriptRoot 'IT-HelpDeskPro.exe'),
    [string]$PfxPath,
    [SecureString]$PfxPassword,
    [switch]$CreateSelfSigned
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $ExePath)) { throw "Exe not found: $ExePath" }

$Cert = $null

if ($PfxPath) {
    $Password = $PfxPassword
    if ($null -eq $Password) { $Password = Read-Host 'Certificate password' -AsSecureString }
    $Cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($PfxPath, $Password)
}
elseif ($CreateSelfSigned) {
    $Cert = New-SelfSignedCertificate -Type CodeSigningCert -Subject 'CN=Eng.Yousef Ahmed - IT Help Desk Pro' `
        -CertStoreLocation Cert:\CurrentUser\My -NotAfter (Get-Date).AddYears(5)

    $CerFile = Join-Path (Split-Path -Parent $ExePath) 'ITHelpDeskPro-Publisher.cer'
    [void](Export-Certificate -Cert $Cert -FilePath $CerFile)
    Write-Host "Public certificate saved: $CerFile" -ForegroundColor Cyan
}
else {
    throw 'Use -PfxPath <file.pfx> or -CreateSelfSigned.'
}

$Result = $null
try {
    $Result = Set-AuthenticodeSignature -FilePath $ExePath -Certificate $Cert -HashAlgorithm SHA256 -TimestampServer 'http://timestamp.digicert.com'
}
catch {
    Write-Warning 'Time stamping failed (no internet?). Signing without a time stamp.'
    $Result = Set-AuthenticodeSignature -FilePath $ExePath -Certificate $Cert -HashAlgorithm SHA256
}

Write-Host ('Signature status: {0}' -f $Result.Status) -ForegroundColor Green

if ($CreateSelfSigned) {
    Write-Host ''
    Write-Host 'Self-signed certificate: Windows does not trust it by default.' -ForegroundColor Yellow
    Write-Host 'On every support PC (once, as Administrator), import ITHelpDeskPro-Publisher.cer into BOTH stores:'
    Write-Host '   Import-Certificate -FilePath .\ITHelpDeskPro-Publisher.cer -CertStoreLocation Cert:\LocalMachine\Root'
    Write-Host '   Import-Certificate -FilePath .\ITHelpDeskPro-Publisher.cer -CertStoreLocation Cert:\LocalMachine\TrustedPublisher'
    Write-Host 'In a domain, push the same certificate with Group Policy instead. After that the exe shows as signed.'
}
