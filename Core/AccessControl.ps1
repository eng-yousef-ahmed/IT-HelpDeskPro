# ==========================================================
# ADMIN & ACCESS CONTROL (owner only)
#   - One page, "Admin & Access", opens only with the OWNER PASSWORD. The password is set inside the program on
#     first use (typed in a dialog, never stored in plain text): only a salted PBKDF2 hash is kept.
#   - Access profiles decide which pages a user sees (for example Professional / Work / Beginner). They are applied
#     on top of safe mode: a page hidden by either one is hidden.
#   - The owner can export the policy (hash + profiles) to Core\AccessPolicy.json; build/bundle.py inlines it into the
#     exe, so a program given to someone else already carries the owner's lock and nobody else can set their own.
#
#   HONEST LIMITS: this is a convenience lock, not a security boundary. Someone with Administrator rights on the PC can
#   edit or delete the files in the Data folder, run the .ps1 source with their own copy of Core\, or use other tools.
#   Give people the compiled exe built with your AccessPolicy.json, never the source folder.
#
#   Dot-sourced by IT-HelpDeskPro.ps1 and inlined by build/bundle.py.
# ==========================================================

$script:AccessPolicyJson = $null      # filled by the single-file build from Core\AccessPolicy.json
$script:AccessPolicy     = $null
$script:AccessUnlocked   = $false
$script:AccessFailCount  = 0
$script:AccessLockUntil  = [datetime]::MinValue

$script:AccessIterations = 100000

# Pages a profile can allow (nav tags). Dashboard is always allowed; the Access page is gated by the password only.
$script:AccessPageList = @('Fixes', 'Log', 'Remote', 'Diagnostics', 'Network', 'Printers', 'Hardware', 'AD', 'Maintenance', 'Security', 'Programs', 'Reports', 'Settings', 'Tweaks', 'Optimizer', 'Commands')

# ---------- password hashing (pure logic) ----------

function New-PasswordRecord {
    param([string]$Password)

    $Salt = New-Object byte[] 16
    $Rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $Rng.GetBytes($Salt) } finally { $Rng.Dispose() }

    $Kdf = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Password, $Salt, $script:AccessIterations)
    try { $Hash = $Kdf.GetBytes(32) } finally { $Kdf.Dispose() }

    return [pscustomobject]@{ Salt = [Convert]::ToBase64String($Salt); Hash = [Convert]::ToBase64String($Hash); Iterations = $script:AccessIterations }
}

function Test-PasswordRecord {
    param($Record, [string]$Password)

    if ($null -eq $Record -or [string]::IsNullOrWhiteSpace([string]$Record.Hash) -or [string]::IsNullOrWhiteSpace([string]$Record.Salt)) { return $false }

    try {
        $Salt = [Convert]::FromBase64String([string]$Record.Salt)
        $Want = [Convert]::FromBase64String([string]$Record.Hash)
        $Iter = [int]$Record.Iterations
        if ($Iter -lt 1000) { return $false }

        $Kdf = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Password, $Salt, $Iter)
        try { $Got = $Kdf.GetBytes($Want.Length) } finally { $Kdf.Dispose() }

        # constant-time comparison
        $Diff = $Want.Length -bxor $Got.Length
        for ($i = 0; $i -lt $Want.Length -and $i -lt $Got.Length; $i++) { $Diff = $Diff -bor ($Want[$i] -bxor $Got[$i]) }
        return ($Diff -eq 0)
    }
    catch { return $false }
}

# ---------- profiles and policy (pure logic) ----------

function Get-DefaultAccessProfiles {
    return @(
        [pscustomobject]@{ Name = 'Professional'; Pages = @('*') },
        [pscustomobject]@{ Name = 'Work';         Pages = @('Fixes', 'Log', 'Remote', 'Diagnostics', 'Network', 'Printers', 'Hardware', 'AD', 'Maintenance', 'Security', 'Programs', 'Reports', 'Settings') },
        [pscustomobject]@{ Name = 'Beginner';     Pages = @('Fixes', 'Log', 'Network', 'Printers', 'Reports') }
    )
}

