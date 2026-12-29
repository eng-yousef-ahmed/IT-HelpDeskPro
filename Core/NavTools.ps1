# ==========================================================
# NAVIGATION TOOLS
#   - Sidebar search (type in the box at the top, or press Ctrl+K). Filters the menu;
#     Enter opens the first match, Esc clears. Pages hidden by safe mode stay hidden.
#   - Favorite fixes on the Dashboard (pin / unpin from Quick Fixes).
#
#   Dot-sourced by IT-HelpDeskPro.ps1 and inlined by build/bundle.py.
#   Uses $script:UI, $script:NavButtons, $script:Settings, $script:Playbooks.
# ==========================================================

function Get-NavMatchText {
    param($Button)
    return (([string]$Button.Content) + ' ' + ([string]$Button.Tag) + ' ' + ([string]$Button.ToolTip))
}

function Test-NavButtonMatch {
    param($Button, [string]$Query)

    $Query = $Query.Trim()
    if ($Query.Length -eq 0) { return $true }

    return ((Get-NavMatchText $Button).IndexOf($Query, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
}

function Update-NavFilter {
    $Query = ''
    if ($script:UI.ContainsKey('txtNavSearch')) { $Query = ([string]$script:UI.txtNavSearch.Text).Trim() }

    if ($Query.Length -eq 0) {
        # Back to the normal menu: headers visible, safe mode decides the risky buttons.
        foreach ($Child in @($script:NavButtons['Dashboard'].Parent.Children)) {
            if ($Child -is [System.Windows.Controls.TextBlock]) { $Child.Visibility = [System.Windows.Visibility]::Visible }
            elseif ($Child -is [System.Windows.Controls.Button]) { $Child.Visibility = [System.Windows.Visibility]::Visible }
        }
        Update-SafeModeUi
        return
    }

    foreach ($Child in @($script:NavButtons['Dashboard'].Parent.Children)) {
        if ($Child -is [System.Windows.Controls.TextBlock]) {
            $Child.Visibility = [System.Windows.Visibility]::Collapsed
        }
        elseif ($Child -is [System.Windows.Controls.Button] -and $null -ne $Child.Tag -and $script:NavButtons.ContainsKey([string]$Child.Tag)) {
            $Show = (Test-NavButtonMatch $Child $Query) -and -not (Test-PageBlockedBySafeMode ([string]$Child.Tag))
            if ($Show) { $Child.Visibility = [System.Windows.Visibility]::Visible }
            else       { $Child.Visibility = [System.Windows.Visibility]::Collapsed }
        }
    }
}

function Get-FirstNavMatch {
    $Query = ([string]$script:UI.txtNavSearch.Text).Trim()
    if ($Query.Length -eq 0) { return $null }

    foreach ($Child in @($script:NavButtons['Dashboard'].Parent.Children)) {
        if ($Child -is [System.Windows.Controls.Button] -and $null -ne $Child.Tag -and $script:NavButtons.ContainsKey([string]$Child.Tag)) {
            if ($Child.Visibility -eq [System.Windows.Visibility]::Visible) { return [string]$Child.Tag }
        }
    }
    return $null
}

# ---- favorite fixes ----

function Get-FavoriteFixIds {
    $Ids = @(([string]$script:Settings.FavoriteFixes).Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 })
    $Known = @($script:Playbooks | ForEach-Object { [string]$_.Id })
    return @($Ids | Where-Object { $Known -contains $_ } | Select-Object -Unique)
}

function Resolve-NavText {
    param([string]$Text)
    if (Get-Command -Name 'Get-UiString' -ErrorAction SilentlyContinue) { return (Get-UiString $Text) }
    return $Text
}

function Update-FavoriteFixButtons {
    if (-not $script:UI.ContainsKey('wpFavFixes')) { return }

    $Panel = $script:UI.wpFavFixes
    $Panel.Children.Clear()

    $Ids = @(Get-FavoriteFixIds)

    if ($Ids.Count -eq 0) {
        $Hint = New-Object System.Windows.Controls.TextBlock
        $Hint.Text = Resolve-NavText 'No favorites yet. Open Quick Fixes, select a problem and press "Pin / Unpin on Dashboard".'
        $Hint.TextWrapping = [System.Windows.TextWrapping]::Wrap
        $Hint.SetResourceReference([System.Windows.Controls.TextBlock]::ForegroundProperty, 'BrushLabel')
        [void]$Panel.Children.Add($Hint)
        return
    }

    foreach ($Id in $Ids) {
        $Fix = $script:Playbooks | Where-Object { [string]$_.Id -eq $Id } | Select-Object -First 1
        if ($null -eq $Fix) { continue }

        $Button = New-Object System.Windows.Controls.Button
        $Button.Content = Resolve-NavText ([string]$Fix.Name)
        $Button.Tag = [string]$Fix.Id
        $Button.Height = 34
        $Button.Padding = New-Object System.Windows.Thickness(14, 0, 14, 0)
        $Button.Margin = New-Object System.Windows.Thickness(0, 0, 8, 8)
        $Button.ToolTip = Resolve-NavText ([string]$Fix.Desc)
        $Button.Add_Click({ param($Sender, $E) Start-QuickFixById ([string]$Sender.Tag) -GoToPage }.GetNewClosure())
        [void]$Panel.Children.Add($Button)
    }
}

function Switch-FavoriteFix {
    $Row = Get-SelectedRow 'dgFixes'
    if ($null -eq $Row) { Show-AppMessage 'Select a problem from the list first.' 'Quick fixes' 'Information'; return }

    $Id = [string]$Row['Id']
    $Ids = @(Get-FavoriteFixIds)

    if ($Ids -contains $Id) { $Ids = @($Ids | Where-Object { $_ -ne $Id }); $Msg = 'Removed from the Dashboard favorites.' }
    else                    { $Ids = @($Ids) + $Id;                         $Msg = 'Pinned to the Dashboard.' }

    $script:Settings.FavoriteFixes = ($Ids -join ',')
    try { Save-AppSettings -Settings $script:Settings } catch { Show-AppMessage ('Could not save: ' + $_.Exception.Message) 'Quick fixes' 'Error'; return }

    Update-FavoriteFixButtons
    Set-Status $Msg
}

function Initialize-NavTools {
    if ($script:UI.ContainsKey('txtNavSearch')) {
        $script:UI.txtNavSearch.Add_TextChanged({ Update-NavFilter })

        $script:UI.txtNavSearch.Add_PreviewKeyDown({
            param($Sender, $E)
            if ($E.Key -eq [System.Windows.Input.Key]::Escape) {
                $script:UI.txtNavSearch.Text = ''
                $E.Handled = $true
            }
            elseif ($E.Key -eq [System.Windows.Input.Key]::Enter) {
                $Page = Get-FirstNavMatch
                if ($Page) { $script:UI.txtNavSearch.Text = ''; Show-AppPage $Page }
                $E.Handled = $true
            }
        })

        $script:Window.Add_PreviewKeyDown({
            param($Sender, $E)
            if ($E.Key -eq [System.Windows.Input.Key]::K -and (([System.Windows.Input.Keyboard]::Modifiers -band [System.Windows.Input.ModifierKeys]::Control) -ne 0)) {
                [void]$script:UI.txtNavSearch.Focus()
                $script:UI.txtNavSearch.SelectAll()
                $E.Handled = $true
            }
        })
    }

    Update-FavoriteFixButtons
}
