# ==========================================================
# LOCKED BRANDING, FOUNDER CREDIT AND SETTINGS HELPERS
#   The program name, the logo and the founder credit (Eng. Yousef Ahmed, founder and programmer) are FIXED.
#   They are not settings, not read from a file next to the program, and no page can change them. Only the person who
#   builds the exe changes them, here in the source, and then runs build\bundle.py, which writes the new "seal".
#   At startup the program recomputes the seal from what it actually contains (name, credit text, logo bytes and the
#   credit elements in the window file). If it does not match, the program refuses to start. While it runs, the credit
#   is put back every minute and when the language or the page changes.
#
#   HONEST LIMIT: this is PowerShell. Anyone who can edit the script text (or unpack the exe) AND recompute the seal can
#   remove the lock. It stops casual and accidental changes and any change made without understanding this file.
#   Real protection against a skilled person is a code-signed exe (docs\CODE-SIGNING.md): the change is then visible to
#   Windows. See docs\BRANDING-LOCK.md.
#
#   Dot-sourced by IT-HelpDeskPro.ps1 and inlined by build/bundle.py.
# ==========================================================

$script:FounderName = 'Eng. Yousef Ahmed'
$script:FounderRole = 'Founder and programmer'
$script:BrandDisplayName = 'IT HELP DESK PRO'
$script:BrandWindowTitle  = 'IT Help Desk Pro'
$script:DefaultLogoBitmap = $null
$script:BrandSealExpected = $null   # single-file build: filled by build/bundle.py; source mode: Core\BrandSeal.txt
$script:FounderElements   = @('cardFounder', 'imgFounderMark', 'imgFounderWatermark', 'txtFounderCard', 'txtFounderCredit')


# ---------- pure helpers ----------

function Test-StartPageValid {
    param([string]$Page, [string[]]$Known)
    return (-not [string]::IsNullOrWhiteSpace($Page) -and ($Known -contains $Page))
}

function ConvertTo-ValidSettings {
    # Takes settings read from a file and returns ONLY values that are safe: known keys, right type, in range.
    # SafeMode, UpdateUrl and UpdateFolder are never imported (an imported file must not switch safe mode off
    # or send the program's updates to another server).
    # Returns @{ Values = <hashtable>; Skipped = <string[]> }.
    param($Imported, $Defaults)

    $Values  = @{}
    $Skipped = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Imported) { return @{ Values = $Values; Skipped = @() } }

    foreach ($Key in @($Defaults.Keys)) {
        if ($Key -eq 'SafeMode' -or $Key -eq 'UpdateUrl' -or $Key -eq 'UpdateFolder') { continue }
        $Prop = $Imported.PSObject.Properties[$Key]
        if ($null -eq $Prop) { continue }

        $Raw = $Prop.Value
        $Default = $Defaults[$Key]
        $Ok = $false
        $Value = $null

        try {
            if ($Default -is [bool]) {
                if ($Raw -is [bool]) { $Value = $Raw; $Ok = $true }
                elseif ([string]$Raw -match '^(true|false)$') { $Value = [System.Convert]::ToBoolean([string]$Raw); $Ok = $true }
            }
            elseif ($Default -is [int]) {
                $N = 0
                if ([int]::TryParse([string]$Raw, [ref]$N) -and $N -ge 1 -and $N -le 3650) { $Value = $N; $Ok = $true }
            }
            else {
                $Text = ([string]$Raw).Trim()
                switch ($Key) {
                    'Theme'             { if ($Text -eq 'Dark' -or $Text -eq 'Light') { $Value = $Text; $Ok = $true } }
                    'Language'          { if ($Text -eq 'en' -or $Text -eq 'ar') { $Value = $Text; $Ok = $true } }
                    'DefaultPingHost'   { if ($Text -match '^[A-Za-z0-9][A-Za-z0-9\.\-:_]{0,252}$') { $Value = $Text; $Ok = $true } }
                    'DefaultDnsHost'    { if ($Text -match '^[A-Za-z0-9][A-Za-z0-9\.\-:_]{0,252}$') { $Value = $Text; $Ok = $true } }
                    'UpdateMode'        { if (@('Notify', 'Automatic', 'Manual', 'Disabled') -contains $Text) { $Value = $Text; $Ok = $true } }
                    'StartPage'         { if ($Text -match '^[A-Za-z]{2,20}$') { $Value = $Text; $Ok = $true } }
                    'FavoriteFixes'     { if ($Text -match '^[A-Za-z0-9,\s]{0,200}$') { $Value = $Text; $Ok = $true } }
                    default             { if ($Text.Length -le 260 -and $Text -notmatch '[\p{Cc}<>|"*?]') { $Value = $Text; $Ok = $true } }
                }
            }
        }
        catch { $Ok = $false }

        if ($Ok) { $Values[$Key] = $Value } else { $Skipped.Add($Key) }
    }

    return @{ Values = $Values; Skipped = $Skipped.ToArray() }
}