function ConvertTo-AccessPolicy {
    # Parses JSON text into a normalized policy. Never throws; bad or empty input gives the default policy (no owner).
    param([string]$Json)

    $Policy = [pscustomobject]@{
        Owner         = $null
        ActiveProfile = 'Professional'
        Profiles      = @(Get-DefaultAccessProfiles)
    }

    if ([string]::IsNullOrWhiteSpace($Json)) { return $Policy }

    try {
        $P = ConvertFrom-Json -InputObject $Json
        if ($null -eq $P) { return $Policy }

        if ($P.PSObject.Properties['Owner'] -and $null -ne $P.Owner -and $P.Owner.Hash -and $P.Owner.Salt) {
            $Policy.Owner = [pscustomobject]@{ Salt = [string]$P.Owner.Salt; Hash = [string]$P.Owner.Hash; Iterations = [int]$P.Owner.Iterations }
        }

        $List = New-Object System.Collections.Generic.List[object]
        if ($P.PSObject.Properties['Profiles']) {
            foreach ($Item in $P.Profiles) {
                if ($null -ne $Item -and $Item.Name) { $List.Add([pscustomobject]@{ Name = [string]$Item.Name; Pages = @(@($Item.Pages) | ForEach-Object { [string]$_ } | Where-Object { $_ }) }) }
            }
        }
        if ($List.Count -gt 0) {
            # The Professional profile always exists and always allows everything.
            $Rest = @($List.ToArray() | Where-Object { $_.Name -ne 'Professional' })
            $Policy.Profiles = @([pscustomobject]@{ Name = 'Professional'; Pages = @('*') }) + $Rest
        }

        if ($P.PSObject.Properties['ActiveProfile'] -and $P.ActiveProfile) {
            $Name = [string]$P.ActiveProfile
            if (@($Policy.Profiles | Where-Object { $_.Name -eq $Name }).Count -gt 0) { $Policy.ActiveProfile = $Name }
        }
    }
    catch { }

    return $Policy
}

function Resolve-AccessPolicy {
    # Bundled policy (built into the exe) wins on the owner. A local file (Data\Config\Access.json) is used only when it
    # carries the SAME owner hash, so a stranger cannot swap in their own password. Without a bundled owner, local is used.
    param($Bundled, $Local)

    $HasBundledOwner = ($null -ne $Bundled -and $null -ne $Bundled.Owner)

    if (-not $HasBundledOwner) { return $Local }
    if ($null -ne $Local -and $null -ne $Local.Owner -and [string]$Local.Owner.Hash -eq [string]$Bundled.Owner.Hash -and [string]$Local.Owner.Salt -eq [string]$Bundled.Owner.Salt) { return $Local }
    return $Bundled
}

function Get-AccessProfile {
    param($Policy, [string]$Name)
    return (@($Policy.Profiles | Where-Object { $_.Name -eq $Name }) | Select-Object -First 1)
}

function Test-ProfileAllowsPage {
    param($Profile, [string]$PageName)

    if ($PageName -eq 'Dashboard' -or $PageName -eq 'Access') { return $true }
    if ($null -eq $Profile) { return $true }
    $Pages = @($Profile.Pages)
    return (($Pages -contains '*') -or ($Pages -contains $PageName))
}

function Test-PageBlockedByProfile {
    param([string]$PageName)

    if ($null -eq $script:AccessPolicy) { return $false }
    $Profile = Get-AccessProfile $script:AccessPolicy ([string]$script:AccessPolicy.ActiveProfile)
    return (-not (Test-ProfileAllowsPage $Profile $PageName))
}

function Test-ProfileAllowsAll {
    param($Profile)
    return ($null -ne $Profile -and (@($Profile.Pages) -contains '*'))
}

function ConvertTo-AccessPolicyJson {
    param($Policy)
    $Owner = $null
    if ($null -ne $Policy.Owner) { $Owner = [ordered]@{ Salt = [string]$Policy.Owner.Salt; Hash = [string]$Policy.Owner.Hash; Iterations = [int]$Policy.Owner.Iterations } }
    $Profiles = @($Policy.Profiles | ForEach-Object { [ordered]@{ Name = [string]$_.Name; Pages = @($_.Pages) } })
    return (ConvertTo-Json -InputObject ([ordered]@{ Version = 1; Owner = $Owner; ActiveProfile = [string]$Policy.ActiveProfile; Profiles = $Profiles }) -Depth 5)
}

