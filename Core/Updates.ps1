# ==========================================================
# UPDATE MODES AND ONLINE UPDATE ADDRESS
#   Notify (default) | Automatic | Manual | Disabled
#   The download and the SHA256 check live in Invoke-WorkerUpdate (IT-HelpDeskPro.ps1).
#
#   Online address: a PUBLIC https location that holds ONLY the published files
#   (version.txt, notes.txt, IT-HelpDeskPro.exe, IT-HelpDeskPro.exe.sha256; build\Publish-Update.ps1 makes them).
#   Keep it empty until that location exists. Never put a token or password into the program or the address:
#   anything inside the exe can be read by users. See docs\ONLINE-UPDATES.md.
#
#   Dot-sourced by IT-HelpDeskPro.ps1 and inlined by build/bundle.py.
# ==========================================================

$script:UpdateModes = @('Notify', 'Automatic', 'Manual', 'Disabled')

# Built-in default online address (used when Settings has none). Empty until the public release location is decided.
$script:BuiltinUpdateUrl = ''

function Test-UpdateUrl {
    # '' when fine (empty is fine: not set), otherwise the problem in words.
    param([string]$Url)
    $U = ([string]$Url).Trim()
    if ($U.Length -eq 0) { return '' }
    if ($U.Length -gt 300) { return 'The update address is too long.' }
    if ($U -notmatch '^https://[^/\s:@]+(:\d+)?(/[^\s]*)?$') { return 'The update address must start with https:// and contain no spaces, user name or password.' }
    if ($U -match '[<>"|\^`]') { return 'The update address contains characters that are not allowed.' }
    return ''
}

function Get-EffectiveUpdateUrl {
    $U = ([string]$script:Settings.UpdateUrl).Trim().TrimEnd('/')
    if ($U.Length -eq 0) { $U = ([string]$script:BuiltinUpdateUrl).Trim().TrimEnd('/') }
    if ((Test-UpdateUrl $U) -ne '') { return '' }
    return $U
}

function Get-UpdateMode {
    $M = [string]$script:Settings.UpdateMode
    if ($script:UpdateModes -contains $M) { return $M }
    return 'Notify'
}

function Set-UpdateModeUi {
    param([string]$Mode)
    if (-not $script:UI.ContainsKey('rbUpdNotify')) { return }
    $script:UI.rbUpdNotify.IsChecked = ($Mode -eq 'Notify')
    $script:UI.rbUpdAuto.IsChecked   = ($Mode -eq 'Automatic')
    $script:UI.rbUpdManual.IsChecked = ($Mode -eq 'Manual')
    $script:UI.rbUpdOff.IsChecked    = ($Mode -eq 'Disabled')
}

function Get-UpdateModeFromUi {
    if ($script:UI.rbUpdAuto.IsChecked -eq $true)   { return 'Automatic' }
    if ($script:UI.rbUpdManual.IsChecked -eq $true) { return 'Manual' }
    if ($script:UI.rbUpdOff.IsChecked -eq $true)    { return 'Disabled' }
    return 'Notify'
}

function Update-UpdateModeUi {
    # Disabled turns the two update buttons off.
    if (-not $script:UI.ContainsKey('btnUpdateOnline')) { return }
    $On = ((Get-UpdateMode) -ne 'Disabled')
    $script:UI.btnUpdateOnline.IsEnabled = $On
    $script:UI.btnUpdateCheck.IsEnabled  = $On
}
