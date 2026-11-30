# ==========================================================
# SAFE MODE (read-only mode for junior staff)
#   Hides the pages that can change the system in a big way:
#   Windows Tweaks, Windows Optimizer and Custom Commands.
#
#   Safe mode is ON when either:
#     - the setting "Safe mode" is ticked in Settings, or
#     - an empty file named safe-mode.flag exists next to the program.
#   The flag file is the locked version: while it exists, the setting cannot be
#   turned off from the program. Remove the file (needs write access to the
#   program folder) to leave safe mode.
#
#   This file is dot-sourced by IT-HelpDeskPro.ps1 and inlined by build/bundle.py.
#   It only uses $script:Settings, $script:AppRoot, $script:UI, $script:NavButtons.
# ==========================================================

$script:SafeModePages = @('Tweaks', 'Optimizer', 'Commands')

function Get-SafeModeFlagPath {
    if ([string]::IsNullOrWhiteSpace($script:AppRoot)) { return '' }
    return (Join-Path $script:AppRoot 'safe-mode.flag')
}

function Test-SafeModeLocked {
    $Flag = Get-SafeModeFlagPath
    if ($Flag.Length -eq 0) { return $false }
    return (Test-Path -LiteralPath $Flag -PathType Leaf)
}

function Test-SafeModeActive {
    if (Test-SafeModeLocked) { return $true }
    try { return [bool]$script:Settings.SafeMode } catch { return $false }
}

function Test-PageBlockedBySafeMode {
    param([string]$PageName)
    return ((Test-SafeModeActive) -and ($script:SafeModePages -contains $PageName))
}

# Show or hide the risky navigation buttons to match the current mode.
function Update-SafeModeUi {
    $Active = Test-SafeModeActive

    foreach ($PageName in $script:SafeModePages) {
        if (-not $script:NavButtons.ContainsKey($PageName)) { continue }
        if ($Active) { $script:NavButtons[$PageName].Visibility = [System.Windows.Visibility]::Collapsed }
        else         { $script:NavButtons[$PageName].Visibility = [System.Windows.Visibility]::Visible }
    }

    if ($script:UI.ContainsKey('lblNavAdvanced')) {
        if ($Active) { $script:UI.lblNavAdvanced.Visibility = [System.Windows.Visibility]::Collapsed }
        else         { $script:UI.lblNavAdvanced.Visibility = [System.Windows.Visibility]::Visible }
    }

    if ($script:UI.ContainsKey('chkSafeMode')) {
        $script:UI.chkSafeMode.IsChecked = $Active
        $script:UI.chkSafeMode.IsEnabled = (-not (Test-SafeModeLocked))
    }

    if ($script:UI.ContainsKey('txtPrivilege') -and $Active) {
        $script:UI.txtPrivilege.Text = ([string]$script:UI.txtPrivilege.Text) -replace ' \(safe mode\)$', ''
        $script:UI.txtPrivilege.Text = [string]$script:UI.txtPrivilege.Text + ' (safe mode)'
    }
    elseif ($script:UI.ContainsKey('txtPrivilege')) {
        $script:UI.txtPrivilege.Text = ([string]$script:UI.txtPrivilege.Text) -replace ' \(safe mode\)$', ''
    }

    # If the user is looking at a page that just became hidden, go back to the dashboard.
    if ($Active) {
        foreach ($PageName in $script:SafeModePages) {
            if ($script:Pages.ContainsKey($PageName) -and $script:Pages[$PageName].Visibility -eq [System.Windows.Visibility]::Visible) {
                Show-AppPage 'Dashboard'
                break
            }
        }
    }
}