# ---------- storage ----------

function Get-AccessPolicyFile { return (Join-Path (Get-AppStoragePaths).Config 'Access.json') }

function Import-AccessPolicy {
    $Bundled = ConvertTo-AccessPolicy ([string]$script:AccessPolicyJson)
    if ([string]::IsNullOrWhiteSpace([string]$script:AccessPolicyJson)) {
        $File = Join-Path $script:AppRoot 'Core\AccessPolicy.json'
        if (Test-Path -LiteralPath $File) { try { $Bundled = ConvertTo-AccessPolicy (Get-Content -LiteralPath $File -Raw -Encoding UTF8) } catch { } }
    }

    $Local = ConvertTo-AccessPolicy ''
    try {
        $LocalFile = Get-AccessPolicyFile
        if (Test-Path -LiteralPath $LocalFile) { $Local = ConvertTo-AccessPolicy (Get-Content -LiteralPath $LocalFile -Raw -Encoding UTF8) }
    }
    catch { }

    $script:AccessPolicy = Resolve-AccessPolicy $Bundled $Local
}

function Save-AccessPolicy {
    [System.IO.File]::WriteAllText((Get-AccessPolicyFile), (ConvertTo-AccessPolicyJson $script:AccessPolicy), (New-Object System.Text.UTF8Encoding($true)))
}

# ---------- password prompts ----------

function Show-OwnerPasswordDialog {
    # Returns the typed password (string) or $null when cancelled. -Confirm asks twice (setting a new password).
    param([string]$Title, [string]$Prompt, [switch]$Confirm)

    [xml]$DialogXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="440" SizeToContent="Height" ResizeMode="NoResize" ShowInTaskbar="False"
        WindowStartupLocation="CenterOwner">
    <StackPanel Margin="20">
        <TextBlock x:Name="lblPrompt" TextWrapping="Wrap" Margin="0,0,0,12"/>
        <PasswordBox x:Name="pw1" Height="28" Margin="0,0,0,10"/>
        <TextBlock x:Name="lblConfirm" Text="Type it again" Margin="0,0,0,3" Visibility="Collapsed"/>
        <PasswordBox x:Name="pw2" Height="28" Visibility="Collapsed"/>
        <TextBlock x:Name="lblError" Foreground="#B00020" Margin="0,8,0,0" TextWrapping="Wrap"/>
        <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,16,0,0">
            <Button x:Name="btnOk" Content="OK" Width="90" Height="30" Margin="0,0,8,0" IsDefault="True"/>
            <Button x:Name="btnCancel" Content="Cancel" Width="90" Height="30" IsCancel="True"/>
        </StackPanel>
    </StackPanel>
</Window>
'@

    $Dialog = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $DialogXaml))
    $Dialog.Title = $Title
    $Dialog.Owner = $script:Window

    $Label  = $Dialog.FindName('lblPrompt'); $Label.Text = $Prompt
    $Pw1    = $Dialog.FindName('pw1')
    $Pw2    = $Dialog.FindName('pw2')
    $ErrorL = $Dialog.FindName('lblError')
    $Ok     = $Dialog.FindName('btnOk')
    $NeedTwice = [bool]$Confirm

    if ($NeedTwice) { $Pw2.Visibility = 'Visible'; $Dialog.FindName('lblConfirm').Visibility = 'Visible' }

    $Ok.Add_Click({
        if ($Pw1.Password.Length -lt 1) { $ErrorL.Text = 'Enter the password.'; return }
        if ($NeedTwice -and $Pw1.Password.Length -lt 8) { $ErrorL.Text = 'Use at least 8 characters (a long phrase is best).'; return }
        if ($NeedTwice -and $Pw1.Password -ne $Pw2.Password) { $ErrorL.Text = 'The two entries do not match.'; return }
        $Dialog.DialogResult = $true
    }.GetNewClosure())

    $Result = $Dialog.ShowDialog()
    if ($Result -eq $true) { return [string]$Pw1.Password }
    return $null
}