function Get-ResetSettings {
    # Defaults, except what "Restore Defaults" must never undo: safe mode.
    param($Current, $Defaults)

    $New = $Defaults
    foreach ($Key in 'SafeMode') {
        if ($null -ne $Current -and $Current.Contains($Key)) { $New[$Key] = $Current[$Key] }
    }
    return $New
}

# ---------- settings page actions ----------

function Open-LogsFolder {
    $Dir = (Get-AppStoragePaths).Logs
    if (Test-Path -LiteralPath $Dir) { Open-PathExternal $Dir } else { Show-AppMessage 'There is no log folder yet.' 'Logs' 'Information' }
}

function Import-AppSettingsFile {
    $Dialog = New-Object Microsoft.Win32.OpenFileDialog
    $Dialog.Filter = 'Settings file (*.json)|*.json'
    if ($Dialog.ShowDialog() -ne $true) { return }

    try {
        $Raw = Get-Content -LiteralPath $Dialog.FileName -Raw -Encoding UTF8 -ErrorAction Stop
        $Parsed = ConvertFrom-Json -InputObject $Raw -ErrorAction Stop
        $Result = ConvertTo-ValidSettings $Parsed (Get-AppDefaultSettings)

        if ($Result.Values.Count -eq 0) { Show-AppMessage 'No valid settings were found in that file. Nothing was changed.' 'Import settings' 'Warning'; return }

        if (-not (Confirm-AppAction ("Import {0} setting(s) from this file? Safe mode and the logo are not imported." -f $Result.Values.Count) 'Import settings' -Force)) { return }

        foreach ($Key in @($Result.Values.Keys)) { $script:Settings[$Key] = $Result.Values[$Key] }
        Save-AppSettings -Settings $script:Settings
        Show-SettingsPage
        Set-UiLanguage ([string]$script:Settings.Language)

        $Note = ''
        if ($Result.Skipped.Count -gt 0) { $Note = ' Skipped (invalid): ' + ($Result.Skipped -join ', ') + '.' }
        Set-Status ('{0} setting(s) imported.{1}' -f $Result.Values.Count, $Note)
    }
    catch { Show-AppMessage ('Import failed. Nothing was changed.' + "`n" + $_.Exception.Message) 'Import settings' 'Error' }
}

function Update-StartPageChoices {
    if (-not $script:UI.ContainsKey('cmbStartPage')) { return }

    $Box = $script:UI.cmbStartPage
    $Box.Items.Clear()

    $Current = [string]$script:Settings.StartPage
    foreach ($Tag in @($script:NavButtons.Keys | Where-Object { $_ -ne 'Settings' } | Sort-Object)) {
        if (Test-PageBlockedBySafeMode $Tag) { continue }
        $Item = New-Object System.Windows.Controls.ComboBoxItem
        $Item.Content = [string]$script:NavButtons[$Tag].Content
        $Item.Tag = $Tag
        [void]$Box.Items.Add($Item)
        if ($Tag -eq $Current) { $Box.SelectedItem = $Item }
    }
    if ($null -eq $Box.SelectedItem -and $Box.Items.Count -gt 0) { $Box.SelectedIndex = 0 }
}

