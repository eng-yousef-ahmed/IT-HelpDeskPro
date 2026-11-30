IT Help Desk Pro v10.0 - Portable (no installation)

1. Copy the whole folder anywhere (USB drive, network share, Desktop).
2. Double-click Start-ITHelpDeskPro.cmd  -> accept the UAC prompt (Administrator).
3. All data (logs, reports, settings) is stored in the "Data" folder next to the program
   because portable.flag exists. Delete portable.flag to use %LOCALAPPDATA% instead.
4. Put your logo in Assets\Logo.png (recommended under 1 MB).

Requirements: Windows 10/11, built-in Windows PowerShell 5.1. Nothing to install.
Keep the folders together: Core\, UI\, Assets\ (Core holds Storage, SafeMode, NavTools, AdminTools).

Main areas: Dashboard, System Diagnostics, Quick Fixes, Service Log (+ device report), Remote Computers,
Network Tools, Network Scanner, Printer Management, Hardware & Drivers, Users & Domain, Cleanup & Repair,
Security & Firewall, Install Programs, Reports & Logs, Settings; ADVANCED (ADMIN): Windows Tweaks, Windows Optimizer, Custom Commands.
Tip: Ctrl+K searches the menu.

Custom Commands: any PowerShell code you save is kept in Data\Config\CustomCommands.json and also appears as a
button in Windows Tweaks. A button runs the code in a hidden PowerShell with the same rights as the program
(Administrator when the program was started as Administrator). Nothing is filtered or blocked.