function Test-OwnerPasswordInteractive {
    # Asks for the owner password with a throttle: 5 wrong tries lock the prompt for 60 seconds.
    param([string]$Prompt = 'Enter the owner password.')

    if ([datetime]::Now -lt $script:AccessLockUntil) {
        Show-AppMessage ('Too many wrong passwords. Try again in {0} seconds.' -f [int]($script:AccessLockUntil - [datetime]::Now).TotalSeconds) 'Admin & Access' 'Warning'
        return $false
    }

    $Typed = Show-OwnerPasswordDialog -Title 'Admin & Access' -Prompt $Prompt
    if ($null -eq $Typed) { return $false }

    if (Test-PasswordRecord $script:AccessPolicy.Owner $Typed) { $script:AccessFailCount = 0; return $true }

    $script:AccessFailCount++
    Write-AppLog -Level WARN -Source 'Access' -Message ('Wrong owner password (try {0}) by {1}\{2}' -f $script:AccessFailCount, $env:USERDOMAIN, $env:USERNAME)
    if ($script:AccessFailCount -ge 5) { $script:AccessLockUntil = [datetime]::Now.AddSeconds(60); $script:AccessFailCount = 0 }
    Start-Sleep -Milliseconds 800
    Show-AppMessage 'Wrong password.' 'Admin & Access' 'Warning'
    return $false
}

