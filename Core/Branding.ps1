# ==========================================================
# BRANDING, FOUNDER MARK AND SETTINGS HELPERS
#   - The user can set a display name and a logo (shown in the menu header, the window title and device reports).
#   - The FOUNDER mark (Eng. Yousef Ahmed, founder and programmer, with his logo) is fixed: it is set in code, shown on the
#     Settings page as a watermark and a credit card, and as a credit line under the menu. No setting, profile or safe mode
#     controls it. HONEST LIMIT: this is a PowerShell program; someone who edits the source can remove it. In the compiled
#     exe it cannot be changed from inside the program.
#   - Validation helpers for the Settings page (brand name, logo file, imported settings, start page, reset).
#
#   Dot-sourced by IT-HelpDeskPro.ps1 and inlined by build/bundle.py.
# ==========================================================

$script:FounderName = 'Eng. Yousef Ahmed'
$script:FounderRole = 'Founder and programmer'
$script:DefaultLogoBitmap = $null

$script:BrandNameMax   = 40
$script:BrandLogoMaxMB = 8
$script:BrandLogoExt   = @('.png', '.jpg', '.jpeg', '.bmp', '.gif', '.ico')

# ---------- pure helpers ----------

function Get-CleanBrandName {
    # Trim, drop control characters, collapse spaces, cut to the maximum length.
    param([string]$Name)
    $Clean = ([string]$Name -replace '[\p{Cc}\p{Cf}]', ' ') -replace '\s+', ' '
    $Clean = $Clean.Trim()
    if ($Clean.Length -gt $script:BrandNameMax) { $Clean = $Clean.Substring(0, $script:BrandNameMax).Trim() }
    return $Clean
}

function Test-BrandName {
    # '' when fine (empty means: use the default name), otherwise the problem in words.
    param([string]$Name)
    $Raw = ([string]$Name).Trim()
    if ($Raw.Length -gt $script:BrandNameMax) { return ('The display name is too long ({0} characters maximum).' -f $script:BrandNameMax) }
    if ($Raw -match '[<>&"]') { return 'The display name cannot contain the characters < > & ".' }
    return ''
}

function Test-BrandLogoFile {
    # '' when the file looks acceptable, otherwise the problem in words. (The image itself is decoded by the UI code.)
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return 'The logo file was not found.' }
    $Ext = [System.IO.Path]::GetExtension($Path).ToLowerInvariant()
    if ($script:BrandLogoExt -notcontains $Ext) { return ('Use a picture file ({0}).' -f ($script:BrandLogoExt -join ', ')) }
    $Size = (Get-Item -LiteralPath $Path).Length
    if ($Size -le 0) { return 'The logo file is empty.' }
    if ($Size -gt ($script:BrandLogoMaxMB * 1MB)) { return ('The logo file is larger than {0} MB.' -f $script:BrandLogoMaxMB) }
    return ''
}

function Test-StartPageValid {
    param([string]$Page, [string[]]$Known)
    return (-not [string]::IsNullOrWhiteSpace($Page) -and ($Known -contains $Page))
}