function Get-StartPage {
    # The configured start page when it still exists and is not hidden for this mode or profile, else the Dashboard.
    $Page = [string]$script:Settings.StartPage
    if ($Page -eq 'Dashboard' -or -not $script:Pages.ContainsKey($Page)) { return 'Dashboard' }
    if (Test-PageBlockedBySafeMode $Page) { return 'Dashboard' }
    return $Page
}

function Update-SafeStatusText {
    if (-not $script:UI.ContainsKey('txtSafeStatus')) { return }

    $Safe = 'OFF'
    if (Test-SafeModeLocked) { $Safe = 'ON (locked by safe-mode.flag next to the program)' }
    elseif (Test-SafeModeActive) { $Safe = 'ON' }

    $script:UI.txtSafeStatus.Text = ('Safe mode: {0}.' -f $Safe)
}

# ---------- the seal ----------

function Get-FounderTagText {
    # The opening tags of the founder elements in the window file, whitespace collapsed, sorted by element name.
    param([string]$XamlText)

    $Found = @{}
    foreach ($M in [regex]::Matches($XamlText, '<[A-Za-z]+\s[^>]*?x:Name="(cardFounder|imgFounderMark|imgFounderWatermark|txtFounderCard|txtFounderCredit|txtBrandTitle)"[^>]*>')) {
        $Found[$M.Groups[1].Value] = ([regex]::Replace($M.Value, '\s+', ' ')).Trim()
    }

    $Names = [string[]]@($Found.Keys)
    [System.Array]::Sort($Names, [System.StringComparer]::Ordinal)
    $Lines = New-Object System.Collections.Generic.List[string]
    foreach ($Name in $Names) { $Lines.Add($Found[$Name]) }
    return ($Lines -join '|')
}

function Get-BrandSealText {
    param([string]$XamlText, [string]$LogoSha256)
    return ('v1|{0}|{1}|{2}|{3}|{4}|{5}' -f $script:FounderName, $script:FounderRole, $script:BrandDisplayName, $script:BrandWindowTitle, $LogoSha256, (Get-FounderTagText $XamlText))
}