function Request-OwnerAccess {
    # Called by Show-AppPage before the Access page opens. First use: set the owner password. Later: ask for it.
    if ($script:AccessUnlocked) { return $true }

    if ($null -eq $script:AccessPolicy) { Import-AccessPolicy }

    if ($null -eq $script:AccessPolicy.Owner) {
        $New = Show-OwnerPasswordDialog -Title 'Admin & Access: set the owner password' -Confirm `
            -Prompt 'First use: choose the owner password. Only you will know it. It is stored as a salted hash, never as text, and it cannot be recovered: if you forget it, you must delete Access.json in the Data folder and set a new one.'
        if ($null -eq $New) { return $false }

        $script:AccessPolicy.Owner = New-PasswordRecord $New
        try { Save-AccessPolicy } catch { $script:AccessPolicy.Owner = $null; Show-AppMessage ('Could not save the owner password: ' + $_.Exception.Message) 'Admin & Access' 'Error'; return $false }
        Write-AppLog -Source 'Access' -Message 'Owner password was set.'
        $script:AccessUnlocked = $true
        return $true
    }

    if (Test-OwnerPasswordInteractive) {
        Write-AppLog -Source 'Access' -Message ('Admin & Access opened by {0}\{1}' -f $env:USERDOMAIN, $env:USERNAME)
        $script:AccessUnlocked = $true
        return $true
    }

    return $false
}

# ---------- the Admin & Access page ----------

function Get-AccessPageTitles {
    # tag -> button text, for the page checklist
    $Map = [ordered]@{}
    foreach ($Tag in $script:AccessPageList) {
        if ($script:NavButtons.ContainsKey($Tag)) { $Map[$Tag] = [string]$script:NavButtons[$Tag].Content } else { $Map[$Tag] = $Tag }
    }
    return $Map
}

function Update-AccessProfileList {
    if (-not $script:UI.ContainsKey('dgAccessProfiles')) { return }

    $Rows = foreach ($P in @($script:AccessPolicy.Profiles)) {
        $Count = 'all pages'
        if (-not (Test-ProfileAllowsAll $P)) { $Count = ('{0} page(s)' -f @($P.Pages).Count) }
        $Active = ''
        if ($P.Name -eq $script:AccessPolicy.ActiveProfile) { $Active = 'ACTIVE' }
        [pscustomobject]@{ Name = [string]$P.Name; Pages = $Count; Active = $Active }
    }

    $script:UI.dgAccessProfiles.ItemsSource = ConvertTo-DataView $Rows @('Name', 'Pages', 'Active')
    if ($script:UI.ContainsKey('txtAccessActive')) { $script:UI.txtAccessActive.Text = 'Active profile on this program: ' + [string]$script:AccessPolicy.ActiveProfile }
}

function Update-AccessPageChecks {
    param($Profile)

    $Panel = $script:UI.wpAccessPages
    $Panel.Children.Clear()

    $All = Test-ProfileAllowsAll $Profile

    foreach ($Entry in (Get-AccessPageTitles).GetEnumerator()) {
        $Box = New-Object System.Windows.Controls.CheckBox
        $Box.Content = [string]$Entry.Value
        $Box.Tag = [string]$Entry.Key
        $Box.Foreground = [System.Windows.Media.Brushes]::White
        $Box.Margin = New-Object System.Windows.Thickness(0, 0, 18, 8)
        $Box.IsChecked = ($All -or (@($Profile.Pages) -contains [string]$Entry.Key))
        $Box.IsEnabled = (-not $All)
        [void]$Panel.Children.Add($Box)
    }
}

function Get-SelectedAccessProfile {
    $Row = Get-SelectedRow 'dgAccessProfiles'
    if ($null -eq $Row) { return $null }
    return (Get-AccessProfile $script:AccessPolicy ([string]$Row['Name']))
}

function Get-CheckedAccessPages {
    return @(@($script:UI.wpAccessPages.Children) | Where-Object { $_.IsChecked -eq $true } | ForEach-Object { [string]$_.Tag })
}

function Update-AccessView {
    if ($null -eq $script:AccessPolicy) { Import-AccessPolicy }
    Update-AccessProfileList
    Update-AccessPageChecks (Get-AccessProfile $script:AccessPolicy ([string]$script:AccessPolicy.ActiveProfile))
}

function Save-AccessChange {
    param([string]$Done)
    try { Save-AccessPolicy; Update-SafeModeUi; Update-AccessProfileList; Set-Status $Done }
    catch { Show-AppMessage ('Could not save: ' + $_.Exception.Message) 'Admin & Access' 'Error' }
}

function Use-AccessProfile {
    $P = Get-SelectedAccessProfile
    if ($null -eq $P) { Show-AppMessage 'Select a profile in the list first.' 'Admin & Access' 'Information'; return }
    $script:AccessPolicy.ActiveProfile = [string]$P.Name
    Write-AppLog -Source 'Access' -Message ('Active profile set to ' + $P.Name)
    Save-AccessChange ("Profile '{0}' is now active on this program." -f $P.Name)
}

function Save-AccessProfileEdit {
    $P = Get-SelectedAccessProfile
    if ($null -eq $P) { Show-AppMessage 'Select a profile in the list first.' 'Admin & Access' 'Information'; return }
    if (Test-ProfileAllowsAll $P) { Show-AppMessage 'The Professional profile always shows everything. Create a new profile for a restricted one.' 'Admin & Access' 'Information'; return }

    $P.Pages = @(Get-CheckedAccessPages)
    Write-AppLog -Source 'Access' -Message ("Profile '{0}' edited: {1}" -f $P.Name, ($P.Pages -join ','))
    Save-AccessChange ("Profile '{0}' saved." -f $P.Name)
}

function New-AccessProfile {
    $Name = ([string]$script:UI.txtProfileName.Text).Trim()
    if ($Name.Length -eq 0 -or $Name.Length -gt 40) { Show-AppMessage 'Type a name for the new profile (up to 40 characters).' 'Admin & Access' 'Information'; return }
    if ($null -ne (Get-AccessProfile $script:AccessPolicy $Name)) { Show-AppMessage 'A profile with this name already exists.' 'Admin & Access' 'Information'; return }

    $script:AccessPolicy.Profiles = @($script:AccessPolicy.Profiles) + [pscustomobject]@{ Name = $Name; Pages = @(Get-CheckedAccessPages) }
    $script:UI.txtProfileName.Text = ''
    Write-AppLog -Source 'Access' -Message ("Profile '{0}' created." -f $Name)
    Save-AccessChange ("Profile '{0}' created." -f $Name)
}

function Remove-AccessProfile {
    $P = Get-SelectedAccessProfile
    if ($null -eq $P) { Show-AppMessage 'Select a profile in the list first.' 'Admin & Access' 'Information'; return }
    if ($P.Name -eq 'Professional') { Show-AppMessage 'The Professional profile cannot be deleted.' 'Admin & Access' 'Information'; return }
    if ($P.Name -eq $script:AccessPolicy.ActiveProfile) { Show-AppMessage 'This profile is active. Activate another profile first.' 'Admin & Access' 'Information'; return }
    if (-not (Confirm-AppAction ("Delete the profile '{0}'?" -f $P.Name) 'Delete profile' -Force)) { return }

    $script:AccessPolicy.Profiles = @($script:AccessPolicy.Profiles | Where-Object { $_.Name -ne $P.Name })
    Write-AppLog -Source 'Access' -Message ("Profile '{0}' deleted." -f $P.Name)
    Save-AccessChange ("Profile '{0}' deleted." -f $P.Name)
}

function Edit-OwnerPassword {
    if (-not (Test-OwnerPasswordInteractive 'Enter the CURRENT owner password.')) { return }

    $New = Show-OwnerPasswordDialog -Title 'Admin & Access: new owner password' -Confirm -Prompt 'Type the new owner password.'
    if ($null -eq $New) { return }

    $script:AccessPolicy.Owner = New-PasswordRecord $New
    Write-AppLog -Source 'Access' -Message 'Owner password was changed.'
    Save-AccessChange 'Owner password changed. Export the policy again if you ship the program to others.'
}

function Export-AccessPolicyFile {
    $Dialog = New-Object Microsoft.Win32.SaveFileDialog
    $Dialog.Filter   = 'JSON file (*.json)|*.json'
    $Dialog.FileName = 'AccessPolicy.json'
    if ($Dialog.ShowDialog() -ne $true) { return }

    try {
        [System.IO.File]::WriteAllText($Dialog.FileName, (ConvertTo-AccessPolicyJson $script:AccessPolicy), (New-Object System.Text.UTF8Encoding($true)))
        Write-AppLog -Source 'Access' -Message ('Access policy exported to ' + $Dialog.FileName)
        Show-AppMessage ("Exported.`n`nTo lock a program you give to others: save this file as Core\AccessPolicy.json in the source, then rebuild (build\bundle.py, Build-Exe.ps1). The exe then carries your owner password and profiles; nobody else can set another password.`n`nKeep this file private: it contains the password hash.") 'Admin & Access' 'Information'
    }
    catch { Show-AppMessage ('Export failed:' + "`n" + $_.Exception.Message) 'Admin & Access' 'Error' }
}

function Lock-AccessPage {
    $script:AccessUnlocked = $false
    Show-AppPage 'Dashboard'
    Set-Status 'Admin & Access locked.'
}

function Switch-UiLanguage {
    # The language button in the window header: no settings page needed.
    $New = 'ar'
    if ($script:LangCode -eq 'ar') { $New = 'en' }

    Set-UiLanguage $New

    if ($script:LangCode -ne $New) { Set-Status 'Arabic translation is not available.'; return }

    $script:Settings.Language = $New
    if ($script:UI.ContainsKey('rbLangAr')) { $script:UI.rbLangAr.IsChecked = ($New -eq 'ar') }
    if ($script:UI.ContainsKey('rbLangEn')) { $script:UI.rbLangEn.IsChecked = ($New -ne 'ar') }
    try { Save-AppSettings -Settings $script:Settings } catch { }
}

function Initialize-AccessControl {
    Import-AccessPolicy

    if ($script:UI.ContainsKey('dgAccessProfiles')) {
        $script:UI.dgAccessProfiles.Add_SelectionChanged({
            try {
                $P = Get-SelectedAccessProfile
                if ($null -ne $P) { Update-AccessPageChecks $P }
            } catch { }
        })
    }

    # Ctrl+Shift+A opens Admin & Access even when the current profile hides its menu button.
    $script:Window.Add_PreviewKeyDown({
        param($Sender, $E)
        $Mod = [System.Windows.Input.Keyboard]::Modifiers
        if ($E.Key -eq [System.Windows.Input.Key]::A -and (($Mod -band [System.Windows.Input.ModifierKeys]::Control) -ne 0) -and (($Mod -band [System.Windows.Input.ModifierKeys]::Shift) -ne 0)) {
            $E.Handled = $true
            Show-AppPage 'Access'
        }
    })
}
