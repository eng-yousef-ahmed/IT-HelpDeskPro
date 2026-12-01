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
    # Name kept for the callers.
    param([string]$PageName)

    if ((Test-SafeModeActive) -and ($script:SafeModePages -contains $PageName)) { return $true }

    return $false
}

# Show or hide the navigation buttons to match safe mode.
function Update-SafeModeUi {
    $Active = Test-SafeModeActive

    foreach ($PageName in @($script:NavButtons.Keys)) {
        if (Test-PageBlockedBySafeMode $PageName) { $script:NavButtons[$PageName].Visibility = [System.Windows.Visibility]::Collapsed }
        else                                      { $script:NavButtons[$PageName].Visibility = [System.Windows.Visibility]::Visible }
    }

    if ($script:UI.ContainsKey('lblNavAdvanced')) {
        $AnyAdvanced = $false
        foreach ($PageName in $script:SafeModePages) { if ($script:NavButtons.ContainsKey($PageName) -and $script:NavButtons[$PageName].Visibility -eq [System.Windows.Visibility]::Visible) { $AnyAdvanced = $true } }
        if ($AnyAdvanced) { $script:UI.lblNavAdvanced.Visibility = [System.Windows.Visibility]::Visible }
        else              { $script:UI.lblNavAdvanced.Visibility = [System.Windows.Visibility]::Collapsed }
    }

    if ($script:UI.ContainsKey('chkSafeMode')) {
        $script:UI.chkSafeMode.IsChecked = $Active
        $script:UI.chkSafeMode.IsEnabled = (-not (Test-SafeModeLocked))
    }

    if ($script:UI.ContainsKey('txtPrivilege')) {
        $Base = [string]$script:UI.txtPrivilege.Text
        while ($Base -match ' \(safe mode\)$') { $Base = $Base -replace ' \(safe mode\)$', '' }
        if ($Active) { $Base += ' (safe mode)' }
        $script:UI.txtPrivilege.Text = $Base
    }

    # If the user is looking at a page that just became hidden, go back to the dashboard.
    foreach ($PageName in @($script:Pages.Keys)) {
        if ((Test-PageBlockedBySafeMode $PageName) -and $script:Pages[$PageName].Visibility -eq [System.Windows.Visibility]::Visible) {
            Show-AppPage 'Dashboard'
            break
        }
    }
}
