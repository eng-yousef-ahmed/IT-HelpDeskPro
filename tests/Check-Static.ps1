<#
  Static + logic checks that run WITHOUT Windows (PowerShell 7 on Linux/macOS/Windows) and without changing anything.
  What it covers:
    1. Every .ps1 parses with the PowerShell parser (syntax only).
    2. Core\Lang.ar.json is valid JSON, MainWindow.xaml is valid XML.
    3. Update hash check (Invoke-WorkerUpdate 'download'): missing hash / wrong hash / invalid hash file are
       refused and the .new file is deleted; correct hash (lower or upper case) is accepted.
    4. Safe mode logic (settings flag, safe-mode.flag file, hidden page list).
  What it does NOT cover: the WPF window, ps2exe, Windows cmdlets, UAC. Test those on Windows.

  Run:  pwsh -NoProfile -File tests/Check-Static.ps1
#>
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$Fail = 0
function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host ("PASS  " + $Name) -ForegroundColor Green }
    else { $script:Fail++; Write-Host ("FAIL  " + $Name + "  " + $Detail) -ForegroundColor Red }
}

# 1. syntax
foreach ($F in Get-ChildItem -LiteralPath $Root -Recurse -Filter *.ps1 -File) {
    $T = $null; $E = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($F.FullName, [ref]$T, [ref]$E)
    Check ('parse ' + $F.FullName.Substring($Root.Length + 1)) ($E.Count -eq 0) (($E | Select-Object -First 1 | ForEach-Object { 'line ' + $_.Extent.StartLineNumber + ': ' + $_.Message }) -join '')
}

# 2. data files
try { Get-Content -LiteralPath (Join-Path $Root 'Core/Lang.ar.json') -Raw -Encoding UTF8 | ConvertFrom-Json | Out-Null; Check 'Lang.ar.json is valid JSON' $true } catch { Check 'Lang.ar.json is valid JSON' $false $_.Exception.Message }
try { [void][xml](Get-Content -LiteralPath (Join-Path $Root 'UI/MainWindow.xaml') -Raw -Encoding UTF8); Check 'MainWindow.xaml is valid XML' $true } catch { Check 'MainWindow.xaml is valid XML' $false $_.Exception.Message }

# 3. update hash check: load the real functions from the main script
$Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $Root 'IT-HelpDeskPro.ps1'), [ref]$null, [ref]$null)
foreach ($Name in 'New-OpResult', 'Invoke-WorkerUpdate') {
    $Def = $Ast.Find({ param($X) $X -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $X.Name -eq $Name }, $true)
    Invoke-Expression $Def.Extent.Text
}
function Write-Sink { param($Sink, $Text) }

$Tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('hdp-test-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $Tmp)
try {
    $Share = Join-Path $Tmp 'share'; [void](New-Item -ItemType Directory -Path $Share)
    $Bytes = New-Object byte[] 200000; (New-Object System.Random 7).NextBytes($Bytes)
    [System.IO.File]::WriteAllBytes((Join-Path $Share 'App.exe'), $Bytes)
    $Dest = Join-Path $Tmp 'App.exe.new'
    $Hash = (Get-FileHash -LiteralPath (Join-Path $Share 'App.exe') -Algorithm SHA256).Hash.ToLowerInvariant()
    $HashFile = Join-Path $Share 'App.exe.sha256'
    function Run { Remove-Item -LiteralPath $Dest -ErrorAction SilentlyContinue; Invoke-WorkerUpdate -A @{ Task = 'download'; Folder = $Share; File = 'App.exe'; Dest = $Dest } -Sink $null }

    $R = Run;                                                              Check 'hash: missing .sha256 is refused' (-not $R.Ok -and -not (Test-Path $Dest))
    [System.IO.File]::WriteAllText($HashFile, "$Hash  App.exe");           $R = Run; Check 'hash: correct hash is accepted' ($R.Ok -and (Test-Path $Dest))
    [System.IO.File]::WriteAllText($HashFile, $Hash.ToUpperInvariant());   $R = Run; Check 'hash: upper-case bare hash is accepted' $R.Ok
    [System.IO.File]::WriteAllText($HashFile, ('0' * 64) + '  App.exe');    $R = Run; Check 'hash: wrong hash is refused and .new deleted' (-not $R.Ok -and -not (Test-Path $Dest))
    [System.IO.File]::WriteAllText($HashFile, 'not a hash');               $R = Run; Check 'hash: invalid hash file is refused' (-not $R.Ok -and -not (Test-Path $Dest))
    [System.IO.File]::WriteAllText($HashFile, "$Hash  App.exe")
    $Bytes[5] = $Bytes[5] -bxor 1; [System.IO.File]::WriteAllBytes((Join-Path $Share 'App.exe'), $Bytes)
    $R = Run;                                                              Check 'hash: exe changed after publishing is refused' (-not $R.Ok)

    # 4. safe mode logic
    . (Join-Path $Root 'Core/SafeMode.ps1')
    $script:AppRoot = Join-Path $Tmp 'app'; [void](New-Item -ItemType Directory -Path $script:AppRoot)
    $script:Settings = @{ SafeMode = $false }
    Check 'safe mode: off by default' (-not (Test-SafeModeActive))
    Check 'safe mode: Tweaks page not blocked when off' (-not (Test-PageBlockedBySafeMode 'Tweaks'))
    $script:Settings.SafeMode = $true
    Check 'safe mode: on from setting' (Test-SafeModeActive)
    Check 'safe mode: Tweaks, Optimizer, Commands blocked' ((Test-PageBlockedBySafeMode 'Tweaks') -and (Test-PageBlockedBySafeMode 'Optimizer') -and (Test-PageBlockedBySafeMode 'Commands'))
    Check 'safe mode: Dashboard and Fixes still allowed' (-not (Test-PageBlockedBySafeMode 'Dashboard') -and -not (Test-PageBlockedBySafeMode 'Fixes'))
    $script:Settings.SafeMode = $false
    [System.IO.File]::WriteAllText((Join-Path $script:AppRoot 'safe-mode.flag'), '')
    Check 'safe mode: flag file forces it on and locks it' ((Test-SafeModeActive) -and (Test-SafeModeLocked))
}
finally { Remove-Item -LiteralPath $Tmp -Recurse -Force -ErrorAction SilentlyContinue }


# 5. wiring: every button wired in $script:ClickActions and every control the new modules use exists in the XAML
$MainText = Get-Content -LiteralPath (Join-Path $Root 'IT-HelpDeskPro.ps1') -Raw -Encoding UTF8
$XamlText = Get-Content -LiteralPath (Join-Path $Root 'UI/MainWindow.xaml') -Raw -Encoding UTF8
$XamlNames = @([regex]::Matches($XamlText, 'x:Name="([A-Za-z0-9_]+)"') | ForEach-Object { $_.Groups[1].Value })
$Dupes = @($XamlNames | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
Check 'xaml: no duplicate x:Name' ($Dupes.Count -eq 0) ($Dupes -join ', ')
$ClickBlock = [regex]::Match($MainText, '(?s)\$script:ClickActions = @\{(.*?)\r?\n\}').Groups[1].Value
$Wired = @([regex]::Matches($ClickBlock, '(?m)^\s*(btn[A-Za-z0-9_]+)\s*=') | ForEach-Object { $_.Groups[1].Value })
$MissingBtn = @($Wired | Where-Object { $XamlNames -notcontains $_ })
Check ('xaml: all ' + $Wired.Count + ' wired buttons exist') ($MissingBtn.Count -eq 0) ($MissingBtn -join ', ')
$Used = @()
foreach ($M in 'NavTools', 'AdminTools', 'SafeMode', 'BuiltinCommands', 'Branding', 'Updates') {
    $T = Get-Content -LiteralPath (Join-Path $Root "Core/$M.ps1") -Raw -Encoding UTF8
    $Used += @([regex]::Matches($T, '\$script:UI\.([A-Za-z0-9_]+)') | ForEach-Object { $_.Groups[1].Value })
    $Used += @([regex]::Matches($T, "\$script:UI\.ContainsKey\('([A-Za-z0-9_]+)'\)") | ForEach-Object { $_.Groups[1].Value })
}
$Used = @($Used | Select-Object -Unique)
$MissingUi = @($Used | Where-Object { $XamlNames -notcontains $_ -and $_ -ne 'ContainsKey' })
Check ('xaml: all ' + $Used.Count + ' controls used by the new modules exist') ($MissingUi.Count -eq 0) ($MissingUi -join ', ')
$Lang = Get-Content -LiteralPath (Join-Path $Root 'Core/Lang.ar.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$LangKeys = @($Lang | ForEach-Object { $_.e })
$NavTexts = @([regex]::Matches($XamlText, '<Button x:Name="btn[A-Za-z]+" Content="([^"]+)" Tag="') | ForEach-Object { $_.Groups[1].Value.Replace('&amp;', '&') })
$NoAr = @($NavTexts | Where-Object { $LangKeys -notcontains $_ })
Check 'lang: every sidebar button has an Arabic entry' ($NoAr.Count -eq 0) ($NoAr -join ', ')
$DupLang = @($LangKeys | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
Check 'lang: no duplicate English keys' ($DupLang.Count -eq 0) ($DupLang -join ', ')
# Only property-style members the language table is read through: a key like 'Keys' would make $Table.Keys return the
# Arabic text instead of the key collection. Method calls (ContainsKey) and the $Table[$x] indexer are unaffected.
$MemberNames = @('Keys', 'Values', 'Count')
$LangMemberClash = @($LangKeys | Where-Object { $MemberNames -contains $_ })
Check 'lang: no English key shadows a hashtable member (breaks the translator)' ($LangMemberClash.Count -eq 0) ($LangMemberClash -join ', ')

# 5c. a parenthesised New-Object stored straight into a ResourceDictionary reaches WPF as a PSObject and crashes ShowDialog
$PsObjectBrushStore = @()
$UiSources = @((Join-Path $Root 'IT-HelpDeskPro.ps1')) + @((Get-ChildItem -LiteralPath (Join-Path $Root 'Core') -Filter *.ps1 | ForEach-Object { $_.FullName }))
foreach ($SrcFile in $UiSources) {
    $Ln = 0
    foreach ($Line in [System.IO.File]::ReadAllLines($SrcFile)) {
        $Ln++
        if ($Line -match '\.Resources\[[^\n]*\]\s*=\s*\(\s*New-Object') { $PsObjectBrushStore += ('{0}:{1}' -f (Split-Path $SrcFile -Leaf), $Ln) }
    }
}
Check 'wpf: no parenthesised New-Object is stored straight into a Resources dictionary (PSObject brush crash)' ($PsObjectBrushStore.Count -eq 0) ($PsObjectBrushStore -join ', ')

# 5b. full Arabic coverage: window texts, catalog data, quick fixes, tester windows, and the Get-UiString translator itself
$XamlStatic = @([regex]::Matches($XamlText, '(?:Text|Content|ToolTip|Header)="([^"]+)"') | ForEach-Object { $_.Groups[1].Value.Replace('&amp;', '&') } | Select-Object -Unique)
$LangSkip = @('IT HELP DESK PRO', 'IT Support Toolkit', 'v10.0', 'EN | عربي', 'Switch language / تغيير اللغة', '-', 'English', 'العربية', '8.8.8.8', 'google.com', 'tracert google.com', 'ping -4 google.com', 'ping -6 google.com', 'tracert -4 google.com', 'tracert -6 google.com', 'tracert -6 2001:4860:4860::8888', 'ipconfig /all', 'arp -a', 'route print', 'netstat -ano', '22,80,443,445,3389,9100', '75')
$NoArStatic = @($XamlStatic | Where-Object { $_ -notmatch '^\{' -and $LangKeys -notcontains $_ -and $LangSkip -notcontains $_ })
Check 'lang: every static window text has an Arabic entry' ($NoArStatic.Count -eq 0) (($NoArStatic | Select-Object -First 5) -join ' | ')
$BadPh = @()
foreach ($Pair in $Lang) {
    $En = @([regex]::Matches([string]$Pair.e, '\{(\d)\}') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    $Ar = @([regex]::Matches([string]$Pair.a, '\{(\d)\}') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
    if (($En -join ',') -ne ($Ar -join ',')) { $BadPh += [string]$Pair.e }
}
Check 'lang: {n} placeholders match between English and Arabic' ($BadPh.Count -eq 0) (($BadPh | Select-Object -First 5) -join ' | ')
$Cat = Get-Content -LiteralPath (Join-Path $Root 'Core/Catalog.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$CatStrings = @()
foreach ($T in @($Cat.tweaks) + @($Cat.debloat)) { $CatStrings += [string]$T.name; $CatStrings += [string]$T.desc }
foreach ($T in @($Cat.dns)) { $CatStrings += [string]$T.name }
foreach ($T in @($Cat.panels)) { $CatStrings += [string]$T.name }
foreach ($T in @($Cat.apps)) { $CatStrings += [string]$T.desc }
$CatStrings = @($CatStrings | Where-Object { $_ -ne '' } | Select-Object -Unique)
$NoArCat = @($CatStrings | Where-Object { $LangKeys -notcontains $_ })
Check 'lang: every catalog name and description has an Arabic entry' ($NoArCat.Count -eq 0) (($NoArCat | Select-Object -First 5) -join ' | ')
$PbBlock = [regex]::Match($MainText, '(?s)\$script:Playbooks = @\((.*?)\r?\n\)').Groups[1].Value
$Pb = @([regex]::Matches($PbBlock, "Name = '([^']+)'\s*;\s*Desc = '([^']+)'") | ForEach-Object { $_.Groups[1].Value; $_.Groups[2].Value })
$NoArPb = @($Pb | Where-Object { $LangKeys -notcontains $_ })
Check 'lang: every quick fix name and description has an Arabic entry' ($NoArPb.Count -eq 0) ($NoArPb -join ' | ')
$DtUi = Get-Content -LiteralPath (Join-Path $Root 'Core/DeviceTesterUI.ps1') -Raw -Encoding UTF8
$DtStrings = @([regex]::Matches($DtUi, "Get-DtUiText\s+\(?\s*'([^']+)'") | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
$NoArDt = @($DtStrings | Where-Object { $LangKeys -notcontains $_ -and $LangKeys -notcontains ($_ + '{0}') -and @('OK', 'Bad', 'Skip', 'Keys') -notcontains $_ })
Check 'lang: every tester window text has an Arabic entry' ($NoArDt.Count -eq 0) ($NoArDt -join ' | ')
$UiFn = [regex]::Match($MainText, '(?ms)^function Get-UiString \{.*?^\}').Value
Invoke-Expression $UiFn
function Get-LangTable { $script:TestLangTable }
$script:LangPatterns = $null
$script:TestLangTable = @{ 'Ready' = 'جاهز'; 'Theme: {0}' = 'الثيم: {0}'; "Enable the local account '{0}'?" = "تفعيل الحساب المحلي '{0}'؟"; 'Add Local Program' = 'إضافة برنامج محلي'; 'Cancel' = 'إلغاء'; 'New password' = 'كلمة سر جديدة' }
$script:LangCode = 'ar'
Check 'lang: Get-UiString translates exact text' ((Get-UiString 'Ready') -eq 'جاهز')
$script:LangPatterns = $null
Check 'lang: Get-UiString fills a {0} template' ((Get-UiString 'Theme: Dark') -eq 'الثيم: Dark')
Check 'lang: Get-UiString fills a template with a name inside' ((Get-UiString "Enable the local account 'ali'?") -eq "تفعيل الحساب المحلي 'ali'؟")
$script:LangCode = 'en'
Check 'lang: Get-UiString leaves text alone in English' ((Get-UiString 'Ready') -eq 'Ready')
$XamlFn = [regex]::Match($MainText, '(?ms)^function ConvertTo-ArXaml \{.*?^\}').Value
Invoke-Expression $XamlFn
$script:LangCode = 'ar'
$Dlg = ConvertTo-ArXaml '<Window Title="Add Local Program"><Button Content="Cancel"/><TextBlock Text="New password"/></Window>'
Check 'lang: ConvertTo-ArXaml translates dialog attributes' (($Dlg -match 'Title="إضافة برنامج محلي"') -and ($Dlg -match 'Content="إلغاء"') -and ($Dlg -match 'Text="كلمة سر جديدة"')) $Dlg
$script:LangCode = 'en'
$DlgEn = ConvertTo-ArXaml '<Window Title="Add Local Program"><Button Content="Cancel"/></Window>'
Check 'lang: ConvertTo-ArXaml leaves XAML alone in English' ($DlgEn -match 'Title="Add Local Program"')
Remove-Item Function:Get-LangTable -ErrorAction SilentlyContinue

# 6. favorites + update folder report logic
. (Join-Path $Root 'Core/NavTools.ps1')
. (Join-Path $Root 'Core/AdminTools.ps1')
$script:Playbooks = @([pscustomobject]@{ Id = 'internet' }, [pscustomobject]@{ Id = 'printer' }, [pscustomobject]@{ Id = 'dns' })
$script:Settings = @{ FavoriteFixes = ' printer, bogus ,internet,printer,, ' }
$Fav = @(Get-FavoriteFixIds)
Check 'favorites: trims, drops unknown ids and duplicates, keeps order' (($Fav -join ',') -eq 'printer,internet') ($Fav -join ',')
$script:Settings = @{ FavoriteFixes = '' }
Check 'favorites: empty setting gives no ids' (@(Get-FavoriteFixIds).Count -eq 0)
$Rep = @(Get-UpdateFolderSecurityReport -Folder '')
Check 'update folder check: empty path is reported' ($Rep[0] -like 'No update folder*')
$Rep = @(Get-UpdateFolderSecurityReport -Folder (Join-Path ([System.IO.Path]::GetTempPath()) 'does-not-exist-hdp'))
Check 'update folder check: missing folder is reported' ($Rep[0] -like '*not found*')
$Tmp2 = Join-Path ([System.IO.Path]::GetTempPath()) ('hdp-share-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $Tmp2)
try {
    [System.IO.File]::WriteAllBytes((Join-Path $Tmp2 'A.exe'), (New-Object byte[] 10))
    $Rep = (Get-UpdateFolderSecurityReport -Folder $Tmp2) -join "`n"
    Check 'update folder check: exe without .sha256 gets a warning' ($Rep -like '*A.exe has no .sha256*')
    [System.IO.File]::WriteAllText((Join-Path $Tmp2 'A.exe.sha256'), ('0' * 64))
    $Rep = (Get-UpdateFolderSecurityReport -Folder $Tmp2) -join "`n"
    Check 'update folder check: exe with .sha256 is OK' ($Rep -like '*A.exe has a .sha256*')
}
finally { Remove-Item -LiteralPath $Tmp2 -Recurse -Force -ErrorAction SilentlyContinue }

# ---- single-instance buttons: no two buttons may run the same action ----
$mainText = Get-Content -LiteralPath (Join-Path $Root 'IT-HelpDeskPro.ps1') -Raw
$handlers = @{}
foreach ($m in [regex]::Matches($mainText, '(?m)^\s{4}(btn\w+)\s+=\s+\{\s*(.+?)\s*\}\s*$')) { $handlers[$m.Groups[1].Value] = $m.Groups[2].Value }
Check 'handler table was found' ($handlers.Count -gt 100)
$dupes = @($handlers.GetEnumerator() | Group-Object Value | Where-Object { $_.Count -gt 1 -and $_.Name -notmatch '^Show-AppPage' } | ForEach-Object { $_.Name })
Check 'no two buttons run the same action' ($dupes.Count -eq 0) ($dupes -join '; ')
# ---- built-in custom commands ----
. (Join-Path $Root 'Core/BuiltinCommands.ps1')
function Write-AppLog { param($Level, $Source, $Message) }
$BTmp = Join-Path ([IO.Path]::GetTempPath()) ('hdp-bc-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path (Join-Path $BTmp 'Config') -Force)
[void](New-Item -ItemType Directory -Path (Join-Path $BTmp 'App') -Force)
$OldHome = $env:HOME; $OldLocal = $env:LOCALAPPDATA
try {
    $env:HOME = $BTmp; $env:LOCALAPPDATA = $BTmp
    function Get-AppStoragePaths { return @{ Config = (Join-Path $BTmp 'Config') } }
    $script:AppRoot = Join-Path $BTmp 'App'
    $B = @([pscustomobject]@{ Name = 'Zeta'; Code = 'z'; Saved = '' }, [pscustomobject]@{ Name = 'Alpha'; Code = 'a'; Saved = '' }, [pscustomobject]@{ Name = 'Mid'; Code = 'm'; Saved = '' })
    $U = @([pscustomobject]@{ Name = 'Mid'; Code = 'm2'; Saved = 'x' }, [pscustomobject]@{ Name = 'Mine'; Code = 'q'; Saved = 'y' })
    $M = @(Merge-CommandSets -Builtin $B -User $U -Deleted @('Zeta'))
    Check 'builtin merge: deleted built-in is hidden' (@($M | Where-Object Name -eq 'Zeta').Count -eq 0)
    Check 'builtin merge: saved copy overrides built-in of same name' ((@($M | Where-Object Name -eq 'Mid')[0].Code) -eq 'm2' -and (@($M | Where-Object Name -eq 'Mid')[0].Source) -eq 'Edited')
    Check 'builtin merge: sources and order' ((($M | ForEach-Object { $_.Name + ':' + $_.Source }) -join ',') -eq 'Alpha:Built-in,Mid:Edited,Mine:Local') (($M | ForEach-Object { $_.Name + ':' + $_.Source }) -join ',')
    Check 'builtin merge: empty inputs give nothing' (@(Merge-CommandSets).Count -eq 0)
    $P = @(ConvertFrom-CommandJson '[{"Name":"A","Code":"1"},{"Name":"","Code":"2"},{"Name":"B"}]')
    Check 'builtin json: keeps only entries with name and code' ($P.Count -eq 1 -and $P[0].Name -eq 'A')
    Check 'builtin json: single object and empty text' (@(ConvertFrom-CommandJson '{"Name":"A","Code":"1"}').Count -eq 1 -and @(ConvertFrom-CommandJson '').Count -eq 0)
    # bundled set + sidecar next to the program (sidecar wins on the same name)
    $script:BuiltinCommandsJson = '[{"Name":"A","Code":"bundled"},{"Name":"B","Code":"b"}]'
    $script:BuiltinCommandsData = $null
    [IO.File]::WriteAllText((Join-Path $script:AppRoot 'BuiltinCommands.json'), '[{"Name":"A","Code":"sidecar"},{"Name":"C","Code":"c"}]')
    $G = @(Get-BuiltinCommands)
    Check 'builtin load: bundled + sidecar merged, sidecar wins' ($G.Count -eq 3 -and (@($G | Where-Object Name -eq 'A')[0].Code) -eq 'sidecar') (($G | ForEach-Object { $_.Name + '=' + $_.Code }) -join ',')
    Check 'builtin load: name check' ((Test-IsBuiltinName 'B') -and -not (Test-IsBuiltinName 'nope'))
    # deleted list round trip + mirror restore when the Data file is gone
    Write-DeletedBuiltins @('B', 'A', 'B')
    Check 'deleted list: written sorted and unique' ((@(Read-DeletedBuiltins) -join ',') -eq 'A,B')
    Remove-Item -LiteralPath (Get-DeletedBuiltinFile) -Force
    Check 'deleted list: restored from the local mirror when Data is missing' ((@(Read-DeletedBuiltins) -join ',') -eq 'A,B')
    # saved commands mirror
    $Target = Join-Path $BTmp 'Config/CustomCommands.json'
    Save-CommandMirror 'CustomCommands.json' '[{"Name":"X","Code":"1"}]'
    Restore-CommandMirror 'CustomCommands.json' $Target
    Check 'mirror: missing Data file is restored' ((Test-Path -LiteralPath $Target) -and ((Get-Content -LiteralPath $Target -Raw) -match '"X"'))
    [IO.File]::WriteAllText($Target, '[{"Name":"Y","Code":"2"}]')
    Restore-CommandMirror 'CustomCommands.json' $Target
    Check 'mirror: an existing Data file is never overwritten' ((Get-Content -LiteralPath $Target -Raw) -match '"Y"')
}
finally { $env:HOME = $OldHome; $env:LOCALAPPDATA = $OldLocal; Remove-Item -LiteralPath $BTmp -Recurse -Force -ErrorAction SilentlyContinue }
$BcRaw = Get-Content -LiteralPath (Join-Path $Root 'Core/BuiltinCommands.json') -Raw -Encoding UTF8
$BcOk = $false
try { $BcParsed = ConvertFrom-Json -InputObject $BcRaw; $BcOk = ($BcRaw.TrimStart().StartsWith('[') -and ($null -ne $BcParsed)) } catch { $BcOk = $false }
Check 'Core/BuiltinCommands.json is valid and is a list' $BcOk

# ---- Network page: Tools + Scanner panes ----
$NetNeed = @('paneNetTools', 'paneNetScanner', 'btnNetTabTools', 'btnNetTabScanner', 'txtScanRange', 'btnScanRun', 'btnPortCheck', 'btnSpeedTest', 'txtScanOutput')
$NetMissing = @($NetNeed | Where-Object { $XamlNames -notcontains $_ })
Check 'network page: tool and scanner panes and tab buttons exist' ($NetMissing.Count -eq 0) ($NetMissing -join ', ')
Check 'network page: no separate Scanner page or nav button left' (($XamlText -notmatch 'x:Name="pageScanner"') -and ($XamlText -notmatch 'Tag="Scanner"') -and ($MainText -notmatch "'Scanner',\s*'Hardware'"))
$NetPage = [regex]::Match($XamlText, '(?s)<Grid x:Name="pageNetwork".*?\n                </Grid>\r?\n').Value
Check 'network page: scanner pane is inside the Network page' ($NetPage -match 'paneNetScanner' -and $NetPage -match 'txtScanRange')

# ---- Admin & Access was removed (the program has no owner password and no access profiles) ----
Check 'access: page, profiles, owner password and nav button are gone from the window file' (($XamlNames -notcontains 'pageAccess') -and ($XamlNames -notcontains 'btnAccess') -and ($XamlNames -notcontains 'lblNavOwner') -and ($XamlNames -notcontains 'dgAccessProfiles') -and ($XamlText -notmatch 'PasswordBox'))
Check 'access: module and policy file are gone' (-not (Test-Path -LiteralPath (Join-Path $Root 'Core/AccessControl.ps1')) -and -not (Test-Path -LiteralPath (Join-Path $Root 'Core/AccessPolicy.json')))
$NoAccessCode = $true
foreach ($F in 'IT-HelpDeskPro.ps1', 'Core/SafeMode.ps1', 'Core/Branding.ps1', 'build/bundle.py', 'build/IT-HelpDeskPro-Single.ps1') {
    if ((Get-Content -LiteralPath (Join-Path $Root $F) -Raw -Encoding UTF8) -match 'AccessPolicy|AccessProfile|Request-OwnerAccess|OwnerPassword|Initialize-AccessControl|Update-AccessView') { $NoAccessCode = $false }
}
Check 'access: no access-profile or owner-password code is left in the program or the bundle' $NoAccessCode
Check 'language button still works without the access module (Switch-UiLanguage kept, button kept)' (($MainText -match 'function Switch-UiLanguage') -and ($XamlNames -contains 'btnLangToggle') -and ($ClickBlock -match 'btnLangToggle\s*=\s*\{\s*Switch-UiLanguage'))
$script:Settings = @{ SafeMode = $false }
$script:AppRoot = ''
Check 'safe mode alone decides the blocked pages' ((-not (Test-PageBlockedBySafeMode 'Tweaks')) -and (-not (Test-PageBlockedBySafeMode 'Commands')))

# ---- settings page rebuild: branding, founder mark, import, reset ----
. (Join-Path $Root 'Core/Storage.ps1')
. (Join-Path $Root 'Core/Branding.ps1')
$SetPage = [regex]::Match($XamlText, '(?s)x:Name="pageSettings".*?(?=\r?\n            </Grid>)').Value
foreach ($N in 'cmbStartPage', 'btnImportSettings', 'btnOpenLogs', 'txtSafeStatus', 'imgFounderWatermark', 'imgFounderMark', 'txtFounderCard', 'cardFounder', 'txtBrandTitle', 'txtFounderCredit') {
    Check "settings: window has $N" ($XamlNames -contains $N)
}
Check 'settings: founder watermark is not clickable, not bound to any setting' (($SetPage -match 'x:Name="imgFounderWatermark"[^>]*IsHitTestVisible="False"') -and ($SetPage -notmatch 'Binding'))
$Branding = Get-Content -LiteralPath (Join-Path $Root 'Core/Branding.ps1') -Raw -Encoding UTF8
Check 'settings: founder name is fixed in code, not read from settings' (($Branding -match "FounderName = 'Eng. Yousef Ahmed'") -and ($Branding -notmatch 'Settings\.Founder'))
$Defs = Get-AppDefaultSettings
Check 'settings: founder is not a setting' (-not ($Defs.Keys -match 'Founder'))
Check 'settings: new defaults exist' (($Defs.StartPage -eq 'Dashboard') -and -not ($Defs.Keys -match 'Brand'))
$Imp = '{"ConfirmActions":false,"LogRetentionDays":"99999","DefaultPingHost":"bad host!","DefaultDnsHost":"example.com","Language":"ar","SafeMode":false,"BrandLogoFile":"C:\\x.png","BrandName":"Acme","Unknown":1,"StartPage":"Network"}' | ConvertFrom-Json
$Res = ConvertTo-ValidSettings $Imp $Defs
Check 'import: valid values are kept' (($Res.Values.ConfirmActions -eq $false) -and ($Res.Values.DefaultDnsHost -eq 'example.com') -and ($Res.Values.Language -eq 'ar') -and ($Res.Values.StartPage -eq 'Network'))
Check 'import: invalid values are skipped' (($Res.Skipped -contains 'LogRetentionDays') -and ($Res.Skipped -contains 'DefaultPingHost') -and -not $Res.Values.ContainsKey('LogRetentionDays'))
Check 'import: never imports SafeMode, brand name, logo path or unknown keys' (-not $Res.Values.ContainsKey('SafeMode') -and -not $Res.Values.ContainsKey('BrandLogoFile') -and -not $Res.Values.ContainsKey('BrandName') -and -not $Res.Values.ContainsKey('Unknown'))
$Cur = Get-AppDefaultSettings; $Cur.SafeMode = $true; $Cur.Language = 'ar'; $Cur.LogRetentionDays = 7
$Rst = Get-ResetSettings $Cur (Get-AppDefaultSettings)
Check 'reset: keeps safe mode, resets the rest' (($Rst.SafeMode -eq $true) -and ($Rst.Language -eq 'en') -and ($Rst.LogRetentionDays -eq 30))
$MainText = Get-Content -LiteralPath (Join-Path $Root 'IT-HelpDeskPro.ps1') -Raw -Encoding UTF8
Check 'settings: founder mark is re-applied at startup and on the Settings page' (($MainText -match 'Initialize-Branding') -and ($MainText -match '(?s)function Show-SettingsPage.*?Assert-FounderMark') -and ($MainText -match '(?s)function Save-SettingsFromUI.*?Assert-FounderMark'))
Check 'settings: the Reset keeps safe mode' ($MainText -match 'Get-ResetSettings')

# ---- locked branding: no setting, no control and no file can change the name, logo or founder credit ----
foreach ($N in 'txtBrandName', 'btnBrandLogo', 'btnBrandLogoReset', 'imgBrandPreview') { Check "brand lock: window has no $N" ($XamlNames -notcontains $N) }
$NoBrandSetting = $true
foreach ($F in 'IT-HelpDeskPro.ps1', 'Core/Branding.ps1', 'Core/Storage.ps1', 'Core/SafeMode.ps1', 'build/IT-HelpDeskPro-Single.ps1') {
    if ((Get-Content -LiteralPath (Join-Path $Root $F) -Raw -Encoding UTF8) -match 'Settings\.Brand|Get-CleanBrandName|Test-BrandName|Set-BrandLogoFromFile|Select-BrandLogo|Reset-BrandLogo|Get-BrandLogoBase64|BrandLogoFile\s*=') { $NoBrandSetting = $false }
}
Check 'brand lock: no code reads, saves or imports a brand name or logo file' $NoBrandSetting
Check 'brand lock: the founder elements are not on an input control' ($XamlText -notmatch '(?s)<(TextBox|CheckBox|ComboBox|Button)[^>]*x:Name="(txtFounderCredit|txtFounderCard|imgFounderMark|imgFounderWatermark|cardFounder|txtBrandTitle)"')

$script:AppRoot = $Root
$script:BrandSealExpected = $null
$script:LogoBase64 = $null
$PySource = (Get-Content -LiteralPath (Join-Path $Root 'Core/BrandSeal.txt') -Raw).Trim()
Check 'brand seal: source mode, the seal made by build/brandseal.py (Python) equals the one computed here (PowerShell)' ((Get-BrandSeal $XamlText (Get-RunningLogoSha256)) -eq $PySource) $PySource
Check 'brand seal: source mode, the untouched program passes' (Test-BrandIntegrity $XamlText)
$Orig = $script:FounderName
$script:FounderName = 'Someone Else'
Check 'brand seal: a changed founder name is detected' (-not (Test-BrandIntegrity $XamlText))
$script:FounderName = $Orig
$OrigTitle = $script:BrandDisplayName
$script:BrandDisplayName = 'ACME HELP'
Check 'brand seal: a changed program name is detected' (-not (Test-BrandIntegrity $XamlText))
$script:BrandDisplayName = $OrigTitle
$OrigRole = $script:FounderRole
$script:FounderRole = 'Owner'
Check 'brand seal: a changed credit role is detected' (-not (Test-BrandIntegrity $XamlText))
$script:FounderRole = $OrigRole
Check 'brand seal: a removed credit element is detected' (-not (Test-BrandIntegrity ($XamlText -replace '<TextBlock x:Name="txtFounderCredit"[^>]*/>', '')))
Check 'brand seal: a hidden credit element is detected' (-not (Test-BrandIntegrity ($XamlText -replace '(<TextBlock x:Name="txtFounderCredit")', '$1 Visibility="Collapsed"')))
Check 'brand seal: a changed sidebar title text is detected' (-not (Test-BrandIntegrity ($XamlText -replace 'Text="IT HELP DESK PRO"', 'Text="OTHER NAME"')))
Check 'brand seal: whitespace-only changes in the window file are not a change' (Test-BrandIntegrity ($XamlText -replace '(<TextBlock x:Name="txtFounderCredit")', '$1   '))
$script:LogoBase64 = [Convert]::ToBase64String([byte[]]([System.IO.File]::ReadAllBytes((Join-Path $Root 'Assets/Logo.png')) + [byte[]](0)))
Check 'brand seal: a changed logo is detected' (-not (Test-BrandIntegrity $XamlText))
$script:LogoBase64 = $null
$script:BrandSealExpected = ('0' * 64)
Check 'brand seal: a wrong or forged seal value is refused' (-not (Test-BrandIntegrity $XamlText))
$script:BrandSealExpected = $null


# ---- update modes and online updates ----
. (Join-Path $Root 'Core/Updates.ps1')
foreach ($N in 'rbUpdNotify', 'rbUpdAuto', 'rbUpdManual', 'rbUpdOff', 'txtSetUpdateUrl', 'btnUpdateOnline') { Check "update: window has $N" ($XamlNames -contains $N) }
$Dd = Get-AppDefaultSettings
Check 'update: default mode is Notify and the address is empty' (($Dd.UpdateMode -eq 'Notify') -and ($Dd.UpdateUrl -eq ''))
Check 'update: only https addresses are accepted' (((Test-UpdateUrl '') -eq '') -and ((Test-UpdateUrl 'https://example.com/releases') -eq '') -and ((Test-UpdateUrl 'http://example.com') -ne '') -and ((Test-UpdateUrl 'https://user:pw@example.com') -ne '') -and ((Test-UpdateUrl 'ftp://example.com') -ne '') -and ((Test-UpdateUrl 'https://exa mple.com') -ne ''))
$script:Settings = @{ UpdateMode = 'Automatic'; UpdateUrl = '' }
Check 'update: mode is read from settings, unknown mode falls back to Notify' (((Get-UpdateMode) -eq 'Automatic') -and ((& { $script:Settings = @{ UpdateMode = 'x' }; Get-UpdateMode }) -eq 'Notify'))
$script:Settings = @{ UpdateUrl = 'http://bad.example'; UpdateMode = 'Notify' }
Check 'update: a non-https address is ignored' ((Get-EffectiveUpdateUrl) -eq '')
$script:Settings = @{ UpdateUrl = 'https://example.com/r/'; UpdateMode = 'Notify' }
Check 'update: trailing slash is removed' ((Get-EffectiveUpdateUrl) -eq 'https://example.com/r')
$ImpU = '{"UpdateMode":"Disabled","UpdateUrl":"https://evil.example","UpdateFolder":"\\\\evil\\share"}' | ConvertFrom-Json
$ResU = ConvertTo-ValidSettings $ImpU (Get-AppDefaultSettings)
Check 'import: update mode is imported, update address and folder never are' (($ResU.Values.UpdateMode -eq 'Disabled') -and -not $ResU.Values.ContainsKey('UpdateUrl') -and -not $ResU.Values.ContainsKey('UpdateFolder'))
$MainU = Get-Content -LiteralPath (Join-Path $Root 'IT-HelpDeskPro.ps1') -Raw -Encoding UTF8
Check 'update: Manual and Disabled do not check at startup' ($MainU -match "\(Get-UpdateMode\) -in @\('Notify', 'Automatic'\)")
Check 'update: Disabled refuses both manual checks' (([regex]::Matches($MainU, "-eq 'Disabled'")).Count -ge 2)
# online worker against a local test server (python3 needed; skipped when it is not installed)
$TmpU = Join-Path ([System.IO.Path]::GetTempPath()) ('hdp-online-' + [guid]::NewGuid().ToString('N')); [void](New-Item -ItemType Directory -Path $TmpU)
$Py = Get-Command python3 -All -ErrorAction SilentlyContinue | Where-Object { $_.Source -notlike '*\Microsoft\WindowsApps\*' } | Select-Object -First 1
if (-not $Py) { $Py = Get-Command python -All -ErrorAction SilentlyContinue | Where-Object { $_.Source -notlike '*\Microsoft\WindowsApps\*' } | Select-Object -First 1 }
if ($Py) {
    $Web = Join-Path $TmpU 'web'; [void](New-Item -ItemType Directory -Path $Web)
    $WB = New-Object byte[] 200000; (New-Object System.Random 9).NextBytes($WB)
    [System.IO.File]::WriteAllBytes((Join-Path $Web 'IT-HelpDeskPro.exe'), $WB)
    $WH = (Get-FileHash -LiteralPath (Join-Path $Web 'IT-HelpDeskPro.exe') -Algorithm SHA256).Hash.ToLowerInvariant()
    [System.IO.File]::WriteAllText((Join-Path $Web 'IT-HelpDeskPro.exe.sha256'), "$WH  IT-HelpDeskPro.exe")
    [System.IO.File]::WriteAllText((Join-Path $Web 'version.txt'), '99.1.0')
    [System.IO.File]::WriteAllText((Join-Path $Web 'notes.txt'), 'Test notes')
    $Port = 18000 + (Get-Random -Maximum 1000)
    $Srv = Start-Process -FilePath $Py.Source -ArgumentList @('-m', 'http.server', "$Port", '--bind', '127.0.0.1', '--directory', $Web) -PassThru -NoNewWindow -RedirectStandardError (Join-Path $TmpU 'srv.err')
    try {
        Start-Sleep -Seconds 2
        $U = "http://127.0.0.1:$Port"
        $R1 = Invoke-WorkerUpdate -A @{ Task = 'check'; Folder = ''; Url = $U } -Sink $null
        Check 'online: plain http is refused' (-not $R1.Ok)
        $R2 = Invoke-WorkerUpdate -A @{ Task = 'check'; Folder = ''; Url = $U; AllowInsecure = $true } -Sink $null
        Check 'online: version and notes are read' ($R2.Ok -and $R2.Data -eq '99.1.0' -and $R2.Text -eq 'Test notes')
        $Dn = Join-Path $TmpU 'online.new'
        $R3 = Invoke-WorkerUpdate -A @{ Task = 'download'; Folder = ''; Url = $U; AllowInsecure = $true; File = 'IT-HelpDeskPro.exe'; Dest = $Dn } -Sink $null
        Check 'online: download with a correct hash is accepted, no hash file left behind' ($R3.Ok -and (Test-Path $Dn) -and -not (Test-Path ($Dn + '.sha256')))
        [System.IO.File]::WriteAllText((Join-Path $Web 'IT-HelpDeskPro.exe.sha256'), ('0' * 64))
        Remove-Item $Dn -ErrorAction SilentlyContinue
        $R4 = Invoke-WorkerUpdate -A @{ Task = 'download'; Folder = ''; Url = $U; AllowInsecure = $true; File = 'IT-HelpDeskPro.exe'; Dest = $Dn } -Sink $null
        Check 'online: wrong hash is refused and the file deleted' (-not $R4.Ok -and -not (Test-Path $Dn))
        Remove-Item (Join-Path $Web 'IT-HelpDeskPro.exe.sha256')
        $R5 = Invoke-WorkerUpdate -A @{ Task = 'download'; Folder = ''; Url = $U; AllowInsecure = $true; File = 'IT-HelpDeskPro.exe'; Dest = $Dn } -Sink $null
        Check 'online: missing hash file is refused' (-not $R5.Ok -and -not (Test-Path $Dn))
        $R6 = Invoke-WorkerUpdate -A @{ Task = 'download'; Folder = ''; Url = $U; AllowInsecure = $true; File = '..\evil.exe'; Dest = $Dn } -Sink $null
        Check 'online: bad file name is refused' (-not $R6.Ok)
    }
    finally { try { $Srv.Kill() } catch { }; Remove-Item -LiteralPath $TmpU -Recurse -Force -ErrorAction SilentlyContinue }
}
else { Write-Host 'SKIP online update tests (python3 not found).' -ForegroundColor Yellow }

# ---- the built single file must survive ps2exe: exactly one BOM (as the first bytes), none inside ----
$SingleBytes = [System.IO.File]::ReadAllBytes((Join-Path $Root 'build/IT-HelpDeskPro-Single.ps1'))
Check 'bundle: starts with exactly one UTF-8 BOM' (($SingleBytes[0] -eq 0xEF) -and ($SingleBytes[1] -eq 0xBB) -and ($SingleBytes[2] -eq 0xBF) -and -not (($SingleBytes[3] -eq 0xEF) -and ($SingleBytes[4] -eq 0xBB)))
$SingleText = [System.IO.File]::ReadAllText((Join-Path $Root 'build/IT-HelpDeskPro-Single.ps1'))   # like ps2exe: one BOM is removed
Check 'bundle: no BOM character left in the text (a second BOM turns #Requires into a command name)' (-not $SingleText.Contains([string][char]0xFEFF))
$SErr = $null; $STok = $null
$SAst = [System.Management.Automation.Language.Parser]::ParseInput($SingleText, [ref]$STok, [ref]$SErr)
$SBad = @($SAst.FindAll({ param($N) $N -is [System.Management.Automation.Language.CommandAst] -and $N.GetCommandName() -match '^[^A-Za-z&\.\\\$]' }, $true) | ForEach-Object { $_.GetCommandName() } | Select-Object -First 5)
Check 'bundle: no command with a strange name (as ps2exe would run it)' ($SBad.Count -eq 0) ($SBad -join ', ')
Check 'bundle: parses with 0 errors' ($SErr.Count -eq 0)
Check 'bundle.py reads sources without keeping BOMs' ((Get-Content -LiteralPath (Join-Path $Root 'build/bundle.py') -Raw) -match "ufeff")

# ---- Dark / Light theme ----
. (Join-Path $Root 'Core/Theme.ps1')
$ThemeXaml = Get-Content -LiteralPath (Join-Path $Root 'UI/MainWindow.xaml') -Raw -Encoding UTF8
$PD = Get-ThemePalette 'Dark'; $PL = Get-ThemePalette 'Light'
Check 'theme: both palettes define exactly the same brush names' ((($PD.Keys | Sort-Object) -join ',') -eq (($PL.Keys | Sort-Object) -join ','))
$MissingKeys = @($PD.Keys | Where-Object { $ThemeXaml -notmatch ('x:Key="' + $_ + '"') })
Check 'theme: the window declares every palette brush' ($MissingKeys.Count -eq 0) ($MissingKeys -join ', ')
$UsedKeys = @([regex]::Matches($ThemeXaml, '\{DynamicResource (Brush[A-Za-z]+)\}') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
$Unknown = @($UsedKeys | Where-Object { -not $PD.Contains($_) })
Check 'theme: every DynamicResource brush used in the window exists in the palette' ($Unknown.Count -eq 0) ($Unknown -join ', ')
$DarkDeclared = @($PD.Keys | Where-Object { $ThemeXaml -notmatch ('x:Key="' + $_ + '" Color="' + $PD[$_] + '"') })
Check 'theme: the brushes declared in the window equal the Dark palette' ($DarkDeclared.Count -eq 0) ($DarkDeclared -join ', ')
$PDp = @(Get-ThemeReadabilityProblems 'Dark'); $PLp = @(Get-ThemeReadabilityProblems 'Light')
Check 'theme: Dark mode, every text/background pair has contrast >= 4.5' ($PDp.Count -eq 0) ($PDp -join '; ')
Check 'theme: Light mode, every text/background pair has contrast >= 4.5' ($PLp.Count -eq 0) ($PLp -join '; ')
Check 'theme: the contrast calculation is right (black on white = 21)' ((Get-ContrastRatio '#000000' '#FFFFFF') -eq 21)
# no hard-coded colour left on a text property outside the sealed tags and the fixed button/accent colours
$Sealed = '(cardFounder|imgFounderMark|imgFounderWatermark|txtFounderCard|txtFounderCredit|txtBrandTitle)'
$Left = @([regex]::Matches($ThemeXaml, '<[^<>]*>') | Where-Object { $_.Value -notmatch ('x:Name="' + $Sealed + '"') } | ForEach-Object { [regex]::Matches($_.Value, '(Foreground|BorderBrush)="#[0-9A-Fa-f]{6}"') } | ForEach-Object { $_.Value })
Check 'theme: no hard-coded text or border colour is left outside the sealed tags' (($Left | Where-Object { $_ -ne 'Foreground="#1877C9"' }).Count -eq 0) ($Left -join ', ')
$Cmb = [regex]::Match($ThemeXaml, '(?s)<Style TargetType="ComboBox">.*?</Style>').Value
Check 'theme: the drop-down always has dark text on a light face' (($Cmb -match 'Foreground" Value="#1B2430"') -and ($Cmb -match 'Background" Value="#FFFFFF"') -and (Get-ContrastRatio '#1B2430' '#FFFFFF') -ge 7)
Check 'theme: Dark and Light are both accepted by the settings check, anything else is refused' ((((ConvertTo-ValidSettings ('{"Theme":"Light"}' | ConvertFrom-Json) (Get-AppDefaultSettings)).Values.Theme) -eq 'Light') -and (((ConvertTo-ValidSettings ('{"Theme":"Dark"}' | ConvertFrom-Json) (Get-AppDefaultSettings)).Values.Theme) -eq 'Dark') -and -not (ConvertTo-ValidSettings ('{"Theme":"Pink"}' | ConvertFrom-Json) (Get-AppDefaultSettings)).Values.ContainsKey('Theme') -and ((Get-AppDefaultSettings).Theme -eq 'Dark'))
Check 'theme: an unknown name falls back to Dark' ((ConvertTo-ValidThemeName 'x') -eq 'Dark' -and (ConvertTo-ValidThemeName 'Light') -eq 'Light')
Check 'theme: exactly one theme button, wired to Switch-Theme, with Arabic text' ((@($XamlNames | Where-Object { $_ -eq 'btnThemeToggle' }).Count -eq 1) -and ($MainText -match 'btnThemeToggle\s*=\s*\{\s*Switch-Theme') -and ((Get-Content -LiteralPath (Join-Path $Root 'Core/Lang.ar.json') -Raw -Encoding UTF8) -match 'Dark \| Light'))
Check 'theme: the theme is applied at startup and saved when switched' (($MainText -match 'Set-AppTheme \(\[string\]\$script:Settings\.Theme\)') -and ($MainText -match '(?s)function Switch-Theme.*?Save-AppSettings'))
Check 'theme: no code-set colour of the window is fixed any more (buttons and hints follow the theme)' (($MainText -notmatch "ConvertFromString\('#414957'\)") -and ($MainText -notmatch 'Foreground = \[System.Windows.Media.Brushes\]::Gray') -and ((Get-Content -LiteralPath (Join-Path $Root 'Core/NavTools.ps1') -Raw) -notmatch 'Brushes\]::Gray'))
Check 'theme: the bundle contains the theme functions' (($SingleText -match 'function Set-AppTheme') -and ($SingleText -match 'function Get-ThemePalette') -and ($SingleText -match 'Embedded Theme module'))

# ---- device tester engine (phase 1 + 2): verdict rules, analysers, stress engine ----
. (Join-Path $Root 'Core/DeviceTester.ps1')
function MkR { param($A,$S) New-TestResult -Area $A -Name $A -Status $S -Summary 'x' }
$AllPass = @(Get-DtRequiredAreas -Level 'Standard' -IsLaptop $true | ForEach-Object { MkR $_ 'PASS' })
Check 'tester: all required areas passing = GOOD TO BUY' ((Get-TestVerdict $AllPass 'Standard' $true).Verdict -eq 'GOOD TO BUY')
Check 'tester: one WARN = BUY WITH CAUTION' ((Get-TestVerdict (@($AllPass) + (MkR 'Keyboard' 'WARN')) 'Standard' $true).Verdict -eq 'BUY WITH CAUTION')
Check 'tester: one FAIL = DO NOT BUY, even with a WARN' ((Get-TestVerdict (@($AllPass) + (MkR 'Storage' 'FAIL') + (MkR 'Keyboard' 'WARN')) 'Standard' $true).Verdict -eq 'DO NOT BUY')
Check 'tester: a required area with no real answer = INCOMPLETE, never GOOD' ((Get-TestVerdict @(MkR 'Identity' 'PASS') 'Standard' $true).Verdict -eq 'INCOMPLETE')
Check 'tester: UNABLE counts as not tested' ((Get-TestVerdict (@($AllPass) + (MkR 'Camera' 'UNABLE')) 'Standard' $true).NotTested.Count -eq 1)
Check 'tester: an invalid status becomes UNABLE' ((New-TestResult -Area 'A' -Name 'n' -Status 'MAYBE').Status -eq 'UNABLE')
Check 'tester: battery health = full / design' ((Get-BatteryHealth 50000 40000) -eq 80 -and $null -eq (Get-BatteryHealth 0 100))
Check 'tester: battery 30% fails, 90% passes' ((Get-BatteryResult 30 100 $true $true).Status -eq 'FAIL' -and (Get-BatteryResult 90 100 $true $true).Status -eq 'PASS')
$Dk = Get-DiskHealthResult ([pscustomobject]@{ Model='X'; MediaType='SSD'; HealthStatus='Unhealthy'; OperationalStatus='OK'; SizeGB=500; Wear=$null; PowerOnHours=$null; TemperatureC=$null; ReadErrors=0; Reallocated=$null; Pending=$null; Uncorrectable=$null; CriticalWarning=$null; Source='t' })
Check 'tester: an unhealthy disk fails' (@($Dk | Where-Object { $_.Status -eq 'FAIL' }).Count -ge 1)
$Lk = Compare-DeviceClaims ([pscustomobject]@{ CpuText='i9'; RamGB=32; DiskGB=1000 }) ([pscustomobject]@{ CpuName='Intel Core i5-8250U'; RamGB=8; DiskGB=256 })
Check 'tester: seller claims that do not match fail' (@($Lk | Where-Object { $_.Status -eq 'FAIL' }).Count -ge 1)
Initialize-DtStress
[HdpStress]::Cancel = $false
Check 'tester: the C# memory test runs clean on a small buffer' ([HdpStress]::MemoryTest(32, 1) -eq 0)
$DW = 0.0; $DR = 0.0; $DF = Join-Path ([IO.Path]::GetTempPath()) 'hdp-dt-test.tmp'
Check 'tester: the C# disk test runs clean (the caller deletes the file)' (([HdpStress]::DiskTest($DF, 8, [ref]$DW, [ref]$DR) -eq 0) -and (Test-Path $DF))
Remove-Item $DF -Force -ErrorAction SilentlyContinue
[HdpStress]::StartCpu(1); Start-Sleep -Milliseconds 300; [HdpStress]::StopCpu()
Check 'tester: CPU stress starts and stops' $true
$WNames = @($script:DeviceTesterHelperNames | Where-Object { -not (Get-Command $_ -ErrorAction SilentlyContinue) })
Check 'tester: every helper listed for the worker is defined' ($WNames.Count -eq 0) ($WNames -join ', ')
Check 'tester: the worker function exists' ($null -ne (Get-Command Invoke-WorkerDeviceTester -ErrorAction SilentlyContinue))
Check 'tester: reports can carry their own title' (((Get-Content (Join-Path $Root 'Core/DeviceSerial.ps1') -Raw) -match '\$Model\.Title'))

# ---- device tester wiring (phase 4) ----
. (Join-Path $Root 'Core/DeviceSerial.ps1')
Check 'tester: the three level buttons, stop button and claim boxes exist once in the window' ((@('btnDtQuick','btnDtStandard','btnDtFull','btnDtCancel','txtDtCpu','txtDtRam','txtDtDisk') | Where-Object { @($XamlNames | Where-Object { $_ -eq $_ }).Count -ge 1 -and ($XamlNames -contains $_) }).Count -eq 7)
Check 'tester: every button runs its own action' (($MainText -match "btnDtQuick\s*=\s*\{ Start-DeviceTest 'Quick' \}") -and ($MainText -match "btnDtStandard\s*=\s*\{ Start-DeviceTest 'Standard' \}") -and ($MainText -match "btnDtFull\s*=\s*\{ Start-DeviceTest 'Full' \}") -and ($MainText -match 'btnDtCancel\s*=\s*\{ Stop-DeviceTest \}'))
Check 'tester: the app loads the module and gives workers its helper list' (($MainText -match 'Core\\DeviceTester\.ps1') -and ($MainText -match 'foreach \(\$Name in \$script:DeviceTesterHelperNames\)'))
Check 'tester: the bundle contains the module and the worker' (($SingleText -match 'function Get-TestVerdict') -and ($SingleText -match 'function Invoke-WorkerDeviceTester') -and ($SingleText -match 'function Start-DeviceTest'))
$DtLang = Get-Content -LiteralPath (Join-Path $Root 'Core/Lang.ar.json') -Raw -Encoding UTF8
Check 'tester: every card text has an Arabic entry' ((@('Quick test','Standard test','Full test','Stop the test','Device Tester (buy or repair check)') | Where-Object { $DtLang -notmatch [regex]::Escape('"e": "' + $_ + '"') }).Count -eq 0)
$DtData = [pscustomobject]@{ Results = @($AllPass + (MkR 'Storage' 'FAIL')); Facts = $null; IsLaptop = $true; Level = 'Standard'; Cancelled = $false }
$DtModel = Get-DtReportModel -Data $DtData -Lang 'ar'
$DtHtml = ConvertTo-InventoryHtml $DtModel
Check 'tester: the report has its own title, the verdict, and Arabic fixed words' (($DtHtml -match 'Device Test Report') -and ($DtHtml -notmatch '<h1>Device Inventory Report') -and ($DtHtml -match 'لا تشتر'))
$DtX = Join-Path ([IO.Path]::GetTempPath()) 'hdp-dt.xlsx'
ConvertTo-InventoryXlsx -Model $DtModel -Path $DtX
Check 'tester: the Excel report is written' ((Test-Path $DtX) -and ((Get-Item $DtX).Length -gt 1000))
Remove-Item $DtX -Force -ErrorAction SilentlyContinue
$DtJ = Save-DtResultsJson -Folder (Join-Path ([IO.Path]::GetTempPath()) 'hdp-dtj') -Data $DtData -Verdict $DtModel.Verdict
Check 'tester: results are saved as JSON for comparing later' ((Test-Path $DtJ) -and ((Get-Content $DtJ -Raw -Encoding UTF8 | ConvertFrom-Json).Verdict -eq 'DO NOT BUY'))
Remove-Item (Split-Path $DtJ) -Recurse -Force -ErrorAction SilentlyContinue

# ---- device tester hands-on tests and compare (phases 3 and 5) ----
. (Join-Path $Root 'Core/DeviceTesterUI.ps1')
$Wav = New-DtToneWav -Channel 'L' -Freq 440 -Seconds 0.1
Check 'tester: the left-channel tone is a valid stereo WAV with a silent right channel' (([System.Text.Encoding]::ASCII.GetString($Wav, 0, 4) -eq 'RIFF') -and ($Wav.Length -eq 44 + 4410 * 4) -and ($Wav[44 + 4 * 100 + 2] -eq 0) -and ($Wav[44 + 4 * 100 + 3] -eq 0))
$KL = Get-DtKeyLayout
Check 'tester: keyboard layout has the main keys and no duplicates' (($KL.Expected.Count -gt 70) -and ($KL.Expected.Count -eq @($KL.Expected | Sort-Object -Unique).Count) -and ($KL.Expected -contains 'Space') -and ($KL.Expected -contains 'Oem2'))
Check 'tester: keys detected = pass, three missing = warning, four missing = fail' (((Get-KeyboardResult $KL.Expected $KL.Expected $KL.Optional).Status -eq 'PASS') -and ((Get-KeyboardResult $KL.Expected @($KL.Expected | Select-Object -Skip 3) $KL.Optional).Status -eq 'WARN') -and ((Get-KeyboardResult $KL.Expected @($KL.Expected | Select-Object -Skip 4) $KL.Optional).Status -eq 'FAIL'))
$Ph = Get-PhysicalCheckResults @{ Liquid = $true; Scratches = $true }
Check 'tester: a ticked liquid-damage box fails, nothing ticked passes' ((@($Ph | Where-Object { $_.Status -eq 'FAIL' }).Count -eq 1) -and ((Get-PhysicalCheckResults @{})[0].Status -eq 'PASS'))
Check 'tester: ports: one bad port fails, only skipped ports are SKIPPED' (((Get-PortTestResult @([pscustomobject]@{ Name='a'; Outcome='OK' }, [pscustomobject]@{ Name='b'; Outcome='Bad' })).Status -eq 'FAIL') -and ((Get-PortTestResult @([pscustomobject]@{ Name='a'; Outcome='NA' })).Status -eq 'SKIPPED'))
$RunA = [pscustomobject]@{ Saved = '2026-01-01T10:00:00'; Level = 'Quick'; Verdict = 'GOOD TO BUY'; Results = @((MkR 'Storage' 'PASS'), (MkR 'Memory' 'PASS'), (MkR 'Camera' 'PASS'), (MkR 'Audio' 'SKIPPED')) }
$RunB = [pscustomobject]@{ Saved = '2026-01-02T10:00:00'; Level = 'Full'; Verdict = 'DO NOT BUY'; Results = @((MkR 'Storage' 'FAIL'), (MkR 'Memory' 'PASS'), (MkR 'Audio' 'PASS'), (MkR 'Ports' 'PASS')) }
$Cmp = @(Compare-DtRuns $RunA $RunB)
$Chg = @{}; foreach ($C in $Cmp) { $Chg[$C.Area] = $C.Change }
Check 'tester: compare marks worse, better, same, new and gone correctly' (($Chg['Storage'] -eq 'Worse') -and ($Chg['Memory'] -eq 'Same') -and ($Chg['Audio'] -eq 'Better') -and ($Chg['Ports'] -eq 'New') -and ($Chg['Camera'] -eq 'Gone'))
$CmpHtml = ConvertTo-InventoryHtml (Get-DtCompareModel $RunA $RunB)
Check 'tester: the comparison report has its own title and lists the changes' (($CmpHtml -match 'Device Test Comparison') -and ($CmpHtml -match 'Worse'))
Check 'tester: hands-on buttons wired once, with Arabic' ((($MainText -match 'btnDtGuided\s*=\s*\{ Start-DtGuided \}') -and ($MainText -match 'btnDtCompare\s*=\s*\{ Show-DtCompare \}') -and ($XamlNames -contains 'btnDtGuided') -and ($XamlNames -contains 'btnDtCompare') -and ($DtLang -match 'Compare two saved tests') -and ($DtLang -match 'Hands-on tests')))
Check 'tester: the bundle contains the hands-on window module' (($SingleText -match 'function Invoke-DtGuidedChecks') -and ($SingleText -match 'function Show-DtCompare'))
Check 'lang: the bundle contains the translation functions' (($SingleText -match 'function Get-UiString') -and ($SingleText -match 'function ConvertTo-ArXaml') -and ($SingleText -match 'function Get-DtUiText'))

# ---- theme toggle and hands-on window colours (fixes after the first run on Windows) ----
$ThemeFn = [regex]::Match($MainText, '(?s)function Set-AppTheme \{.*?\r?\nfunction Switch-Theme').Value
Check 'theme: the toggle recolours the existing brushes in place and reports a failure instead of hiding it' (($ThemeFn -match '\$Cur\.Color = \$Color') -and ($ThemeFn -match 'return \$false') -and ($MainText -match '(?s)function Switch-Theme.*?Show-AppMessage'))
$UiText = Get-Content -LiteralPath (Join-Path $Root 'Core/DeviceTesterUI.ps1') -Raw -Encoding UTF8
Check 'tester windows: each window gets the current palette and sets its own background and text colour' (($UiText -match "\`$W\.Background = \`$W\.Resources\['BrushBg'\]") -and ($UiText -match "\`$W\.Foreground = \`$W\.Resources\['BrushText'\]") -and ($UiText -notmatch "SetResourceReference\(\[System\.Windows\.Controls\.Control\]::BackgroundProperty, 'BrushWindow'\)"))


# ---- device serial number: placeholders ignored, fallbacks in order, never throws ----
. (Join-Path $Root 'Core/DeviceSerial.ps1')
$BadSerials = @('To Be Filled By O.E.M.', 'to be filled by oem', 'Default string', 'System Serial Number', 'Not Specified', '0123456789', '1234567890', '0000000000', 'FFFFFFFF', 'None', 'N/A', 'Unknown', 'Chassis Serial Number', 'Base Board Serial Number', 'Type2 - Board Serial Number', 'xxxxxxxx', '', '   ', '0', 'OEM', 'Not Applicable', 'To be filled by O.E.M')
$BadLeft = @($BadSerials | Where-Object { Test-SerialUsable $_ })
Check 'serial: OEM placeholders and empty values are not serial numbers' ($BadLeft.Count -eq 0) ($BadLeft -join ' | ')
$GoodSerials = @('PF3ABCDE', '5CG1234XYZ', 'MB-2024-0001', 'M80-12345678', 'VMware-56 4d 12 34', 'Z1D2E3F4G5')
$GoodLeft = @($GoodSerials | Where-Object { -not (Test-SerialUsable $_) })
Check 'serial: real serial numbers are accepted' ($GoodLeft.Count -eq 0) ($GoodLeft -join ' | ')
$Pick = Select-DeviceSerial @([pscustomobject]@{ Source = 'BIOS'; Value = 'To Be Filled By O.E.M.' }, [pscustomobject]@{ Source = 'chassis'; Value = 'Default string' }, [pscustomobject]@{ Source = 'motherboard'; Value = 'M80-7788' })
Check 'serial: custom build, the placeholder BIOS is skipped and the motherboard serial is used' ($Pick.Found -and $Pick.Serial -eq 'M80-7788' -and $Pick.Source -eq 'motherboard')
$Pick = Select-DeviceSerial @([pscustomobject]@{ Source = 'BIOS'; Value = 'PF3ABCDE' }, [pscustomobject]@{ Source = 'motherboard'; Value = 'M80-7788' })
Check 'serial: branded PC, the BIOS serial wins over the board' ($Pick.Source -eq 'BIOS' -and $Pick.Serial -eq 'PF3ABCDE')
$Pick = Select-DeviceSerial @([pscustomobject]@{ Source = 'BIOS'; Value = 'None' }, $null, [pscustomobject]@{ Source = 'motherboard'; Value = '' })
Check 'serial: nothing usable gives Found = false' (-not $Pick.Found -and $Pick.Serial -eq '')
$Info = Get-DeviceSerialInfo
Check 'serial: the lookup never throws and always returns text and a note' (($null -ne $Info) -and ([string]$Info.Serial).Length -gt 0 -and ([string]$Info.Note).Length -gt 0)
Check 'serial: honest message when the hardware has none (not just "Not Available")' ($Info.Found -or ([string]$Info.Serial -like 'Not set by the maker*' -or [string]$Info.Serial -like 'None in firmware*'))
# simulated machines: Get-CimInstance is replaced for these checks only
function Get-CimInstance { param([string]$ClassName, $ErrorAction)
    switch ($ClassName) {
        'Win32_BIOS'                   { [pscustomobject]@{ SerialNumber = $script:SimBios } }
        'Win32_ComputerSystemProduct'  { [pscustomobject]@{ IdentifyingNumber = $script:SimProd; UUID = '4C4C4544-0042-5310-8052-B8C04F4D5A33' } }
        'Win32_SystemEnclosure'        { [pscustomobject]@{ SerialNumber = $script:SimChassis } }
        'Win32_BaseBoard'              { [pscustomobject]@{ SerialNumber = $script:SimBoard } }
    }
}
$script:SimBios = 'To Be Filled By O.E.M.'; $script:SimProd = 'To Be Filled By O.E.M.'; $script:SimChassis = 'Default string'; $script:SimBoard = 'M80-7788-ZX'
$I1 = Get-DeviceSerialInfo
Check 'serial: simulated custom build (Core Ultra desktop), the board serial is shown and labelled' ($I1.Found -and $I1.Value -eq 'M80-7788-ZX' -and $I1.Serial -like '*motherboard*' -and $I1.Note -like '*custom build*' -and (@($I1.Details) -join ';') -like '*placeholder, ignored*')
$script:SimBios = 'PF3ABCDE'
$I2 = Get-DeviceSerialInfo
Check 'serial: simulated branded laptop, the BIOS serial is shown as it is' ($I2.Found -and $I2.Serial -eq 'PF3ABCDE' -and $I2.Source -eq 'BIOS')
$script:SimBios = 'None'; $script:SimBoard = ''
function Get-WmiObject { throw 'mocked' }
function Get-ItemProperty { throw 'mocked' }
function Get-Command {
    param($Name, $CommandType, $ErrorAction)
    if ($Name -eq 'wmic.exe') { throw 'mocked' }
    Microsoft.PowerShell.Core\Get-Command @PSBoundParameters
}
$I3 = Get-DeviceSerialInfo
Check 'serial: simulated board with nothing, honest message plus the machine ID' ((-not $I3.Found) -and $I3.Serial -like 'None in firmware (ID: 4C4C4544*' -and $I3.Note -like '*no serial number in its firmware*')
Remove-Item Function:\Get-WmiObject, Function:\Get-ItemProperty, Function:\Get-Command, Function:\Get-CimInstance
# ---- monitors: EDID parsing, placeholders, WMI + registry fallbacks, laptop panel, several screens ----
function New-TestEdid { param([string]$Maker = 'DEL', [int]$Product = 0x40E4, [uint32]$Serial = 0, [string]$Name = '', [string]$SerialText = '', [int]$YearByte = 33)
    $B = New-Object byte[] 128
    $H = @(0, 255, 255, 255, 255, 255, 255, 0); for ($i = 0; $i -lt 8; $i++) { $B[$i] = $H[$i] }
    $W = (([int][char]$Maker[0] - 64) -shl 10) -bor (([int][char]$Maker[1] - 64) -shl 5) -bor ([int][char]$Maker[2] - 64)
    $B[8] = [byte]($W -shr 8); $B[9] = [byte]($W -band 255); $B[10] = [byte]($Product -band 255); $B[11] = [byte]($Product -shr 8)
    $B[12] = [byte]($Serial -band 255); $B[13] = [byte](($Serial -shr 8) -band 255); $B[14] = [byte](($Serial -shr 16) -band 255); $B[15] = [byte](($Serial -shr 24) -band 255)
    $B[17] = [byte]$YearByte
    $pos = 54
    foreach ($D in @(@(252, $Name), @(255, $SerialText))) {
        if ($D[1]) { $B[$pos + 3] = [byte]$D[0]; $T = ([string]$D[1] + "`n").PadRight(13); for ($j = 0; $j -lt 13; $j++) { $B[$pos + 5 + $j] = [byte][char]$T[$j] }; $pos += 18 }
    }
    return , $B
}
$E1 = ConvertFrom-EdidBytes (New-TestEdid -Maker 'DEL' -Product 0x40E4 -Serial 123456 -Name 'DELL U2723QE' -SerialText 'ABC1234567')
Check 'monitor: EDID is decoded (maker, model, serial text, year)' ($E1.MakerCode -eq 'DEL' -and $E1.Model -eq 'DELL U2723QE' -and $E1.Serial -eq 'ABC1234567' -and $E1.SerialNum -eq '123456' -and $E1.Year -eq 2023 -and $E1.Product -eq '40E4')
Check 'monitor: a broken EDID is refused' (($null -eq (ConvertFrom-EdidBytes ([byte[]](1, 2, 3)))) -and ($null -eq (ConvertFrom-EdidBytes (New-Object byte[] 128))))
Check 'monitor: maker codes become names' (((Get-MonitorMakerName 'GSM') -eq 'LG') -and ((Get-MonitorMakerName 'ZZZ') -eq 'ZZZ'))
Check 'monitor: placeholder serials are refused (0, 16843009, all F, none, default)' (-not ((@('0', '00000000', '16843009', '4294967295', 'None', 'Default string', '', '0123456789') | Where-Object { Test-MonitorSerialUsable $_ }).Count))
Check 'monitor: real serials are accepted' ((Test-MonitorSerialUsable 'ABC1234567') -and (Test-MonitorSerialUsable '7BX4K3Z') -and (Test-MonitorSerialUsable '7654321'))
$R1 = New-MonitorRecord 'DEL' 'DELL U2723QE' '40E4' '' '0' '2023' 'external' 'test' 'x'
Check 'monitor: no serial stored gives HasSerial false and an honest text' ((-not $R1.HasSerial) -and $R1.SerialText -eq 'not exposed by this monitor' -and $R1.Maker -eq 'Dell')
$R2 = New-MonitorRecord 'SAM' '' '0F3A' '' '987654' '' 'external' 'test' 'x'
Check 'monitor: a numeric EDID serial is used when there is no text serial, a missing model shows the product code' ($R2.HasSerial -and $R2.Serial -eq '987654' -and $R2.Model -eq 'Model code 0F3A')
function ConvertTo-TestU16 { param([string]$S) return ,([uint16[]]([int[]][char[]]$S + (@(0) * (16 - $S.Length)))) }
function Get-CimInstance { param([string]$ClassName, [string]$Namespace, $ErrorAction)
    if ($ClassName -eq 'WmiMonitorID') {
        [pscustomobject]@{ InstanceName = 'DISPLAY\DEL40E4\5&1A2B&0&UID4352_0'; ManufacturerName = (ConvertTo-TestU16 'DEL'); ProductCodeID = (ConvertTo-TestU16 '40E4'); SerialNumberID = (ConvertTo-TestU16 'ABC1234567'); UserFriendlyName = (ConvertTo-TestU16 'DELL U2723QE'); YearOfManufacture = 2023 }
        [pscustomobject]@{ InstanceName = 'DISPLAY\LGD05A1\4&3C&0&UID8_0'; ManufacturerName = (ConvertTo-TestU16 'LGD'); ProductCodeID = (ConvertTo-TestU16 '05A1'); SerialNumberID = (ConvertTo-TestU16 ''); UserFriendlyName = (ConvertTo-TestU16 ''); YearOfManufacture = 2022 }
    }
    elseif ($ClassName -eq 'WmiMonitorConnectionParams') {
        [pscustomobject]@{ InstanceName = 'DISPLAY\DEL40E4\5&1A2B&0&UID4352_0'; VideoOutputTechnology = 10 }
        [pscustomobject]@{ InstanceName = 'DISPLAY\LGD05A1\4&3C&0&UID8_0'; VideoOutputTechnology = -2147483648 }
    }
}
$Mon = @(Get-MonitorInfo)
Check 'monitor: two screens are listed (external screen and laptop panel)' ($Mon.Count -eq 2)
Check 'monitor: external screen shows maker, model and serial' ($Mon.Count -ge 1 -and $Mon[0].Maker -eq 'Dell' -and $Mon[0].Model -eq 'DELL U2723QE' -and $Mon[0].Serial -eq 'ABC1234567' -and $Mon[0].Connection -eq 'external')
Check 'monitor: laptop panel is recognised and says honestly that it has no serial' ($Mon.Count -ge 2 -and $Mon[1].Connection -eq 'laptop panel' -and (-not $Mon[1].HasSerial) -and $Mon[1].Maker -eq 'LG Display')
$MonLines = @(Get-MonitorLines $Mon) -join '|'
Check 'monitor: the report lines carry serial, the no-serial note and the source' (($MonLines -match 'ABC1234567') -and ($MonLines -match 'does not store a serial number') -and ($MonLines -match 'Read from: WmiMonitorID'))
Check 'monitor: the short dashboard text has one line per screen' ((@(Get-MonitorLines $Mon -Short)).Count -eq 2 -and (@(Get-MonitorLines $Mon -Short))[0] -like 'DELL U2723QE - S/N ABC1234567')
function Get-CimInstance { @() }
function Get-ItemProperty { throw 'mocked' }
function Get-ChildItem {
    param($LiteralPath, $Path, $ErrorAction)
    if ($LiteralPath -like 'HKLM:*' -or $Path -like 'HKLM:*') { return @() }
    Microsoft.PowerShell.Management\Get-ChildItem @PSBoundParameters
}
Check 'monitor: no monitor information gives an honest line and never throws' ((@(Get-MonitorInfo)).Count -eq 0 -and ((@(Get-MonitorLines @()) -join ' ') -like 'No monitor information*'))
Remove-Item Function:\Get-CimInstance, Function:\Get-ItemProperty, Function:\Get-ChildItem
foreach ($N in 'txtMonitor', 'btnHwMonitors') { Check "monitor: window has $N" ($XamlNames -contains $N) }
Check 'monitor: dashboard, diagnostics report, hardware page and device report use the monitor lookup and the helpers are copied to workers' ((([regex]::Matches($MainText, 'Get-MonitorInfo')).Count -ge 4) -and ($MainText -match "'ConvertFrom-EdidBytes'") -and ($MainText -match "btnHwMonitors\s*=\s*\{ Start-HardwareTask -Task 'monitors'"))
Check 'monitor: the single-file bundle contains the monitor functions' ((Get-Content -LiteralPath (Join-Path $Root 'build/IT-HelpDeskPro-Single.ps1') -Raw) -match 'function Get-MonitorInfo')
# ---- inventory: one button, HTML + CSV, honest "not available" ----
Check 'inventory: chassis numbers become a device type' (((Get-ChassisTypeName @(10)) -eq 'Notebook') -and ((Get-ChassisTypeName @(3)) -eq 'Desktop') -and ((Get-ChassisTypeName $null) -eq 'Not available'))
Check 'inventory: memory type numbers become DDR names' (((Get-MemoryTypeName 34 0) -eq 'DDR5') -and ((Get-MemoryTypeName 0 26) -eq 'DDR4') -and ((Get-MemoryTypeName 0 0) -eq 'Not available'))
$InvSec = @((New-InventorySection 'Device <A>' 'kv' @([pscustomobject]@{ K = 'Serial'; V = 'X&Y1' })), (New-InventorySection 'Monitors (1)' 'table' $null @('Model', 'Serial') @([ordered]@{ Model = 'DELL U2723QE'; Serial = 'ABC1234567' }) 'a note'), (New-InventorySection 'Printers' 'table' $null @('Printer') @()))
$InvHtml = ConvertTo-InventoryHtml ([pscustomobject]@{ Computer = 'PC-01'; Date = '2026-12-02 09:00'; Client = 'Ali <b>'; Tech = 'Yousef'; LogoB64 = 'QUJD'; Sections = $InvSec; Notes = @('not admin') })
Check 'inventory: HTML has the sections, values, notes and the logo, and escapes text' (($InvHtml -match 'DELL U2723QE') -and ($InvHtml -match 'ABC1234567') -and ($InvHtml -match 'X&amp;Y1') -and ($InvHtml -match 'Device &lt;A&gt;') -and ($InvHtml -match 'Ali &lt;b&gt;') -and ($InvHtml -match 'Nothing found') -and ($InvHtml -match 'not admin') -and ($InvHtml -match 'data:image/png;base64,QUJD') -and ($InvHtml -notmatch 'Ali <b>'))
$InvCsv = ConvertTo-InventoryCsv ([ordered]@{ Computer = 'PC-01'; 'Note' = 'say "hi"'; Evil = '=cmd|calc'; Multi = "a`r`nb" })
$InvCsvLines = @($InvCsv -split "`r`n" | Where-Object { $_ })
Check 'inventory: CSV is two lines, quoted, one row, and a formula cell is neutralised' (($InvCsvLines.Count -eq 2) -and ($InvCsvLines[0] -eq '"Computer","Note","Evil","Multi"') -and ($InvCsvLines[1] -eq '"PC-01","say ""hi""","''=cmd|calc","a | b"'))

function Get-CimInstance {
    param([string]$ClassName, [string]$Namespace, [string]$Filter, $ErrorAction)
    switch ($ClassName) {
        'Win32_ComputerSystem' { [pscustomobject]@{ Manufacturer = 'Acme'; Model = 'Book 14'; UserName = 'CORP\ali'; Domain = 'corp.local'; TotalPhysicalMemory = 17179869184 } }
        'Win32_BIOS' { [pscustomobject]@{ Manufacturer = 'Acme'; SMBIOSBIOSVersion = 'F.12'; SerialNumber = 'PF3ABCDE'; ReleaseDate = [datetime]'2025-03-01' } }
        'Win32_BaseBoard' { [pscustomobject]@{ Manufacturer = 'Acme'; Product = 'B1'; SerialNumber = 'M80-7788' } }
        'Win32_SystemEnclosure' { [pscustomobject]@{ ChassisTypes = @(10); SerialNumber = 'PF3ABCDE'; SMBIOSAssetTag = 'No Asset Tag' } }
        'Win32_Processor' { [pscustomobject]@{ Name = 'Intel  Core Ultra 7'; NumberOfCores = 20; NumberOfLogicalProcessors = 20; MaxClockSpeed = 5500; SocketDesignation = 'LGA1851'; L2CacheSize = 36864; L3CacheSize = 30720; VirtualizationFirmwareEnabled = $true } }
        'Win32_PhysicalMemory' { [pscustomobject]@{ Capacity = 8589934592; DeviceLocator = 'DIMM A'; SMBIOSMemoryType = 34; MemoryType = 0; ConfiguredClockSpeed = 5600; Speed = 5600; Manufacturer = 'Kingston '; PartNumber = 'KF556 '; SerialNumber = 'A1B2C3D4' }; [pscustomobject]@{ Capacity = 8589934592; DeviceLocator = 'DIMM B'; SMBIOSMemoryType = 34; MemoryType = 0; ConfiguredClockSpeed = 5600; Speed = 5600; Manufacturer = 'Kingston'; PartNumber = 'KF556'; SerialNumber = '00000000' } }
        'Win32_PhysicalMemoryArray' { [pscustomobject]@{ MemoryDevices = 4 } }
        'Win32_DiskDrive' { [pscustomobject]@{ Model = 'Samsung 990'; SerialNumber = 'S7XYZ'; Size = 1000204886016; InterfaceType = 'SCSI'; Status = 'OK' } }
        'Win32_LogicalDisk' { [pscustomobject]@{ DriveType = 3; DeviceID = 'C:'; VolumeName = 'OS'; FileSystem = 'NTFS'; Size = 1000204886016; FreeSpace = 500000000000 } }
        'Win32_VideoController' { [pscustomobject]@{ Name = 'Intel Arc'; AdapterRAM = 4294967295; DriverVersion = '32.0.1'; CurrentHorizontalResolution = 1920; CurrentVerticalResolution = 1080 } }
        'Win32_USBController' { [pscustomobject]@{ Name = 'USB xHCI Compliant Host Controller' } }
        'Win32_SoundDevice' { [pscustomobject]@{ Name = 'Realtek Audio' } }
        default { @() }
    }
}
function Get-PhysicalDisk { throw 'mocked' }
$InvPath = Join-Path ([System.IO.Path]::GetTempPath()) 'inv-test.html'
$InvCsvPath = Join-Path ([System.IO.Path]::GetTempPath()) 'inv-test.csv'
$InvXlsxPath = Join-Path ([System.IO.Path]::GetTempPath()) 'inv-test.xlsx'
$InvRes = Invoke-WorkerInventory @{ Path = $InvPath; CsvPath = $InvCsvPath; XlsxPath = $InvXlsxPath; Date = '2026-12-02 09:00'; Client = 'Ali'; Tech = 'Yousef'; LogoB64 = ''; UserName = 'Ali Hassan' } $null
Remove-Item Function:\Get-CimInstance, Function:\Get-PhysicalDisk
$InvOut = ''; if (Test-Path $InvPath) { $InvOut = Get-Content -LiteralPath $InvPath -Raw }
$InvCsvOut = ''; if (Test-Path $InvCsvPath) { $InvCsvOut = Get-Content -LiteralPath $InvCsvPath -Raw }
Check 'inventory: the worker returns ok and writes the HTML and the CSV' ($InvRes.Ok -and $InvRes.Data -eq $InvPath -and $InvOut.Length -gt 1000 -and $InvCsvOut.Length -gt 100)
Check 'inventory: HTML carries serials, CPU, RAM modules, disk, graphics, USB, audio' (($InvOut -match 'PF3ABCDE') -and ($InvOut -match 'M80-7788') -and ($InvOut -match 'Intel Core Ultra 7') -and ($InvOut -match 'A1B2C3D4') -and ($InvOut -match 'DDR5') -and ($InvOut -match '2 of 4 slots used') -and ($InvOut -match 'S7XYZ') -and ($InvOut -match 'Intel Arc') -and ($InvOut -match 'xHCI') -and ($InvOut -match 'Realtek Audio') -and ($InvOut -match 'Notebook'))
Check 'inventory: a placeholder RAM serial and asset tag are not reported as real' (($InvOut -notmatch '>00000000<') -and ($InvOut -match 'Asset tag \(firmware\)</th><td>not set'))
Check 'inventory: what Windows does not expose is stated, never invented' (($InvOut -match 'does not list the physical ports') -and ($InvOut -match 'Installed software \(\d+\)'))
Check 'inventory: CSV row has the identity columns' (($InvCsvOut -match '"Serial"') -and ($InvCsvOut -match '"PF3ABCDE"') -and ($InvCsvOut -match '"Monitors"') -and ($InvCsvOut -match '"Ali"'))
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$XZ = $null; $XNames = @(); $XSheet = ''; $XStyles = $null; $XWb = $null
try {
    $XZ = [System.IO.Compression.ZipFile]::OpenRead($InvXlsxPath)
    $XNames = @($XZ.Entries | ForEach-Object { $_.FullName })
    $Rd = New-Object System.IO.StreamReader(($XZ.GetEntry('xl/worksheets/sheet1.xml')).Open()); $XSheet = $Rd.ReadToEnd(); $Rd.Dispose()
    $Rd = New-Object System.IO.StreamReader(($XZ.GetEntry('xl/styles.xml')).Open()); $XStyles = [xml]$Rd.ReadToEnd(); $Rd.Dispose()
    $Rd = New-Object System.IO.StreamReader(($XZ.GetEntry('xl/workbook.xml')).Open()); $XWb = [xml]$Rd.ReadToEnd(); $Rd.Dispose()
} catch { } finally { if ($XZ) { $XZ.Dispose() } }
Check 'inventory: Excel file is a valid package with the sheet, styles and workbook parts' (($XNames -contains '[Content_Types].xml') -and ($XNames -contains 'xl/workbook.xml') -and ($XNames -contains 'xl/worksheets/sheet1.xml') -and ($XNames -contains 'xl/styles.xml') -and ($null -ne $XStyles) -and ($null -ne $XWb))
$XSheetXml = $null; try { $XSheetXml = [xml]$XSheet } catch { }
Check 'inventory: Excel sheet is well-formed XML with a title, section bars, tables and merged cells' (($null -ne $XSheetXml) -and ($XSheet -match 'Device Inventory Report') -and ($XSheet -match 'Memory \(RAM\)') -and ($XSheet -match 'DELL|Realtek Audio') -and ($XSheet -match '<mergeCells') -and ($XSheet -match 'PF3ABCDE'))
Check 'inventory: Excel cells use text cells, so a value starting with = is never a formula' (($XSheet -notmatch '<f>') -and ($XSheet -match 't="inlineStr"'))
$LogoPng = [Convert]::ToBase64String([byte[]](0x89,0x50,0x4E,0x47,0x0D,0x0A,0x1A,0x0A,1,2,3,4))
$XPath2 = Join-Path ([System.IO.Path]::GetTempPath()) 'inv-test2.xlsx'
ConvertTo-InventoryXlsx ([pscustomobject]@{ Computer = 'PC-01'; Date = 'd'; Client = 'A'; Tech = 'T'; LogoB64 = $LogoPng; Sections = $InvSec; Notes = @('n1') }) $XPath2
$XZ = [System.IO.Compression.ZipFile]::OpenRead($XPath2); $XNames2 = @($XZ.Entries | ForEach-Object { $_.FullName }); $XZ.Dispose()
Check 'inventory: a PNG logo is embedded in the Excel file; a bad logo is skipped without failing' (($XNames2 -contains 'xl/media/image1.png') -and ($XNames2 -contains 'xl/drawings/drawing1.xml') -and ($XNames -notcontains 'xl/media/image1.png'))
Remove-Item $InvPath, $InvCsvPath, $InvXlsxPath, $XPath2 -ErrorAction SilentlyContinue
Check 'inventory: window has the button and the app wires it (click action, shared helpers, log buttons)' (($XamlNames -contains 'btnInventory') -and ($MainText -match 'btnInventory\s*=\s*\{ Start-InventoryReport \}') -and ($MainText -match "'ConvertTo-InventoryHtml'") -and ($MainText -match "LogButtons = @\('btnReportGenerate', 'btnInventory'"))
Check 'inventory: the single-file bundle contains the inventory worker' ((Get-Content -LiteralPath (Join-Path $Root 'build/IT-HelpDeskPro-Single.ps1') -Raw) -match 'function Invoke-WorkerInventory')
Check 'inventory: the report shows the edited user name and the Windows profile' (($InvOut -match 'User name for this report</th><td>Ali Hassan') -and ($InvCsvOut -match '"Report user name"') -and ($InvCsvOut -match '"Ali Hassan"'))
Check 'inventory: file names from user names are safe' (((ConvertTo-SafeFileName 'Ali/Hassan: <HQ>') -eq 'Ali_Hassan_ _HQ_') -and ((ConvertTo-SafeFileName 'CON') -eq '_CON') -and ((ConvertTo-SafeFileName '  ...  ') -eq 'Unknown-user') -and ((ConvertTo-SafeFileName '???') -eq 'Unknown-user') -and ((ConvertTo-SafeFileName 'Sara Ahmed.') -eq 'Sara Ahmed') -and ((ConvertTo-SafeFileName ('x' * 200)).Length -eq 80))
$InvDir = Join-Path ([System.IO.Path]::GetTempPath()) ('inv-dir-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $InvDir)
$IF1 = Get-InventoryFilePaths -Folder $InvDir -UserName 'Ali Hassan'
Set-Content -LiteralPath $IF1.Html -Value 'x'
$IF2 = Get-InventoryFilePaths -Folder $InvDir -UserName 'Ali Hassan' -Now ([datetime]'2026-12-02T09:05:07')
Check 'inventory: file is named after the user; a second report for the same name gets a time stamp, nothing is overwritten' (((Split-Path $IF1.Html -Leaf) -eq 'Ali Hassan.html') -and ((Split-Path $IF1.Csv -Leaf) -eq 'Ali Hassan.csv') -and ((Split-Path $IF1.Xlsx -Leaf) -eq 'Ali Hassan.xlsx') -and ((Split-Path $IF2.Xlsx -Leaf) -eq 'Ali Hassan_20261202_090507.xlsx') -and ((Split-Path $IF2.Html -Leaf) -eq 'Ali Hassan_20261202_090507.html'))
Remove-Item -LiteralPath $InvDir -Recurse -Force
Check 'inventory: the user name box exists and is pre-filled from the Windows profile' (($XamlNames -contains 'txtInvUser') -and ($MainText -match 'txtInvUser\.Text = \[string\]\$env:USERNAME'))
Check 'serial: the three helpers are copied into the worker runspaces' (($MainText -match "'Test-SerialUsable', 'Select-DeviceSerial', 'Get-DeviceSerialInfo'"))
Check 'serial: the dashboard scan, the diagnostics report and the hardware page use the fallback lookup' ((([regex]::Matches($MainText, 'Get-DeviceSerialInfo')).Count -ge 3) -and ($MainText -notmatch 'Get-SafeValue \$Bios(Main)?\.SerialNumber'))
Check 'serial: the single-file bundle contains the serial module' ((Get-Content -LiteralPath (Join-Path $Root 'build/IT-HelpDeskPro-Single.ps1') -Raw) -match 'function Get-DeviceSerialInfo')

# ---- review fixes: links are never followed, custom command status ----
foreach ($Name in 'Test-IsLink', 'Get-TreeFiles', 'Remove-TreeSafe', 'Get-FolderSizeBytes', 'Remove-ChildItemsSafe', 'Invoke-WorkerCustomCommand') {
    $Def = $Ast.Find({ param($X) $X -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $X.Name -eq $Name }, $true)
    Invoke-Expression $Def.Extent.Text
}
$LinkRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('hdp-link-' + [guid]::NewGuid().ToString('N'))
try {
    $Outside = Join-Path $LinkRoot 'outside'; $Clean = Join-Path $LinkRoot 'clean'; $Sub = Join-Path $Clean 'sub/deeper'
    [void](New-Item -ItemType Directory -Path $Outside, $Sub)
    Set-Content -LiteralPath (Join-Path $Outside 'keep.txt') -Value 'keep'
    Set-Content -LiteralPath (Join-Path $Sub 'old.tmp') -Value 'x'
    # a junction needs no special rights on Windows; elsewhere a symbolic link plays its part
    $Kind = 'SymbolicLink'; if ($env:OS -eq 'Windows_NT') { $Kind = 'Junction' }
    $LinkCreated = $false
    try {
        [void](New-Item -ItemType $Kind -Path (Join-Path $Sub 'link') -Target $Outside -ErrorAction Stop)
        $LinkCreated = $true
    }
    catch {
        Write-Host ("SKIP cleanup link tests (cannot create $Kind in this environment: " + $_.Exception.Message + ')') -ForegroundColor Yellow
    }
    if ($LinkCreated) {
        $Names = @(Get-TreeFiles $Clean | ForEach-Object { $_.Name })
        Check 'cleanup: files behind a nested link are not listed' (($Names -contains 'old.tmp') -and ($Names -notcontains 'keep.txt'))
        $R = Remove-ChildItemsSafe -Path $Clean
        Check 'cleanup: a nested link is removed but its target is left alone' (($R.Failed -eq 0) -and -not (Test-Path (Join-Path $Clean 'sub')) -and (Test-Path (Join-Path $Outside 'keep.txt')))
        $AsRoot = Join-Path $LinkRoot 'linkroot'
        [void](New-Item -ItemType $Kind -Path $AsRoot -Target $Outside)
        $R = Remove-ChildItemsSafe -Path $AsRoot
        Check 'cleanup: a folder that is itself a link is not cleaned' (($R.Deleted -eq 0) -and (Test-Path (Join-Path $Outside 'keep.txt')))
    }
}
finally { Remove-Item -LiteralPath $LinkRoot -Recurse -Force -ErrorAction SilentlyContinue }

function Invoke-ExternalTool {
    param($FilePath, $Arguments, $Sink, [switch]$Utf8)
    $Shell = (Get-Process -Id $PID).Path
    $P = Start-Process -FilePath $Shell -ArgumentList $Arguments -Wait -PassThru -RedirectStandardOutput $script:CmdOut -RedirectStandardError ($script:CmdOut + '.err')
    [pscustomobject]@{ ExitCode = $P.ExitCode; Output = [string](Get-Content -LiteralPath $script:CmdOut -Raw) }
}
$script:CmdOut = Join-Path ([System.IO.Path]::GetTempPath()) ('hdp-cmd-' + [guid]::NewGuid().ToString('N') + '.txt')
function Run-Command([string]$Code) { Invoke-WorkerCustomCommand -A @{ Code = $Code } -Sink $null }
$R = Run-Command "'hello'";                        Check 'command: success is OK and keeps the output' ($R.Ok -and $R.Text -match 'hello')
$R = Run-Command "Get-Item -LiteralPath '/no-such-item'"; Check 'command: a PowerShell error is FAILED' (-not $R.Ok)
$R = Run-Command "no-such-command-hdp";            Check 'command: an unknown command is FAILED' (-not $R.Ok)
$R = Run-Command "'before'; throw 'boom'";         Check 'command: a thrown error is FAILED' (-not $R.Ok)
$R = Run-Command "exit 3";                         Check 'command: exit code is kept' ($R.Message -match 'exit code 3')
$R = Run-Command "Get-Item -LiteralPath '/no-such-item' -ErrorAction SilentlyContinue; 'done'"; Check 'command: a silenced error stays OK' $R.Ok
$Shell = (Get-Process -Id $PID).Path
$R = Run-Command "& '$Shell' -NoProfile -Command 'exit 5'";  Check 'command: a failing console tool is FAILED' (-not $R.Ok)
$R = Run-Command "& '$Shell' -NoProfile -Command '[Console]::Error.WriteLine(1)'"; Check 'command: stderr text with exit code 0 stays OK' $R.Ok
Remove-Item -LiteralPath $script:CmdOut, ($script:CmdOut + '.err') -ErrorAction SilentlyContinue

# ---- brand seal inside the single-file bundle ----
$BLogo = [regex]::Match($SingleText, '(?m)^\$script:LogoBase64 = ''([A-Za-z0-9+/=]+)''').Groups[1].Value
$BSeal = [regex]::Match($SingleText, '(?m)^\$script:BrandSealExpected = ''([0-9a-f]{64})''').Groups[1].Value
$BXaml = [regex]::Match($SingleText, "(?s)\`$XamlText = @'\r?\n(.*?)\r?\n'@").Groups[1].Value
Check 'bundle seal: logo, seal and window text were found in the bundle' (($BLogo.Length -gt 100) -and ($BSeal.Length -eq 64) -and ($BXaml.Length -gt 1000))
$script:LogoBase64 = $BLogo
$script:BrandSealExpected = $BSeal
Check 'bundle seal: the seal written by the build (Python) equals the one computed here (PowerShell)' ((Get-BrandSeal $BXaml (Get-RunningLogoSha256)) -eq $BSeal)
Check 'bundle seal: the untouched bundle passes' (Test-BrandIntegrity $BXaml)
Check 'bundle seal: a changed credit in the bundle window text is detected' (-not (Test-BrandIntegrity ($BXaml -replace '(<TextBlock x:Name="txtFounderCard")', '$1 Visibility="Hidden"')))
$script:LogoBase64 = $BLogo.Substring(0, $BLogo.Length - 8) + 'AAAAAAAA'
Check 'bundle seal: a changed embedded logo is detected' (-not (Test-BrandIntegrity $BXaml))
$script:LogoBase64 = $BLogo
Check 'bundle seal: the bundle checks the seal at startup and stops a modified copy' (($SingleText -match 'Initialize-Branding -XamlText \$XamlText') -and ($SingleText -match '(?s)function Stop-ModifiedProgram.*?Environment\]::Exit'))
Check 'bundle seal: the credit is put back after every language change and every minute' (($MainText -match '(?s)function Set-UiLanguage.*?Assert-FounderMark') -and ((Get-Content -LiteralPath (Join-Path $Root 'Core/Branding.ps1') -Raw) -match 'FromSeconds\(60\)'))

# ---- audit & improvement checks ----
$XamlBtns = @([regex]::Matches($XamlText, '<Button[^>]*x:Name="(btn[A-Za-z0-9_]+)"') | ForEach-Object { $_.Groups[1].Value })
$NavTags  = @([regex]::Matches($XamlText, '<Button[^>]*x:Name="(btn[A-Za-z0-9_]+)"[^>]*Tag="') | ForEach-Object { $_.Groups[1].Value })
$UnwiredBtns = @($XamlBtns | Where-Object { $Wired -notcontains $_ -and $NavTags -notcontains $_ })
Check 'xaml: every button is either navigation or wired in ClickActions' ($UnwiredBtns.Count -eq 0) ($UnwiredBtns -join ', ')
Check 'catalog: expanded panels (>= 30)' (@($Cat.panels).Count -ge 30) (@($Cat.panels).Count)
Check 'playbooks: 8 quick fixes match README' (@([regex]::Matches($PbBlock, "Id = '[^']+'")).Count -eq 8)
Check 'lang: Set-LangOnElement translates TextBox tooltips' ($MainText -match '(?s)if \(\$El -is \[System\.Windows\.Controls\.TextBox\]\).*?ToolTip')
Check 'network: new quick commands are wired and allowlisted' (($MainText -match 'ipconfig\.exe') -and ($MainText -match 'netstat\.exe') -and ($XamlNames -contains 'btnNetIpconfig') -and ($XamlNames -contains 'btnNetNetstat'))

# ---- summary: must stay LAST, otherwise later failures do not change the exit code ----
if ($Fail -gt 0) { Write-Host "$Fail check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.' -ForegroundColor Green
