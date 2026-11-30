# Admin guide / دليل المسؤول

Things only the administrator can do. The program cannot do them for you.
أشياء لا يقدر عليها إلا المسؤول، والبرنامج مش هيعملها لوحده.

---

## 1. Lock the update share / تأمين فولدر التحديثات

**Why / ليه:** the program installs the exe it finds in the update folder. Anyone who can write there can push their own program to every computer. The SHA256 check catches a damaged file or a swapped exe **only if the attacker cannot also change the `.sha256` file**, so the folder itself must be write-protected.
البرنامج بيثبت أي exe في فولدر التحديثات. أي حد يقدر يكتب هناك يقدر يوزع برنامجه على كل الأجهزة. فحص الهاش مش بيحمي لو المهاجم يقدر يغير ملف `.sha256` كمان، فلازم الفولدر نفسه يتقفل.

**Steps (on the file server) / الخطوات:**
1. Right-click the shared folder > Properties > Security > Advanced. / كليك يمين على الفولدر > Properties > Security > Advanced.
2. Disable inheritance (Convert to explicit permissions). / عطّل الوراثة.
3. Keep only: **Administrators and your IT admin account = Modify / Full control**; **Domain Users (or the staff group) = Read & execute**. Remove everyone else. / سيب فقط: المسؤولين = Modify، والموظفين = Read & execute.
4. Same on the **Share** tab > Advanced Sharing > Permissions: staff = Read. / نفس الحاجة في صلاحيات الـ Share: الموظفين = Read.
5. Test with a normal staff account: opening works, creating a file fails. / جرّب بحساب موظف عادي: القراءة تشتغل، والكتابة تفشل.

**Check it from the program:** Settings > "Check Update Folder Security" reads the folder permissions and the .sha256 file (read-only). Share-level permissions are separate.

**Publishing a new version / نشر نسخة جديدة:** build the exe, then run `build\Publish-Update.ps1 -Folder \\server\IT\HelpDeskPro -Notes "..."`. It now also writes `IT-HelpDeskPro.exe.sha256` next to the exe. Clients refuse an update with no valid hash file.
بعد بناء الـ exe شغّل `Publish-Update.ps1`، وهو دلوقتي بيكتب ملف `.sha256` جنب الـ exe. النسخ القديمة من البرنامج (قبل هذا التعديل) مش بتفحص الهاش، فحدّثها مرة واحدة يدوياً.

## 2. Protect the Data folder / حماية فولدر Data

**Why / ليه:** `Data\CustomCommands.json` holds PowerShell code that runs as administrator. If a normal user can edit it, they can run code as admin.
ملف الأوامر المخصصة فيه كود بيشتغل بصلاحيات مسؤول. لو أي مستخدم يقدر يعدله يقدر ينفذ كود كمسؤول.

**Steps:**
1. Keep the program and its `Data` folder in a folder normal users cannot write to (for example `C:\Program Files\ITHelpDeskPro` or an admin-only folder), **or** use the default mode where data lives in each user's `%LOCALAPPDATA%\ITHelpDeskPro` (then it is only that user's own data).
   الأفضل برنامج وData في فولدر المستخدم العادي مش بيكتب فيه.
2. For a shared/portable folder: Properties > Security > Advanced > disable inheritance; **Administrators / IT = Full control**; **staff = Read & execute** only.
3. Do not give staff Modify on the folder that contains the exe.

## 3. Safe mode for junior staff / الوضع الآمن للموظفين الجدد

Safe mode hides the whole **ADVANCED (ADMIN)** group: **Windows Tweaks, Windows Optimizer and Custom Commands**.
- Easy way: Settings > tick "Safe mode" > Save. A junior can untick it.
- Locked way: create an empty file named `safe-mode.flag` next to the exe. The checkbox then cannot be turned off from the program. To leave safe mode, delete the file (needs write access to the folder, so combine with step 2).
  طريقة القفل: اعمل ملف فاضي اسمه `safe-mode.flag` جنب الـ exe.

