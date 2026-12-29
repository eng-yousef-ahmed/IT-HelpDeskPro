# Changelog

## Unreleased (after 10.0)
- CI/CD automation (Phase 1): added GitHub Actions workflows (`.github/workflows/ci.yml` for PS 5.1/7 static checks, bundle drift, UTF-8 BOM, PSScriptAnalyzer, and preview build on `main`; `.github/workflows/release.yml` for tag-based exe builds, optional signing via secrets, SHA256/metadata generation, and GitHub Releases) plus `.github/dependabot.yml`.
- Build scripts: added `-NonInteractive`, `-Version`, and `-OutputFile` to `build/Build-Exe.ps1`; `-PfxPassword` to `build/Sign-Exe.ps1`; `X.Y.Z` support and `-RebuildBundle` to `build/Set-Version.ps1`; added `build/Invoke-ReleaseCheck.ps1`.
- Audit & UI improvements (PR #2): expanded built-in commands (+6 read-only), expanded Windows panels (14 -> 31), added allowlisted quick network commands (`ipconfig`, `arp`, `route`, `netstat`), added `Copy` buttons across all output boxes, fixed `Invoke-WorkerNtpFix` resync check, disposed `TcpClient` in remote test, added `TextBox` tooltip translation, UTF-8 BOM on non-ASCII scripts, and added 27 Arabic translations.
- Quick Fixes: restored `printer` and `winupdate` as guided diagnostic playbooks (total 8, matching `README.md`).
- Fix: inventory report now wraps `Win32_SystemEnclosure` and `Win32_Processor` CIM results in `@(...)` so Device Type and Asset Tag are not dropped on Windows PowerShell 5.1.
- Fix: automatic update works when the program folder has a non-English (Arabic) name.
- Fix: a custom command that raises a PowerShell error, or ends with a non-zero exit code of its last console tool, is reported as FAILED.
- Fix: internet speed test shows megabits correctly (was about 5% low).
- Safety: cleanup and folder measuring never follow junctions or symbolic links.
- The program cannot be closed while Clear Print Queue, Windows Update cache cleanup or Windows Update reset is running.
- Warning before per-user changes when the program runs as a different account than the signed-in user.
- SFC: when the result text cannot be read (non-English Windows), the message says to read the output.
- Monitors: manufacturer, model and serial number of every connected screen (EDID: WmiMonitorID, then registry EDID, then Win32_DesktopMonitor), laptop panels marked, placeholder serials ignored, honest text when a screen stores no serial. Dashboard tile, Hardware page button "Monitors (Model and Serial)", diagnostics report and device report.
- Serial number: robust lookup (BIOS, system product, chassis, motherboard, WMI, wmic, registry). OEM placeholders ("To be filled by O.E.M.", "Default string", zeros ...) are ignored. Custom builds show the motherboard serial; hardware with no serial says so plainly and shows the machine ID. Dashboard, diagnostics report and Hardware page.
- Language button (EN | عربي) in the window header.
- docs/CODE-SIGNING.md (prepared only).
- Settings page rebuilt in simple groups: Language and start page, Behavior (safe-mode status), Defaults and cleanup, Updates, Backup (open data/logs folder, export/import settings, restore defaults).
- Founder credit (Eng. Yousef Ahmed) is fixed: watermark and card on Settings, credit line under the menu. Restore Defaults keeps safe mode.
- Branding is locked: name, logo and founder credit cannot be changed from the program or by files. Startup integrity check (seal) refuses to run a modified copy. Admin & Access, owner password and profiles removed. docs/ADMIN-GUIDE.md section 7.
- Update modes in Settings: Notify only (default), Automatic, Manual (Update Online button), Disabled. Online address (https only) with the same SHA256 check. docs/ONLINE-UPDATES.md.

## 10.0 (2026-11-30)
- Update download is verified with SHA256 (`.sha256` written by Publish-Update.ps1).
- Safe mode (Settings checkbox or `safe-mode.flag`).
- Sidebar: ADVANCED (ADMIN) group, menu search (Ctrl+K), Favorite Fixes on the Dashboard.
- Copy Ticket Text, Export Settings, Check Update Folder Security; custom commands always preview and are logged.
- Each action now exists once: removed Dashboard "Run System Diagnostics", Diagnostics "Reports Folder", Service Log "Device Health Report".
- Quick Fixes: removed "Printer is not printing" (use Printers > Restart Spooler / Clear Print Queue) and "Windows Update is stuck" (use Maintenance > Reset Windows Update); flush DNS step removed (use Network > Flush DNS Cache). Default favorites are now internet, dns, wifi, slowpc.
