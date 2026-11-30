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
foreach ($M in 'NavTools', 'AdminTools', 'SafeMode', 'BuiltinCommands') {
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

if ($Fail -gt 0) { Write-Host "$Fail check(s) failed." -ForegroundColor Red; exit 1 }
Write-Host 'All checks passed.' -ForegroundColor Green
