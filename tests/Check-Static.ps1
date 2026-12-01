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
foreach ($F in Get-ChildItem -LiteralPath $Root -Recurse -Include *.ps1) {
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
foreach ($M in 'NavTools', 'AdminTools', 'SafeMode', 'BuiltinCommands', 'AccessControl', 'Branding', 'Updates') {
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
Check 'Core/BuiltinCommands.json is valid and is a list' ((Get-Content -LiteralPath (Join-Path $Root 'Core/BuiltinCommands.json') -Raw | ConvertFrom-Json -NoEnumerate) -is [array])

# ---- Network page: Tools + Scanner panes ----
$NetNeed = @('paneNetTools', 'paneNetScanner', 'btnNetTabTools', 'btnNetTabScanner', 'txtScanRange', 'btnScanRun', 'btnPortCheck', 'btnSpeedTest', 'txtScanOutput')
$NetMissing = @($NetNeed | Where-Object { $XamlNames -notcontains $_ })
Check 'network page: tool and scanner panes and tab buttons exist' ($NetMissing.Count -eq 0) ($NetMissing -join ', ')
Check 'network page: no separate Scanner page or nav button left' (($XamlText -notmatch 'x:Name="pageScanner"') -and ($XamlText -notmatch 'Tag="Scanner"') -and ($MainText -notmatch "'Scanner',\s*'Hardware'"))
$NetPage = [regex]::Match($XamlText, '(?s)<Grid x:Name="pageNetwork".*?\n                </Grid>\r?\n').Value
Check 'network page: scanner pane is inside the Network page' ($NetPage -match 'paneNetScanner' -and $NetPage -match 'txtScanRange')

# ---- Admin & Access: owner password, profiles, language button ----
. (Join-Path $Root 'Core/AccessControl.ps1')
$Rec = New-PasswordRecord 'correct horse battery'
$Rec2 = New-PasswordRecord 'correct horse battery'
Check 'access: right password is accepted' (Test-PasswordRecord $Rec 'correct horse battery')
Check 'access: wrong, empty and near passwords are refused' (-not (Test-PasswordRecord $Rec 'wrong') -and -not (Test-PasswordRecord $Rec '') -and -not (Test-PasswordRecord $Rec 'correct horse batterY'))
Check 'access: same password gets a different salt and hash each time' ($Rec.Salt -ne $Rec2.Salt -and $Rec.Hash -ne $Rec2.Hash)
Check 'access: record holds no plain text' (($Rec | ConvertTo-Json) -notmatch 'correct horse')
Check 'access: broken or missing record is refused' (-not (Test-PasswordRecord $null 'x') -and -not (Test-PasswordRecord ([pscustomobject]@{ Salt = '!!'; Hash = '??'; Iterations = 100000 }) 'x'))
$Def = ConvertTo-AccessPolicy ''
Check 'access: empty policy has no owner and the 3 default profiles' ($null -eq $Def.Owner -and $Def.Profiles.Count -eq 3 -and $Def.ActiveProfile -eq 'Professional')
$Js = ConvertTo-AccessPolicyJson ([pscustomobject]@{ Owner = $Rec; ActiveProfile = 'Beginner'; Profiles = @(Get-DefaultAccessProfiles) })
$Rt = ConvertTo-AccessPolicy $Js
Check 'access: policy JSON round trip keeps owner, active profile and pages' ($Rt.Owner.Hash -eq $Rec.Hash -and $Rt.ActiveProfile -eq 'Beginner' -and (@((Get-AccessProfile $Rt 'Beginner').Pages) -contains 'Printers') -and (Test-PasswordRecord $Rt.Owner 'correct horse battery'))
Check 'access: bad JSON gives the default policy' ((ConvertTo-AccessPolicy '{not json').Profiles.Count -eq 3)
$Single = ConvertTo-AccessPolicy '{"Profiles":[{"Name":"Solo","Pages":"Fixes"}],"ActiveProfile":"Nope"}'
Check 'access: single page string becomes a list, unknown active profile falls back, Professional is always kept' ((@((Get-AccessProfile $Single 'Solo').Pages) -join ',') -eq 'Fixes' -and $Single.ActiveProfile -eq 'Professional' -and $null -ne (Get-AccessProfile $Single 'Professional'))
Check 'access: Professional is forced to allow everything' (Test-ProfileAllowsAll (Get-AccessProfile (ConvertTo-AccessPolicy '{"Profiles":[{"Name":"Professional","Pages":["Fixes"]}]}') 'Professional'))
$Beg = Get-AccessProfile $Def 'Beginner'
Check 'access: Beginner sees Dashboard and Fixes, not Tweaks, Commands or Security' ((Test-ProfileAllowsPage $Beg 'Dashboard') -and (Test-ProfileAllowsPage $Beg 'Fixes') -and -not (Test-ProfileAllowsPage $Beg 'Tweaks') -and -not (Test-ProfileAllowsPage $Beg 'Commands') -and -not (Test-ProfileAllowsPage $Beg 'Security'))
Check 'access: Admin & Access is never decided by a profile' (Test-ProfileAllowsPage $Beg 'Access')
Check 'access: Work hides only the 3 advanced pages' ((@($script:AccessPageList | Where-Object { -not (Test-ProfileAllowsPage (Get-AccessProfile $Def 'Work') $_) }) -join ',') -eq 'Tweaks,Optimizer,Commands')
$Bund = ConvertTo-AccessPolicy $Js
$Same = ConvertTo-AccessPolicy (ConvertTo-AccessPolicyJson ([pscustomobject]@{ Owner = $Rec; ActiveProfile = 'Work'; Profiles = @(Get-DefaultAccessProfiles) }))
$Other = ConvertTo-AccessPolicy (ConvertTo-AccessPolicyJson ([pscustomobject]@{ Owner = (New-PasswordRecord 'stranger password'); ActiveProfile = 'Professional'; Profiles = @(Get-DefaultAccessProfiles) }))
Check 'access: local file with the same owner as the built-in policy is used' ((Resolve-AccessPolicy $Bund $Same).ActiveProfile -eq 'Work')
Check 'access: local file with another owner is ignored when the exe carries an owner' ((Resolve-AccessPolicy $Bund $Other).Owner.Hash -eq $Rec.Hash -and (Resolve-AccessPolicy $Bund $Other).ActiveProfile -eq 'Beginner')
Check 'access: without a built-in owner the local policy is used' ((Resolve-AccessPolicy $Def $Other).Owner.Hash -eq $Other.Owner.Hash)
# safe mode and profile together
$script:Settings = @{ SafeMode = $false }
$script:AppRoot = ''
$script:AccessPolicy = $Bund
Check 'access: active profile hides pages through the safe-mode check' ((Test-PageBlockedBySafeMode 'Tweaks') -and -not (Test-PageBlockedBySafeMode 'Fixes') -and -not (Test-PageBlockedBySafeMode 'Access'))
$script:AccessPolicy = $Def
Check 'access: Professional alone blocks nothing' (-not (Test-PageBlockedBySafeMode 'Tweaks') -and -not (Test-PageBlockedBySafeMode 'Commands'))
$script:Settings = @{ SafeMode = $true }
$script:AccessPolicy = $Same
Check 'access: safe mode and Work profile together' ((Test-PageBlockedBySafeMode 'Commands') -and -not (Test-PageBlockedBySafeMode 'Network'))
$script:Settings = @{ SafeMode = $false }
$script:AccessPolicy = $null
Check 'access: no policy blocks nothing' (-not (Test-PageBlockedBySafeMode 'Tweaks'))
Check 'access: language button, access page and nav button exist in the window file' (($XamlNames -contains 'btnLangToggle') -and ($XamlNames -contains 'pageAccess') -and ($XamlNames -contains 'btnAccess') -and ($XamlNames -contains 'dgAccessProfiles') -and ($XamlNames -contains 'wpAccessPages'))
$AccessCtl = [regex]::Match($XamlText, '(?s)x:Name="pageAccess".*?<!-- SETTINGS -->').Value
Check 'access: page has no password box or secret field' ($AccessCtl -notmatch 'PasswordBox')
Check 'Core/AccessPolicy.json default is valid and holds no owner' ((ConvertTo-AccessPolicy (Get-Content -LiteralPath (Join-Path $Root 'Core/AccessPolicy.json') -Raw)).Owner -eq $null)

# ---- settings page rebuild: branding, founder mark, import, reset ----
. (Join-Path $Root 'Core/Storage.ps1')
. (Join-Path $Root 'Core/Branding.ps1')
$SetPage = [regex]::Match($XamlText, '(?s)x:Name="pageSettings".*?(?=\r?\n            </Grid>)').Value
foreach ($N in 'txtBrandName', 'btnBrandLogo', 'btnBrandLogoReset', 'imgBrandPreview', 'cmbStartPage', 'btnImportSettings', 'btnOpenLogs', 'txtSafeStatus', 'imgFounderWatermark', 'imgFounderMark', 'txtFounderCard', 'cardFounder', 'txtBrandTitle', 'txtFounderCredit') {
    Check "settings: window has $N" ($XamlNames -contains $N)
}
Check 'settings: founder watermark is not clickable, not bound to any setting' (($SetPage -match 'x:Name="imgFounderWatermark"[^>]*IsHitTestVisible="False"') -and ($SetPage -notmatch 'Binding'))
$Branding = Get-Content -LiteralPath (Join-Path $Root 'Core/Branding.ps1') -Raw -Encoding UTF8
Check 'settings: founder name is fixed in code, not read from settings' (($Branding -match "FounderName = 'Eng. Yousef Ahmed'") -and ($Branding -notmatch 'Settings\.Founder'))
$Defs = Get-AppDefaultSettings
Check 'settings: founder is not a setting' (-not ($Defs.Keys -match 'Founder'))
Check 'settings: new defaults exist' (($Defs.StartPage -eq 'Dashboard') -and ($Defs.BrandName -eq '') -and ($Defs.BrandLogoFile -eq ''))
Check 'brand: name is trimmed and capped' ((Get-CleanBrandName ("  Acme`tCorp  ")) -eq 'Acme Corp' -and (Get-CleanBrandName ('x' * 100)).Length -eq 40)
Check 'brand: bad names are refused' ((Test-BrandName ('x' * 41)) -ne '' -and (Test-BrandName 'a<b') -ne '' -and (Test-BrandName 'Acme IT') -eq '' -and (Test-BrandName '') -eq '')
Check 'brand: logo file checks' ((Test-BrandLogoFile '/nonexistent/x.png') -ne '' -and (Test-BrandLogoFile (Join-Path $Root 'Core/Lang.ar.json')) -ne '')
$Imp = '{"ConfirmActions":false,"LogRetentionDays":"99999","DefaultPingHost":"bad host!","DefaultDnsHost":"example.com","Language":"ar","SafeMode":false,"BrandLogoFile":"C:\\x.png","BrandName":"Acme","Unknown":1,"StartPage":"Network"}' | ConvertFrom-Json
$Res = ConvertTo-ValidSettings $Imp $Defs
Check 'import: valid values are kept' (($Res.Values.ConfirmActions -eq $false) -and ($Res.Values.DefaultDnsHost -eq 'example.com') -and ($Res.Values.Language -eq 'ar') -and ($Res.Values.BrandName -eq 'Acme') -and ($Res.Values.StartPage -eq 'Network'))
Check 'import: invalid values are skipped' (($Res.Skipped -contains 'LogRetentionDays') -and ($Res.Skipped -contains 'DefaultPingHost') -and -not $Res.Values.ContainsKey('LogRetentionDays'))
Check 'import: never imports SafeMode, logo path or unknown keys' (-not $Res.Values.ContainsKey('SafeMode') -and -not $Res.Values.ContainsKey('BrandLogoFile') -and -not $Res.Values.ContainsKey('Unknown'))
$Cur = Get-AppDefaultSettings; $Cur.SafeMode = $true; $Cur.BrandName = 'Acme'; $Cur.BrandLogoFile = 'brand-logo.png'; $Cur.Language = 'ar'; $Cur.LogRetentionDays = 7
$Rst = Get-ResetSettings $Cur (Get-AppDefaultSettings)
Check 'reset: keeps safe mode and branding, resets the rest' (($Rst.SafeMode -eq $true) -and ($Rst.BrandName -eq 'Acme') -and ($Rst.BrandLogoFile -eq 'brand-logo.png') -and ($Rst.Language -eq 'en') -and ($Rst.LogRetentionDays -eq 30))
$MainText = Get-Content -LiteralPath (Join-Path $Root 'IT-HelpDeskPro.ps1') -Raw -Encoding UTF8
Check 'settings: founder mark is re-applied at startup and on the Settings page' (($MainText -match 'Initialize-Branding') -and ($MainText -match '(?s)function Show-SettingsPage.*?Assert-FounderMark') -and ($MainText -match '(?s)function Save-SettingsFromUI.*?Assert-FounderMark'))
Check 'settings: Save validates the brand name and the Reset keeps safe mode' (($MainText -match 'Test-BrandName') -and ($MainText -match 'Get-ResetSettings'))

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
$Py = Get-Command python3 -ErrorAction SilentlyContinue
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

if ($Fail -gt 0) { Write-Host "$Fail check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.' -ForegroundColor Green