Safe mode hides pages. It is not a security wall: the program still runs as administrator and the other pages (Quick Fixes, Network, Accounts & AD...) can still change things.

## 4. Rebuild after updating the source / بعد تعديل الكود

1. `python build/bundle.py` (needs Python + Pillow) to regenerate `build/IT-HelpDeskPro-Single.ps1`. / ولّد ملف الـ Single من جديد.
2. `build/Build-Exe.ps1` on Windows. / ابني الـ exe على ويندوز.
3. `build/Sign-Exe.ps1` (optional). / وقّع الـ exe (اختياري).
4. `build/Publish-Update.ps1 -Folder <share>`.
5. Run `pwsh -NoProfile -File tests/Check-Static.ps1` (PowerShell 7) for the automatic checks.

## 5. Optional: test on other Windows editions / اختياري: اختبار على إصدارات تانية

You already use it daily on a real PC. If you want more coverage, use a free VM (Hyper-V or VirtualBox) and check on one Windows 10 and one Windows 11 (Home and Pro if you have them): the program starts, the language switch works, safe mode hides the 3 pages, Check for Updates installs a test update, and the Settings > Save works.
أنت بتستخدمه يومياً على جهاز حقيقي، فده اختياري: جرّب على VM ويندوز 10 وواحد 11 (Home وPro): يفتح، تغيير اللغة، الوضع الآمن، التحديث التجريبي، حفظ الإعدادات.

## 6. Make custom commands permanent / تثبيت الأوامر المخصصة

Commands you add are saved in `Data\Config\CustomCommands.json`. An exe cannot rewrite itself, so to keep a command on every PC, move it into the **built-in set**:
1. Custom Commands page > **Export as Built-in Set**. It writes `BuiltinCommands.json` with every command shown in the list.
2. Save that file as `Core\BuiltinCommands.json` in the source, run `python build/bundle.py`, then `build/Build-Exe.ps1`. The commands are now inside the exe on every PC (shown under Windows Tweaks, same preview and audit log, hidden in safe mode).
3. Without a rebuild: copy `BuiltinCommands.json` next to the exe on a PC and restart the program.

Limits: delete in the program only hides a built-in on that PC (list kept in `Data\Config\DeletedBuiltins.json`); to remove it everywhere, export again and rebuild. A command added after the last build exists only in that PC's Data folder (mirrored in `%LOCALAPPDATA%\ITHelpDeskPro`, restored if Data is missing on the same PC) until you export again.

## 7. Admin & Access (owner only) / الإدارة والصلاحيات

- Menu: **OWNER > Admin & Access** (or **Ctrl+Shift+A** from anywhere, even when a profile hides the menu button).
- First use: you choose the owner password in a dialog (8+ characters). Only a salted hash is stored, in `Data\Config\Access.json`. It cannot be recovered; if lost, delete that file and set a new one.
- Profiles: Professional (everything, cannot be edited), Work (hides Tweaks, Optimizer, Custom Commands), Beginner (Quick Fixes, Service Log, Network, Printers, Reports). Create your own: tick pages, "Save as New Profile". "Use Selected Profile" sets the one the program starts with. Safe mode still hides its pages on top of the profile.
- Giving the program to others: Export Policy for Build > save as `Core\AccessPolicy.json` > `python build/bundle.py` > `build/Build-Exe.ps1`. The exe carries your hash and profiles; others cannot set a different owner password. Give only the exe, not the source folder.
- Limits: this is a convenience lock. A person with Administrator rights on the PC can edit or delete files in `Data`, change `Settings.json`, or run the source. A local `Access.json` with a different owner is ignored when the exe carries yours, but a copy that reuses your hash can change the profile on that PC. Keep AccessPolicy.json private (it holds the hash); use a long password.
- Language: the **EN | عربي** button in the window header switches language for any user.
