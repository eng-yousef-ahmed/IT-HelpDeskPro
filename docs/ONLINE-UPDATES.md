# Online updates

The program can find and install updates from the internet. This page says what is built, what is still needed, and the limits.

## Update modes (Settings > Updates)
- **Notify only (default):** when the program opens it checks. If a newer version exists it tells the user and asks. The user decides.
- **Automatic:** checks when the program opens, downloads, verifies the SHA256 hash, installs and restarts. Works for the compiled exe only.
- **Manual:** no check at startup. The user presses **Update Online**.
- **Disabled:** no checks. Both update buttons are off.

Where the program looks: the online address if one is set (Settings, or built into the program), otherwise the shared update folder.

## What is still needed: a public place for the release files
The source repository is private. A user on another network cannot download from a private repository without a login, and a token or password must never be put inside the program (anyone can read it out of the exe).

The safe way is a **separate public location that holds only the published files** and no source code:

    version.txt
    notes.txt                      (optional)
    IT-HelpDeskPro.exe
    IT-HelpDeskPro.exe.sha256

`build\Publish-Update.ps1 -Folder <folder>` creates exactly these files. Upload them to the public location, then put its address in Settings > Online update address, or into `$script:BuiltinUpdateUrl` in `Core\Updates.ps1` before building.

Options, safest first:
1. A new **public repository that holds only releases** (for example `IT-HelpDeskPro-releases`). Address: `https://github.com/<user>/<repo>/releases/latest/download` (attach the four files to each release) or `https://raw.githubusercontent.com/<user>/<repo>/main` (commit the four files). The source repository stays private.
2. Your own web server or storage with https (for example a Supabase storage bucket with public read).

## Limits (honest)
- The SHA256 check protects against a damaged or swapped download. The hash file is fetched from the same place as the exe, so someone who controls that place can replace both. Protect who can upload there (a GitHub account with two-step sign-in). Signing the exe (docs\CODE-SIGNING.md) is the next step.
- Only https is accepted. A redirect to http is refused. Files over 300 MB are refused.
- Versions older than 10.0 do not have this code: the first install of the new version is manual.
- The import-settings function never imports the update address or folder, so a settings file cannot send updates to another server.
- Not tested on Windows: the real download over the internet, the restart, and the settings page layout. Tested on Linux against a local test server: version read, hash accepted, wrong hash refused, missing hash refused, plain http refused.
