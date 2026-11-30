IT Help Desk Pro - single file edition (v10.0)

IT-HelpDeskPro-Single.ps1   everything in ONE file (UI, logo, code embedded)
Logo.ico                    icon for the exe
Build-Exe.ps1               builds IT-HelpDeskPro.exe from the single file
Sign-Exe.ps1                signs the exe (own certificate or a self-signed one)
Publish-Update.ps1          copies a new exe + version.txt to the shared update folder

Steps (on a Windows PC, once):
1. Put the three files in one folder.
2. Right-click Build-Exe.ps1 > Run with PowerShell (needs internet the first time to get ps2exe).
3. Take IT-HelpDeskPro.exe and use it. It runs as Administrator (UAC prompt), no installation.
   Settings, logs, reports and saved commands are kept in a "Data" folder next to the exe.

Note: an exe built this way discourages editing and logo swapping, but it is not
tamper-proof - a determined person can extract the script from it. For real protection
sign the exe with a code-signing certificate and keep it where users cannot write.

Updates: set the shared update folder in Settings > Updates. Run Publish-Update.ps1 after each build (it also writes IT-HelpDeskPro.exe.sha256);
the program checks version.txt, verifies the SHA256, and replaces itself with the new exe (it restarts). Lock the folder against writes by normal users (docs/ADMIN-GUIDE.md).
Language: Settings > Language (English / Arabic menus, titles and buttons).