function Get-BytesSha256 {
    param([byte[]]$Bytes)
    $Sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([System.BitConverter]::ToString($Sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() } finally { $Sha.Dispose() }
}

function Get-BrandSeal {
    param([string]$XamlText, [string]$LogoSha256)
    $Utf8 = New-Object System.Text.UTF8Encoding($false)
    return (Get-BytesSha256 ($Utf8.GetBytes((Get-BrandSealText $XamlText $LogoSha256))))
}

function Get-RunningLogoSha256 {
    # Single-file build: the logo is inside the script. Source mode: Assets\Logo.png next to the script.
    if (-not [string]::IsNullOrEmpty([string]$script:LogoBase64)) {
        try { return (Get-BytesSha256 ([Convert]::FromBase64String([string]$script:LogoBase64))) } catch { return '' }
    }
    $P = Join-Path $script:AppRoot 'Assets\Logo.png'
    if (Test-Path -LiteralPath $P -PathType Leaf) { try { return (Get-BytesSha256 ([System.IO.File]::ReadAllBytes($P))) } catch { return '' } }
    return ''
}

function Get-ExpectedBrandSeal {
    if (-not [string]::IsNullOrWhiteSpace([string]$script:BrandSealExpected)) { return ([string]$script:BrandSealExpected).Trim().ToLowerInvariant() }
    $F = Join-Path $script:AppRoot 'Core\BrandSeal.txt'
    if (Test-Path -LiteralPath $F -PathType Leaf) { try { return ([System.IO.File]::ReadAllText($F)).Trim().ToLowerInvariant() } catch { } }
    return ''
}

function Test-BrandIntegrity {
    # $true when name, credit, logo and the credit elements are exactly what the build sealed.
    param([string]$XamlText)

    $Expected = Get-ExpectedBrandSeal
    if ($Expected.Length -ne 64) { return $false }
    $Logo = Get-RunningLogoSha256
    if ($Logo.Length -ne 64) { return $false }
    return ((Get-BrandSeal $XamlText $Logo) -eq $Expected)
}

function Stop-ModifiedProgram {
    $Msg = "This copy of IT Help Desk Pro was modified (name, logo or founder credit).`n`nIt will not run. Get the original program from its author, Eng. Yousef Ahmed."
    try { Write-AppLog -Level ERROR -Source 'Brand' -Message 'Brand integrity check failed. The program stopped.' } catch { }
    try { [void][System.Windows.MessageBox]::Show($Msg, 'IT Help Desk Pro', 'OK', 'Error') } catch { }
    [Environment]::Exit(1)
}

# ---------- apply to the window ----------

function New-FrozenBitmapFromBase64 {
    param([string]$Base64)
    $Bytes = [Convert]::FromBase64String($Base64)
    $Stream = New-Object System.IO.MemoryStream (, $Bytes)
    try {
        $Bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $Bmp.BeginInit()
        $Bmp.StreamSource = $Stream
        $Bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $Bmp.EndInit()
        $Bmp.Freeze()
        return $Bmp
    }
    finally { $Stream.Dispose() }
}

function Assert-FounderMark {
    # Fixed content, set from code every time. Also puts the name and the logo back.
    $Vis = [System.Windows.Visibility]::Visible

    if ($script:UI.ContainsKey('txtBrandTitle')) { $script:UI.txtBrandTitle.Text = $script:BrandDisplayName; $script:UI.txtBrandTitle.Visibility = $Vis }
    if ($null -ne $script:Window) { $script:Window.Title = $script:BrandWindowTitle }
    if ($script:UI.ContainsKey('imgLogo') -and $null -ne $script:DefaultLogoBitmap) { $script:UI.imgLogo.Source = $script:DefaultLogoBitmap; $script:UI.imgLogo.Visibility = $Vis }

    if ($script:UI.ContainsKey('txtFounderCredit')) {
        $script:UI.txtFounderCredit.Text = ('Created by {0}' -f $script:FounderName)
        $script:UI.txtFounderCredit.Visibility = $Vis
        $script:UI.txtFounderCredit.Opacity = 1
    }
    if ($script:UI.ContainsKey('txtFounderCard')) {
        $script:UI.txtFounderCard.Text = ('{0}: {1}' -f $script:FounderRole, $script:FounderName)
        $script:UI.txtFounderCard.Visibility = $Vis
        $script:UI.txtFounderCard.Opacity = 1
    }
    foreach ($Name in 'imgFounderMark', 'imgFounderWatermark') {
        if ($script:UI.ContainsKey($Name)) {
            if ($null -ne $script:DefaultLogoBitmap) { $script:UI[$Name].Source = $script:DefaultLogoBitmap }
            $script:UI[$Name].Visibility = $Vis
        }
    }
    if ($script:UI.ContainsKey('imgFounderWatermark')) { $script:UI.imgFounderWatermark.Opacity = 0.10 }
    if ($script:UI.ContainsKey('cardFounder')) { $script:UI.cardFounder.Visibility = $Vis; $script:UI.cardFounder.Opacity = 1 }
}

function Initialize-Branding {
    # Called once after the built-in logo was loaded into the menu header. Refuses to start a modified copy.
    param([string]$XamlText)

    if ($script:UI.ContainsKey('imgLogo')) { $script:DefaultLogoBitmap = $script:UI.imgLogo.Source }

    $Missing = @($script:FounderElements | Where-Object { -not $script:UI.ContainsKey($_) })
    if ($Missing.Count -gt 0 -or $null -eq $script:DefaultLogoBitmap) { Stop-ModifiedProgram }
    if (-not (Test-BrandIntegrity $XamlText)) { Stop-ModifiedProgram }

    $script:BrandXamlText = $XamlText
    Assert-FounderMark

    # While the program runs: check again every minute (put the credit back; stop if the seal no longer matches).
    $script:BrandTimer = New-Object System.Windows.Threading.DispatcherTimer
    $script:BrandTimer.Interval = [TimeSpan]::FromSeconds(60)
    $script:BrandTimer.Add_Tick({
        try {
            Assert-FounderMark
            if (-not (Test-BrandIntegrity $script:BrandXamlText)) { Stop-ModifiedProgram }
        } catch { }
    })
    $script:BrandTimer.Start()
}