function ConvertTo-ValidSettings {
    # Takes settings read from a file and returns ONLY values that are safe: known keys, right type, in range.
    # SafeMode, BrandLogoFile, UpdateUrl and UpdateFolder are never imported (an imported file must not switch safe mode off,
    # point at a file, or send the program's updates to another server).
    # Returns @{ Values = <hashtable>; Skipped = <string[]> }.
    param($Imported, $Defaults)

    $Values  = @{}
    $Skipped = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Imported) { return @{ Values = $Values; Skipped = @() } }

    foreach ($Key in @($Defaults.Keys)) {
        if ($Key -eq 'SafeMode' -or $Key -eq 'BrandLogoFile' -or $Key -eq 'UpdateUrl' -or $Key -eq 'UpdateFolder') { continue }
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
                    'Language'          { if ($Text -eq 'en' -or $Text -eq 'ar') { $Value = $Text; $Ok = $true } }
                    'DefaultPingHost'   { if ($Text -match '^[A-Za-z0-9][A-Za-z0-9\.\-:_]{0,252}$') { $Value = $Text; $Ok = $true } }
                    'DefaultDnsHost'    { if ($Text -match '^[A-Za-z0-9][A-Za-z0-9\.\-:_]{0,252}$') { $Value = $Text; $Ok = $true } }
                    'UpdateMode'        { if (@('Notify', 'Automatic', 'Manual', 'Disabled') -contains $Text) { $Value = $Text; $Ok = $true } }
                    'StartPage'         { if ($Text -match '^[A-Za-z]{2,20}$') { $Value = $Text; $Ok = $true } }
                    'FavoriteFixes'     { if ($Text -match '^[A-Za-z0-9,\s]{0,200}$') { $Value = $Text; $Ok = $true } }
                    'BrandName'         { if ((Test-BrandName $Text) -eq '') { $Value = (Get-CleanBrandName $Text); $Ok = $true } }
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
    # Defaults, except what "Restore Defaults" must never undo: safe mode and the branding.
    param($Current, $Defaults)

    $New = $Defaults
    foreach ($Key in 'SafeMode', 'BrandName', 'BrandLogoFile') {
        if ($null -ne $Current -and $Current.Contains($Key)) { $New[$Key] = $Current[$Key] }
    }
    return $New
}

# ---------- logo files ----------

function Get-BrandLogoPath {
    return (Join-Path (Join-Path (Get-AppStoragePaths).Config 'Branding') 'brand-logo.png')
}

function Test-HasBrandLogo {
    if ([string]::IsNullOrWhiteSpace([string]$script:Settings.BrandLogoFile)) { return $false }
    return (Test-Path -LiteralPath (Get-BrandLogoPath) -PathType Leaf)
}

function Get-BrandLogoBase64 {
    if (-not (Test-HasBrandLogo)) { return '' }
    try { return [Convert]::ToBase64String([System.IO.File]::ReadAllBytes((Get-BrandLogoPath))) } catch { return '' }
}

function New-FrozenBitmapFromFile {
    param([string]$Path)
    $Bytes = [System.IO.File]::ReadAllBytes($Path)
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

function Set-BrandLogoFromFile {
    param([string]$Path)

    $Problem = Test-BrandLogoFile $Path
    if ($Problem) { Show-AppMessage $Problem 'Logo' 'Warning'; return $false }

    try {
        $Source = New-FrozenBitmapFromFile $Path
        if ($Source.PixelWidth -lt 16 -or $Source.PixelHeight -lt 16) { Show-AppMessage 'The picture is too small (16 x 16 pixels minimum).' 'Logo' 'Warning'; return $false }

        $Out = $Source
        $Big = [math]::Max($Source.PixelWidth, $Source.PixelHeight)
        if ($Big -gt 256) {
            $Scale = 256.0 / $Big
            $Out = New-Object System.Windows.Media.Imaging.TransformedBitmap
            $Out.BeginInit()
            $Out.Source = $Source
            $Out.Transform = New-Object System.Windows.Media.ScaleTransform($Scale, $Scale)
            $Out.EndInit()
        }

        $Target = Get-BrandLogoPath
        $Dir = Split-Path -Parent $Target
        if (-not (Test-Path -LiteralPath $Dir)) { [void](New-Item -ItemType Directory -Path $Dir -Force) }

        $Temp = $Target + '.tmp'
        $Encoder = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
        $Encoder.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($Out))
        $Stream = [System.IO.File]::Create($Temp)
        try { $Encoder.Save($Stream) } finally { $Stream.Dispose() }
        Move-Item -LiteralPath $Temp -Destination $Target -Force

        $script:Settings.BrandLogoFile = 'brand-logo.png'
        Save-AppSettings -Settings $script:Settings
        Write-AppLog -Source 'Settings' -Message 'Brand logo changed.'
        Update-BrandUi
        return $true
    }
    catch {
        Show-AppMessage ('That file could not be used as a logo: ' + $_.Exception.Message) 'Logo' 'Warning'
        return $false
    }
}

