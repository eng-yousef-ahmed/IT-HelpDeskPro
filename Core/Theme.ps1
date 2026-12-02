# ==========================================================
# DARK / LIGHT THEME
#   Every colour of the window comes from the palette below (brush resources named Brush*). The window file refers to them
#   with DynamicResource, so Apply-Theme can switch the whole program at once and the choice is saved in the settings.
#   Text/background pairs are kept above the WCAG "normal text" contrast of 4.5:1 in both modes; a test checks every pair
#   (Get-ThemeReadabilityProblems), so black-on-dark or grey-on-grey text cannot come back unnoticed.
#   Buttons keep their own colour (blue, green, red, amber, grey) with white text in both modes.
#   Dot-sourced by IT-HelpDeskPro.ps1 and inlined by build/bundle.py.
# ==========================================================

function Get-ThemePalette {
    # Name: 'Dark' or 'Light' (anything else gives Dark). Returns an ordered hashtable: brush name -> '#RRGGBB'.
    param([string]$Name)

    if ($Name -eq 'Light') {
        return [ordered]@{
            BrushBg = '#EEF1F5'; BrushSide = '#DDE3EB'; BrushCard = '#FFFFFF'; BrushInput = '#F1F4F8'
            BrushText = '#1B2430'; BrushNavText = '#26323F'; BrushMuted = '#44505E'; BrushLabel = '#4A5766'; BrushFaint = '#4F5B69'; BrushDim = '#4F5B69'
            BrushBorder = '#8E9AA8'; BrushGridHeader = '#E1E7EE'; BrushGridAlt = '#E7ECF2'; BrushGridSelect = '#1F5F9E'
            BrushOutputText = '#1B2430'; BrushWarnText = '#7A4B00'; BrushBannerBg = '#FFF1D6'; BrushBannerText = '#5A3D00'
            BrushNeutral = '#566174'; BrushErrorText = '#B00020'
        }
    }
    return [ordered]@{
        BrushBg = '#171A21'; BrushSide = '#202530'; BrushCard = '#222733'; BrushInput = '#171A21'
        BrushText = '#F2F5F9'; BrushNavText = '#D5DCE5'; BrushMuted = '#B4BECC'; BrushLabel = '#A3ADBB'; BrushFaint = '#A3ADBB'; BrushDim = '#A3ADBB'
        BrushBorder = '#5A6475'; BrushGridHeader = '#2A3040'; BrushGridAlt = '#1C2029'; BrushGridSelect = '#1F5F9E'
        BrushOutputText = '#D5DCE5'; BrushWarnText = '#E0A458'; BrushBannerBg = '#4A3512'; BrushBannerText = '#F6D58E'
        BrushNeutral = '#414957'; BrushErrorText = '#FF8A8A'
    }
}

function Get-ColorLuminance {
    param([string]$Hex)

    $H = $Hex.TrimStart('#')
    $Channels = foreach ($I in 0, 2, 4) {
        $V = [Convert]::ToInt32($H.Substring($I, 2), 16) / 255.0
        if ($V -le 0.03928) { $V / 12.92 } else { [math]::Pow(($V + 0.055) / 1.055, 2.4) }
    }
    return (0.2126 * $Channels[0] + 0.7152 * $Channels[1] + 0.0722 * $Channels[2])
}

function Get-ContrastRatio {
    param([string]$Foreground, [string]$Background)

    $A = Get-ColorLuminance $Foreground
    $B = Get-ColorLuminance $Background
    $Hi = [math]::Max($A, $B)
    $Lo = [math]::Min($A, $B)
    return [math]::Round((($Hi + 0.05) / ($Lo + 0.05)), 2)
}

function Get-ThemeReadabilityProblems {
    # Every pair of text colour and the background it is drawn on. Returns the pairs below the minimum (empty = all readable).
    param([string]$Name, [double]$Minimum = 4.5)

    $P = Get-ThemePalette $Name
    $Pairs = @(
        @('BrushText', 'BrushBg'), @('BrushText', 'BrushCard'), @('BrushText', 'BrushInput'), @('BrushText', 'BrushSide'), @('BrushText', 'BrushGridAlt'),
        @('BrushNavText', 'BrushSide'), @('BrushMuted', 'BrushBg'), @('BrushMuted', 'BrushCard'), @('BrushMuted', 'BrushGridHeader'),
        @('BrushLabel', 'BrushCard'), @('BrushLabel', 'BrushBg'), @('BrushFaint', 'BrushSide'), @('BrushDim', 'BrushSide'),
        @('BrushOutputText', 'BrushInput'), @('BrushOutputText', 'BrushGridAlt'), @('BrushWarnText', 'BrushSide'), @('BrushWarnText', 'BrushBg'),
        @('BrushBannerText', 'BrushBannerBg'), @('BrushErrorText', 'BrushCard'), @('BrushErrorText', 'BrushBg')
    )
    $Out = New-Object System.Collections.Generic.List[string]
    foreach ($Pair in $Pairs) {
        $R = Get-ContrastRatio $P[$Pair[0]] $P[$Pair[1]]
        if ($R -lt $Minimum) { $Out.Add(('{0} on {1} = {2}' -f $Pair[0], $Pair[1], $R)) }
    }
    foreach ($Fixed in @(@('#FFFFFF', $P['BrushNeutral']), @('#FFFFFF', '#1877C9'), @('#FFFFFF', '#1A7A42'), @('#FFFFFF', '#B83232'), @('#FFFFFF', '#9A6212'), @('#FFFFFF', '#1F5F9E'))) {
        $R = Get-ContrastRatio $Fixed[0] $Fixed[1]
        if ($R -lt $Minimum) { $Out.Add(('white on {0} = {1}' -f $Fixed[1], $R)) }
    }
    return @($Out.ToArray())
}

function ConvertTo-ValidThemeName {
    param([string]$Name)

    if ($Name -eq 'Light') { return 'Light' }
    return 'Dark'
}
