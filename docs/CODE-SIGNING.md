# Code signing (prepared, not done yet) / توقيع البرنامج

Nothing here has been run. It only prepares the steps so you can decide.

## Why
A signed exe shows your name as publisher, and Windows (SmartScreen, antivirus, AppLocker) trusts it more. Any change to the file breaks the signature.

## Options
| Option | Cost | Who trusts it |
|---|---|---|
| Certificate from a public authority (OV/EV code signing) | about 100-400 USD per year, identity check needed | every Windows PC |
| Internal CA (Active Directory Certificate Services) | free if you already run AD | domain PCs |
| Self-signed certificate (`build\Sign-Exe.ps1 -CreateSelfSigned`) | free | only PCs where you import the .cer |

## Steps for the free options (company PCs)
1. Build the exe (`build\Build-Exe.ps1`).
2. Sign: `build\Sign-Exe.ps1 -CreateSelfSigned` (or `-PfxPath your.pfx` with an internal-CA or purchased certificate). It also writes `ITHelpDeskPro-Publisher.cer`.
3. Trust it on the PCs: Group Policy > Computer Configuration > Windows Settings > Security Settings > Public Key Policies. Import the .cer into "Trusted Root Certification Authorities" (self-signed only) and "Trusted Publishers". Without a domain, run the two `Import-Certificate` lines that Sign-Exe prints, as Administrator.
4. Check on one PC: right-click the exe > Properties > Digital Signatures, or `Get-AuthenticodeSignature .\IT-HelpDeskPro.exe` shows `Valid`.
5. Only then run `build\Publish-Update.ps1`. Sign BEFORE publishing: the SHA256 file is made from the signed exe, and re-signing later changes the hash.

## Things to confirm first
- Your security policy allows installing an extra trusted root/publisher certificate (self-signed). Prefer an internal CA, or add only to Trusted Publishers if the policy allows it.
- Keep the private key (.pfx) offline and password protected; do not commit it (.gitignore already excludes *.pfx).
- The signing step does not change how the program works. If the exe was built with ps2exe, sign the final exe only.