function Select-BrandLogo {
    $Dialog = New-Object Microsoft.Win32.OpenFileDialog
    $Dialog.Filter = 'Pictures (*.png;*.jpg;*.jpeg;*.bmp;*.gif;*.ico)|*.png;*.jpg;*.jpeg;*.bmp;*.gif;*.ico'
    if ($Dialog.ShowDialog() -ne $true) { return }
    if (Set-BrandLogoFromFile $Dialog.FileName) { Set-Status 'Logo changed.' }
}

function Reset-BrandLogo {
    try {
        $Path = Get-BrandLogoPath
        if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue }
        $script:Settings.BrandLogoFile = ''
        Save-AppSettings -Settings $script:Settings
        Update-BrandUi
        Set-Status 'The default logo is back.'
    }
    catch { Show-AppMessage ('Could not reset the logo: ' + $_.Exception.Message) 'Logo' 'Warning' }
}

# ---------- apply to the window ----------

function Update-BrandUi {
    $Name = Get-CleanBrandName ([string]$script:Settings.BrandName)

    if ($script:UI.ContainsKey('txtBrandTitle')) {
        if ($Name.Length -gt 0) { $script:UI.txtBrandTitle.Text = $Name } else { $script:UI.txtBrandTitle.Text = 'IT HELP DESK PRO' }
    }
    if ($null -ne $script:Window) {
        if ($Name.Length -gt 0) { $script:Window.Title = $Name + ' - IT Help Desk Pro' } else { $script:Window.Title = 'IT Help Desk Pro' }
    }

    $Logo = $script:DefaultLogoBitmap
    if (Test-HasBrandLogo) { try { $Logo = New-FrozenBitmapFromFile (Get-BrandLogoPath) } catch { $Logo = $script:DefaultLogoBitmap } }

    if ($script:UI.ContainsKey('imgLogo') -and $null -ne $Logo) { $script:UI.imgLogo.Source = $Logo }
    if ($script:UI.ContainsKey('imgBrandPreview') -and $null -ne $Logo) { $script:UI.imgBrandPreview.Source = $Logo }
}

function Assert-FounderMark {
    # Fixed content: set from code every time, so no setting, profile or safe mode can hide or change it.
    $Hidden = [System.Windows.Visibility]::Visible

    if ($script:UI.ContainsKey('txtFounderCredit')) {
        $script:UI.txtFounderCredit.Text = ('Created by {0}' -f $script:FounderName)
        $script:UI.txtFounderCredit.Visibility = $Hidden
    }
    if ($script:UI.ContainsKey('txtFounderCard')) {
        $script:UI.txtFounderCard.Text = ('{0}: {1}' -f $script:FounderRole, $script:FounderName)
        $script:UI.txtFounderCard.Visibility = $Hidden
    }
    foreach ($Name in 'imgFounderMark', 'imgFounderWatermark') {
        if ($script:UI.ContainsKey($Name)) {
            if ($null -ne $script:DefaultLogoBitmap) { $script:UI[$Name].Source = $script:DefaultLogoBitmap }
            $script:UI[$Name].Visibility = $Hidden
        }
    }
    if ($script:UI.ContainsKey('imgFounderWatermark')) { $script:UI.imgFounderWatermark.Opacity = 0.10 }
    if ($script:UI.ContainsKey('cardFounder')) { $script:UI.cardFounder.Visibility = $Hidden }
}

function Initialize-Branding {
    # Called once after the built-in logo was loaded into the menu header.
    if ($script:UI.ContainsKey('imgLogo')) { $script:DefaultLogoBitmap = $script:UI.imgLogo.Source }
    Assert-FounderMark
    Update-BrandUi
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
        Update-BrandUi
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
    foreach ($Tag in @($script:NavButtons.Keys | Where-Object { $_ -ne 'Settings' -and $_ -ne 'Access' } | Sort-Object)) {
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

    $Profile = 'Professional'
    if ($null -ne $script:AccessPolicy) { $Profile = [string]$script:AccessPolicy.ActiveProfile }

    $script:UI.txtSafeStatus.Text = ('Safe mode: {0}.  Access profile: {1}.' -f $Safe, $Profile)
}
