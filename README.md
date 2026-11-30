# IT Help Desk Pro

Portable Windows IT-support toolkit — PowerShell 5.1 + WPF, shipped as a single exe (ps2exe). No installation, runs as Administrator. English / Arabic UI.

أداة دعم فني محمولة لأجهزة Windows: ملف exe واحد بدون تثبيت، بصلاحيات Administrator، وواجهة عربي وإنجليزي.

By **Eng.Yousef Ahmed** · Version 10.0

## Features / المميزات

18 pages in 6 sidebar groups:

| Group | Pages |
| --- | --- |
| HELP DESK | Quick Fixes (8 playbooks), Service Log + Device Health Report (HTML), Remote Computers |
| OVERVIEW | Dashboard, System Diagnostics |
| TROUBLESHOOT | Network Tools, Network Scanner, Printers, Hardware & Drivers, Users & Domain (was Accounts & Active Directory) |
| MAINTAIN & PROTECT | Cleanup & Repair (was Windows Maintenance), Security & Firewall |
| INSTALL | Install Programs (239) |
| ADVANCED (ADMIN) | Windows Tweaks (65), Optimizer (34 debloat items, 3 presets), Custom Commands |
| SYSTEM | Reports & Logs, Settings (language, updates) |

Custom Commands: any PowerShell code can be saved as a button and runs as admin, with no safety filtering — you are responsible for what you save.

## Run from source

```
Start-ITHelpDeskPro.cmd
```
(or run `IT-HelpDeskPro.ps1` from an elevated PowerShell).

## Build the single exe

1. (Optional — the generated file is already committed) `python build/bundle.py` — needs Python + Pillow; inlines code, XAML, logo, catalog and Arabic strings into one `.ps1` (UTF-8 with BOM).
2. On Windows: right-click `build/Build-Exe.ps1` > Run with PowerShell — compiles `build/IT-HelpDeskPro-Single.ps1` with ps2exe (needs internet the first time).
3. `build/Sign-Exe.ps1` — optional code signing.
4. `build/Publish-Update.ps1` — publishes a new version to a shared folder for auto-update.

See `build/README-build.txt` for details. Auto-update works only with the compiled exe.

## Finding your way / التنقل

- **Search the menu:** type in the box at the top of the sidebar, or press **Ctrl+K**. Enter opens the first match, Esc clears.
- **Favorite fixes:** pin quick fixes from Quick Fixes ("Pin / Unpin on Dashboard"); they appear as one-click buttons on the Dashboard.
- **Copy Ticket Text** (Service Log): copies the selected entry (or the form) as plain text for a ticket or message.
- **Custom commands:** the exact code is always shown before it runs, and every run is written to the log (user, computer, admin or not, SHA256 prefix, start of the code).
- **Settings:** *Export Settings* copies Settings.json to the Reports folder; *Check Update Folder Security* reads the folder permissions and warns if ordinary users can write there.
- Renamed pages: Accounts & Active Directory is now **Users & Domain**; Windows Maintenance is now **Cleanup & Repair**. Windows Tweaks, Optimizer and Custom Commands moved to **ADVANCED (ADMIN)** at the bottom of the sidebar.

## Safe mode / الوضع الآمن

Settings > "Safe mode" hides Windows Tweaks, Windows Optimizer and Custom Commands (for junior staff). To lock it, create an empty `safe-mode.flag` next to the program: the checkbox then cannot be turned off from inside the program. It hides pages only; it is not a security boundary. Details: [docs/ADMIN-GUIDE.md](docs/ADMIN-GUIDE.md).

## Updates and integrity / التحديثات

`build/Publish-Update.ps1` copies the exe, writes `<exe>.sha256` and then `version.txt`. Before installing, the program hashes the downloaded file and refuses it (and deletes it) if the hash file is missing, invalid or different. This catches damaged or swapped files, but only helps if the update folder is write-protected for normal users: see the admin guide.

## Checks without Windows

`pwsh -NoProfile -File tests/Check-Static.ps1` (PowerShell 7) parses every script, validates the JSON/XAML, and tests the update hash check and safe mode logic. It does not test the WPF window or Windows cmdlets.

## Status

Logic was verified with parse checks and stubbed test harnesses on Linux. Real-Windows runs (WPF UI, ps2exe build, Windows cmdlets) have **not** been tested yet — test on a few machines before wide rollout.

No Windows/Office activation tools are included; "Check Activation Status" is read-only.

## Adding your own programs (Office, AutoCAD, ...)

Install Programs → **Add Local Program...** → pick the installer, give it a name and the silent arguments (an icon is optional: a .png/.ico/.jpg, or a program .exe to take its icon). It appears under the category *My Programs* and installs like any other entry (saved in `Config\LocalApps.json`). Use **Remove Local Program** to take it off the list. Foxit PDF Reader is already in the built-in catalog.

Silent-argument examples (verify against your own installer):
- Microsoft Office (Office Deployment Tool `setup.exe`): `/configure Configuration.xml`
- Any `.msi`: leave empty (`/qn /norestart` is used)
- Installers on a network share or flash drive work; a path relative to the program folder (e.g. `Installers\Setup.exe`) works too.

## Program icons

Icons in `Core/Catalog.json` (`icon` = 48x48 PNG, base64) come from the programs' own logos (dashboard-icons, selfh.st icons, Simple Icons, Papirus, Iconify "logos"/"devicon"), all rendered to the same size. Programs whose logo could not be fetched keep a lettered placeholder; to replace one, put a 48x48 PNG (base64) in its `icon` field and run `python build/bundle.py`.

Local programs can keep a **copy of the installer inside the Data folder** (`Data\Installers\<id>\`), so they keep working even if the original file is moved or deleted. Tick *Copy the whole folder* for installers that come with extra files. Move the `Data` folder together with the exe to use the list on another PC.
