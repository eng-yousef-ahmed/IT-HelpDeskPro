# ==========================================================
# Device Tester, hands-on tests (UI thread, windows built from code)
#   Keyboard map, screen colours, touchpad, speakers, camera, microphone, ports, physical checklist.
#   Each returns New-TestResult objects. Closing a window or answering Cancel gives SKIPPED, never PASS.
#   These need a real screen, keyboard and hardware. They cannot be run on the build machine, so they are untested there:
#   only the PowerShell syntax and the result logic (Core/DeviceTester.ps1) are checked by tests/Check-Static.ps1.
#   Dot-sourced by IT-HelpDeskPro.ps1 and inlined by build/bundle.py.
# ==========================================================

function Get-DtUiText {
    # Hands-on window text in the active UI language. A few tester-only words are kept local so the shared language
    # table's dialog meaning of the same word (e.g. "OK" on a dialog button) is not used for a port's test result.
    param([string]$Text)

    if ($script:LangCode -ne 'ar') { return $Text }
    $Local = @{ 'OK' = 'شغال'; 'Bad' = 'مش شغال'; 'Skip' = 'تخطي'; 'Keys' = 'الأزرار' }
    if ($Local.ContainsKey($Text)) { return $Local[$Text] }
    try { return (Get-UiString $Text) } catch { return $Text }
}

function ConvertTo-DtUiResults {
    # Translates the Name / Summary / Detail of hands-on test results into the active UI language.
    # Done here (UI thread) because the shared result helpers also run in worker runspaces, which have no language table.
    param($Results)

    foreach ($R in @($Results)) {
        if ($null -ne $R -and $null -ne $R.PSObject.Properties['Summary']) {
            $R.Name = Get-DtUiText ([string]$R.Name)
            $R.Summary = Get-DtUiText ([string]$R.Summary)
            if (-not [string]::IsNullOrEmpty([string]$R.Detail)) { $R.Detail = Get-DtUiText ([string]$R.Detail) }
        }
    }
    return @($Results)
}

function New-DtWindow {
    param([string]$Title, [double]$Width = 560, [double]$Height = 480)

    $W = New-Object System.Windows.Window
    $W.Title = Get-DtUiText $Title; $W.Width = $Width; $W.Height = $Height
    $W.WindowStartupLocation = 'CenterScreen'
    $W.FontSize = 14
    if ($script:LangCode -eq 'ar') { $W.FlowDirection = [System.Windows.FlowDirection]::RightToLeft }
    if ($null -ne $script:Window) { try { $W.Owner = $script:Window } catch { } }
    # A separate window does not see the main window's resources, so it gets its own copy of the current palette,
    # and its background and text colour are set directly. This is what keeps the text readable in Dark mode.
    $Name = 'Dark'; try { if ($script:ThemeName) { $Name = [string]$script:ThemeName } } catch { }
    $Pal = Get-ThemePalette $Name
    foreach ($K in @($Pal.Keys)) {
        try {
            # Typed variable first: storing (New-Object ...) directly puts a PSObject in the dictionary and WPF cannot cast it to Brush.
            [System.Windows.Media.SolidColorBrush]$DtBrush = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString([string]$Pal[$K]))
            $W.Resources[[string]$K] = $DtBrush
        } catch { }
    }
    try { $W.Background = $W.Resources['BrushBg']; $W.Foreground = $W.Resources['BrushText'] } catch { }
    return $W
}

function Show-DtAsk {
    # Yes / No / Cancel question. Returns 'Yes', 'No' or 'Cancel'.
    param([string]$Text, [string]$Title = 'Device Tester')

    $Text = Get-DtUiText $Text; $Title = Get-DtUiText $Title
    $R = [System.Windows.MessageBox]::Show($Text, $Title, [System.Windows.MessageBoxButton]::YesNoCancel, [System.Windows.MessageBoxImage]::Question)
    return [string]$R
}

function Get-DtKeyLayout {
    # WPF key names of a standard laptop/PC keyboard (no numpad). Optional keys do not count as missing.
    $Keys = New-Object System.Collections.Generic.List[string]
    foreach ($C in [char[]]'ABCDEFGHIJKLMNOPQRSTUVWXYZ') { $Keys.Add([string]$C) }
    foreach ($N in 0..9) { $Keys.Add('D' + $N) }
    foreach ($N in 1..12) { $Keys.Add('F' + $N) }
    foreach ($K in @('Space', 'Return', 'Back', 'Tab', 'Escape', 'LeftShift', 'RightShift', 'LeftCtrl', 'LeftAlt', 'Capital', 'OemComma', 'OemPeriod', 'Oem2', 'Oem1', 'OemQuotes', 'OemOpenBrackets', 'Oem6', 'Oem5', 'OemMinus', 'OemPlus', 'Oem3', 'Up', 'Down', 'Left', 'Right')) { $Keys.Add($K) }
    return [pscustomobject]@{
        Expected = $Keys.ToArray()
        Optional = @('RightCtrl', 'RightAlt', 'LWin', 'RWin', 'Apps', 'Delete', 'Insert', 'Home', 'End', 'Prior', 'Next', 'Snapshot', 'Scroll', 'Pause', 'F11', 'F12')
    }
}

function Show-DtKeyboardTest {
    $L = Get-DtKeyLayout
    $W = New-DtWindow 'Keyboard test' 900 420
    $Pressed = @{}
    $Tiles = @{}

    $Root = New-Object System.Windows.Controls.DockPanel
    $Info = New-Object System.Windows.Controls.TextBlock
    $Info.Text = Get-DtUiText 'Press every key once. A key turns green when it is detected. Keys that stay grey are not working. (Fn, Windows, Delete and similar keys are optional.)'
    $Info.TextWrapping = 'Wrap'; $Info.Margin = '10'
    [System.Windows.Controls.DockPanel]::SetDock($Info, 'Top'); [void]$Root.Children.Add($Info)

    $Done = New-Object System.Windows.Controls.Button
    $Done.Content = Get-DtUiText 'Finish'; $Done.Margin = '10'; $Done.Height = 34; $Done.Width = 120; $Done.HorizontalAlignment = 'Left'
    [System.Windows.Controls.DockPanel]::SetDock($Done, 'Bottom'); [void]$Root.Children.Add($Done)

    $Wrap = New-Object System.Windows.Controls.WrapPanel
    $Wrap.Margin = '10'
    foreach ($K in $L.Expected) {
        $B = New-Object System.Windows.Controls.Border
        $B.Width = 54; $B.Height = 34; $B.Margin = '3'; $B.CornerRadius = '4'
        $B.Background = [System.Windows.Media.Brushes]::DimGray
        $T = New-Object System.Windows.Controls.TextBlock
        $T.Text = ($K -replace '^D(\d)$', '$1' -replace 'Oem', '').ToString(); $T.HorizontalAlignment = 'Center'; $T.VerticalAlignment = 'Center'; $T.Foreground = [System.Windows.Media.Brushes]::White; $T.FontSize = 11
        $B.Child = $T
        $Tiles[$K] = $B
        [void]$Wrap.Children.Add($B)
    }
    [void]$Root.Children.Add($Wrap)
    $W.Content = $Root

    $W.Add_PreviewKeyDown({
        param($S, $E)
        $Key = $E.Key
        if ($Key -eq [System.Windows.Input.Key]::System) { $Key = $E.SystemKey }
        if ($Key -eq [System.Windows.Input.Key]::ImeProcessed) { $Key = $E.ImeProcessedKey }
        $Name = [string]$Key
        $Pressed[$Name] = $true
        if ($Tiles.ContainsKey($Name)) { $Tiles[$Name].Background = [System.Windows.Media.Brushes]::SeaGreen }
        $E.Handled = $true
    }.GetNewClosure())
    $Done.Add_Click({ $W.Close() }.GetNewClosure())
    [void]$W.ShowDialog()

    if ($Pressed.Count -eq 0) { return (New-TestResult 'Keyboard' 'Keys' 'SKIPPED' 'No key was pressed, so the keyboard was not tested.' '' 'user test') }
    $R = Get-KeyboardResult -Expected $L.Expected -Pressed @($Pressed.Keys) -Optional $L.Optional
    return (New-TestResult 'Keyboard' $R.Name $R.Status $R.Summary $R.Detail 'user test')
}

function Show-DtScreenTest {
    $W = New-Object System.Windows.Window
    $W.WindowStyle = 'None'; $W.WindowState = 'Maximized'; $W.Topmost = $true; $W.ResizeMode = 'NoResize'
    $Colors = @('Black', 'White', 'Red', 'Green', 'Blue', 'Gray')
    $State = @{ I = 0 }
    $W.Background = [System.Windows.Media.Brushes]::Black
    $Hint = New-Object System.Windows.Controls.TextBlock
    $Hint.Text = Get-DtUiText 'Look for dead pixels, bright dots, lines, stains or flicker. Click or press Space for the next colour. Esc finishes.'
    $Hint.Foreground = [System.Windows.Media.Brushes]::Gray; $Hint.Background = [System.Windows.Media.Brushes]::Black
    $Hint.VerticalAlignment = 'Bottom'; $Hint.HorizontalAlignment = 'Center'; $Hint.Margin = '0,0,0,20'; $Hint.Padding = '8'
    $W.Content = $Hint
    $Next = {
        $State.I = $State.I + 1
        if ($State.I -ge $Colors.Count) { $W.Close(); return }
        $W.Background = [System.Windows.Media.BrushConverter]::new().ConvertFromString($Colors[$State.I])
        $Hint.Visibility = 'Collapsed'
    }.GetNewClosure()
    $W.Add_MouseLeftButtonDown($Next)
    $W.Add_KeyDown({ param($S, $E) if ($E.Key -eq 'Escape') { $W.Close() } elseif ($E.Key -eq 'Space' -or $E.Key -eq 'Right') { & $Next } }.GetNewClosure())
    [void]$W.ShowDialog()

    $A = Show-DtAsk 'Did the screen show any dead pixels, bright dots, lines, stains, uneven brightness or flicker?' 'Screen test'
    if ($A -eq 'Cancel') { return (New-TestResult 'Screen' 'Colours' 'SKIPPED' 'The screen test was skipped.' '' 'user test') }
    if ($A -eq 'Yes') { return (New-TestResult 'Screen' 'Colours' 'WARN' 'You reported a screen defect (dead pixels, bright dots, lines, stains or flicker).' '' 'user test') }
    return (New-TestResult 'Screen' 'Colours' 'PASS' 'No screen defect was reported on the colour test.' '' 'user test')
}

function Show-DtTouchpadTest {
    $W = New-DtWindow 'Touchpad and mouse test' 640 460
    $S = @{ Moves = 0; Left = 0; Right = 0; Last = $null }
    $Root = New-Object System.Windows.Controls.DockPanel
    $T = New-Object System.Windows.Controls.TextBlock
    $T.Text = Get-DtUiText 'Draw on the white area with the touchpad. Click the left button and the right button at least once. Then press Finish.'
    $T.TextWrapping = 'Wrap'; $T.Margin = '10'
    [System.Windows.Controls.DockPanel]::SetDock($T, 'Top'); [void]$Root.Children.Add($T)
    $Done = New-Object System.Windows.Controls.Button
    $Done.Content = Get-DtUiText 'Finish'; $Done.Margin = '10'; $Done.Height = 34; $Done.Width = 120; $Done.HorizontalAlignment = 'Left'
    [System.Windows.Controls.DockPanel]::SetDock($Done, 'Bottom'); [void]$Root.Children.Add($Done)
    $Cv = New-Object System.Windows.Controls.Canvas
    $Cv.Background = [System.Windows.Media.Brushes]::White; $Cv.Margin = '10'
    [void]$Root.Children.Add($Cv)
    $W.Content = $Root

    $Cv.Add_MouseMove({
        param($Sd, $E)
        $P = $E.GetPosition($Cv)
        if ($null -ne $S.Last) {
            $Ln = New-Object System.Windows.Shapes.Line
            $Ln.X1 = $S.Last.X; $Ln.Y1 = $S.Last.Y; $Ln.X2 = $P.X; $Ln.Y2 = $P.Y
            $Ln.Stroke = [System.Windows.Media.Brushes]::SteelBlue; $Ln.StrokeThickness = 2
            [void]$Cv.Children.Add($Ln)
        }
        $S.Last = $P; $S.Moves = $S.Moves + 1
    }.GetNewClosure())
    $Cv.Add_MouseLeftButtonDown({ $S.Left = $S.Left + 1; $T.Text = (Get-DtUiText ('Left clicks: {0}   Right clicks: {1}' -f $S.Left, $S.Right)) }.GetNewClosure())
    $Cv.Add_MouseRightButtonDown({ $S.Right = $S.Right + 1; $T.Text = (Get-DtUiText ('Left clicks: {0}   Right clicks: {1}' -f $S.Left, $S.Right)) }.GetNewClosure())
    $Done.Add_Click({ $W.Close() }.GetNewClosure())
    [void]$W.ShowDialog()

    if ($S.Moves -eq 0 -and $S.Left -eq 0 -and $S.Right -eq 0) { return (New-TestResult 'Touchpad' 'Touchpad' 'SKIPPED' 'No input was made, so the touchpad was not tested.' '' 'user test') }
    $Miss = New-Object System.Collections.Generic.List[string]
    if ($S.Moves -lt 20) { $Miss.Add((Get-DtUiText 'movement')) }
    if ($S.Left -lt 1) { $Miss.Add((Get-DtUiText 'left click')) }
    if ($S.Right -lt 1) { $Miss.Add((Get-DtUiText 'right click')) }
    if ($Miss.Count -eq 0) { return (New-TestResult 'Touchpad' 'Touchpad' 'PASS' ('Movement and both buttons worked (left {0}, right {1}).' -f $S.Left, $S.Right) '' 'user test') }
    return (New-TestResult 'Touchpad' 'Touchpad' 'WARN' ('Not detected: ' + ($Miss -join ', ') + '. This may also be a mouse and not the touchpad.') '' 'user test')
}

function New-DtToneWav {
    # Stereo 16-bit 44.1 kHz WAV. Channel: 'L', 'R' or 'B' (both). Returns bytes.
    param([string]$Channel = 'B', [double]$Freq = 440, [double]$Seconds = 1.0)

    $Rate = 44100; $N = [int]($Rate * $Seconds)
    $Ms = New-Object System.IO.MemoryStream
    $Bw = New-Object System.IO.BinaryWriter($Ms)
    $Bw.Write([System.Text.Encoding]::ASCII.GetBytes('RIFF')); $Bw.Write([int](36 + $N * 4)); $Bw.Write([System.Text.Encoding]::ASCII.GetBytes('WAVEfmt '))
    $Bw.Write([int]16); $Bw.Write([int16]1); $Bw.Write([int16]2); $Bw.Write([int]$Rate); $Bw.Write([int]($Rate * 4)); $Bw.Write([int16]4); $Bw.Write([int16]16)
    $Bw.Write([System.Text.Encoding]::ASCII.GetBytes('data')); $Bw.Write([int]($N * 4))
    for ($I = 0; $I -lt $N; $I++) {
        $V = [int16]([math]::Sin(2 * [math]::PI * $Freq * $I / $Rate) * 12000)
        $Z = [int16]0
        if ($Channel -eq 'R') { $Bw.Write($Z) } else { $Bw.Write($V) }
        if ($Channel -eq 'L') { $Bw.Write($Z) } else { $Bw.Write($V) }
    }
    $Bw.Flush()
    return $Ms.ToArray()
}

function Show-DtSpeakerTest {
    $A = Show-DtAsk 'Turn the volume to a comfortable level. You will hear a tone on the LEFT, then on the RIGHT, then on both. Press Yes to start, No to skip.' 'Speaker test'
    if ($A -ne 'Yes') { return (New-TestResult 'Audio' 'Speakers' 'SKIPPED' 'The speaker test was skipped.' '' 'user test') }
    foreach ($Pair in @(@('L', 440), @('R', 660), @('B', 880))) {
        $Bytes = New-DtToneWav -Channel $Pair[0] -Freq $Pair[1] -Seconds 1.0
        $Sp = New-Object System.Media.SoundPlayer((New-Object System.IO.MemoryStream(, $Bytes)))
        $Sp.PlaySync()
        Start-Sleep -Milliseconds 300
    }
    $Q = Show-DtAsk 'Did you hear all three tones (left, right, both), clear and without crackle?' 'Speaker test'
    if ($Q -eq 'Cancel') { return (New-TestResult 'Audio' 'Speakers' 'SKIPPED' 'The speaker answer was skipped.' '' 'user test') }
    if ($Q -eq 'Yes') { return (New-TestResult 'Audio' 'Speakers' 'PASS' 'All three tones were heard clearly.' '' 'user test') }
    return (New-TestResult 'Audio' 'Speakers' 'FAIL' 'The tones were missing on a side or were distorted.' '' 'user test')
}

function Show-DtCameraTest {
    $A = Show-DtAsk 'The Windows Camera app will open. Check that you see a clear picture, then close it and answer. Press Yes to open it, No to skip.' 'Camera test'
    if ($A -ne 'Yes') { return (New-TestResult 'Camera' 'Camera' 'SKIPPED' 'The camera test was skipped.' '' 'user test') }
    try { Start-Process 'microsoft.windows.camera:' -ErrorAction Stop } catch { return (New-TestResult 'Camera' 'Camera' 'UNABLE' ('The Camera app could not be opened: ' + $_.Exception.Message) '' 'user test') }
    $Q = Show-DtAsk 'Did the camera show a clear, normal picture (no black screen, lines or heavy noise)?' 'Camera test'
    if ($Q -eq 'Cancel') { return (New-TestResult 'Camera' 'Camera' 'SKIPPED' 'The camera answer was skipped.' '' 'user test') }
    if ($Q -eq 'Yes') { return (New-TestResult 'Camera' 'Camera' 'PASS' 'The camera showed a clear picture.' '' 'user test') }
    return (New-TestResult 'Camera' 'Camera' 'FAIL' 'The camera did not show a clear picture.' '' 'user test')
}

function Show-DtMicTest {
    $A = Show-DtAsk 'The Windows sound settings will open. Speak or tap near the microphone and watch the Input volume bar move. Press Yes to open it, No to skip.' 'Microphone test'
    if ($A -ne 'Yes') { return (New-TestResult 'Audio' 'Microphone' 'SKIPPED' 'The microphone test was skipped.' '' 'user test') }
    try { Start-Process 'ms-settings:sound' -ErrorAction Stop } catch { return (New-TestResult 'Audio' 'Microphone' 'UNABLE' ('The sound settings could not be opened: ' + $_.Exception.Message) '' 'user test') }
    $Q = Show-DtAsk 'Did the Input volume bar move when you spoke?' 'Microphone test'
    if ($Q -eq 'Cancel') { return (New-TestResult 'Audio' 'Microphone' 'SKIPPED' 'The microphone answer was skipped.' '' 'user test') }
    if ($Q -eq 'Yes') { return (New-TestResult 'Audio' 'Microphone' 'PASS' 'The input level moved when speaking (checked by eye).' '' 'user test') }
    return (New-TestResult 'Audio' 'Microphone' 'FAIL' 'The input level did not move.' '' 'user test')
}

function Show-DtPortsTest {
    $Names = @('USB-A port 1', 'USB-A port 2', 'USB-C port', 'HDMI / video out', 'Headphone jack', 'Card reader', 'Ethernet (LAN)', 'Charging port') | ForEach-Object { Get-DtUiText $_ }
    $LblSkip = Get-DtUiText 'Skip'; $LblOk = Get-DtUiText 'OK'; $LblBad = Get-DtUiText 'Bad'
    $W = New-DtWindow 'Ports test' 520 520
    $Root = New-Object System.Windows.Controls.DockPanel
    $T = New-Object System.Windows.Controls.TextBlock
    $T.Text = Get-DtUiText 'Plug a USB stick, headphones, a cable or a charger into each port and see if it works. Choose OK, Bad, or Skip for a port that does not exist or that you did not test.'
    $T.TextWrapping = 'Wrap'; $T.Margin = '10'
    [System.Windows.Controls.DockPanel]::SetDock($T, 'Top'); [void]$Root.Children.Add($T)
    $Done = New-Object System.Windows.Controls.Button
    $Done.Content = Get-DtUiText 'Finish'; $Done.Margin = '10'; $Done.Height = 34; $Done.Width = 120; $Done.HorizontalAlignment = 'Left'
    [System.Windows.Controls.DockPanel]::SetDock($Done, 'Bottom'); [void]$Root.Children.Add($Done)
    $Grid = New-Object System.Windows.Controls.StackPanel
    $Grid.Margin = '10'
    $Boxes = @{}
    foreach ($N in $Names) {
        $Row = New-Object System.Windows.Controls.DockPanel
        $Row.Margin = '0,4,0,4'
        $Cb = New-Object System.Windows.Controls.ComboBox
        $Cb.Width = 100
        foreach ($O in @($LblSkip, $LblOk, $LblBad)) { [void]$Cb.Items.Add($O) }
        $Cb.SelectedIndex = 0
        [System.Windows.Controls.DockPanel]::SetDock($Cb, 'Right'); [void]$Row.Children.Add($Cb)
        $Lb = New-Object System.Windows.Controls.TextBlock
        $Lb.Text = $N; $Lb.VerticalAlignment = 'Center'
        [void]$Row.Children.Add($Lb)
        $Boxes[$N] = $Cb
        [void]$Grid.Children.Add($Row)
    }
    [void]$Root.Children.Add($Grid)
    $W.Content = $Root
    $Done.Add_Click({ $W.Close() }.GetNewClosure())
    [void]$W.ShowDialog()

    $Items = foreach ($N in $Names) {
        $O = 'NA'
        $Sel = [string]$Boxes[$N].SelectedItem
        if ($Sel -eq $LblOk) { $O = 'OK' } elseif ($Sel -eq $LblBad) { $O = 'Bad' }
        [pscustomobject]@{ Name = $N; Outcome = $O }
    }
    $R = Get-PortTestResult $Items
    return (New-TestResult 'Ports' $R.Name $R.Status $R.Summary $R.Detail 'user test')
}

function Show-DtPhysicalChecklist {
    $Items = @(
        @('ScreenCrack', 'Cracked or badly damaged screen'), @('BodyDent', 'Dents or cracks in the body'),
        @('Scratches', 'Visible scratches or wear on the lid, palm rest or screen'), @('HingeLoose', 'Loose or cracked hinges'),
        @('ScrewsMissing', 'Missing or damaged screws'), @('CoverOpened', 'The bottom cover shows signs of having been opened or repaired'),
        @('Liquid', 'Signs of liquid damage or corrosion'), @('KeysWorn', 'Shiny, worn or replaced keys'),
        @('PortDamage', 'Damaged or loose ports'), @('NoCharger', 'No original charger included'),
        @('BiosPassword', 'BIOS/UEFI setup is password protected'), @('Stickers', 'Missing or tampered serial or warranty stickers')
    )
    $W = New-DtWindow 'Physical inspection' 560 560
    $Root = New-Object System.Windows.Controls.DockPanel
    $T = New-Object System.Windows.Controls.TextBlock
    $T.Text = Get-DtUiText 'Look at the device. Tick every problem you see. Leave everything empty if you see none, then press Finish.'
    $T.TextWrapping = 'Wrap'; $T.Margin = '10'
    [System.Windows.Controls.DockPanel]::SetDock($T, 'Top'); [void]$Root.Children.Add($T)
    $Done = New-Object System.Windows.Controls.Button
    $Done.Content = Get-DtUiText 'Finish'; $Done.Margin = '10'; $Done.Height = 34; $Done.Width = 120; $Done.HorizontalAlignment = 'Left'
    [System.Windows.Controls.DockPanel]::SetDock($Done, 'Bottom'); [void]$Root.Children.Add($Done)
    $Sp = New-Object System.Windows.Controls.StackPanel
    $Sp.Margin = '10'
    $Boxes = @{}
    foreach ($I in $Items) {
        $C = New-Object System.Windows.Controls.CheckBox
        $C.Content = Get-DtUiText $I[1]; $C.Margin = '0,5,0,5'
        $Boxes[$I[0]] = $C
        [void]$Sp.Children.Add($C)
    }
    [void]$Root.Children.Add($Sp)
    $W.Content = $Root
    $Done.Add_Click({ $W.Close() }.GetNewClosure())
    [void]$W.ShowDialog()
    $Checked = @{}
    foreach ($K in $Boxes.Keys) { if ($Boxes[$K].IsChecked) { $Checked[$K] = $true } }
    return @(Get-PhysicalCheckResults $Checked)
}

function Invoke-DtGuidedChecks {
    # Runs the hands-on tests in order. Returns every result. Each step is isolated: a failing window becomes UNABLE, never a pass.
    $Out = New-Object System.Collections.Generic.List[object]
    $Steps = @(
        @('Physical inspection', { Show-DtPhysicalChecklist }), @('Keyboard', { Show-DtKeyboardTest }), @('Screen', { Show-DtScreenTest }),
        @('Touchpad', { Show-DtTouchpadTest }), @('Speakers', { Show-DtSpeakerTest }), @('Microphone', { Show-DtMicTest }),
        @('Camera', { Show-DtCameraTest }), @('Ports', { Show-DtPortsTest })
    )
    foreach ($S in $Steps) {
        try { foreach ($R in @(& $S[1])) { if ($null -ne $R -and $null -ne $R.PSObject.Properties['Status']) { $Out.Add($R) } } }
        catch { $Out.Add((New-TestResult 'Windows' (Get-DtUiText ('Hands-on test: ' + $S[0])) 'UNABLE' (Get-DtUiText ('This test window stopped with an error: ' + $_.Exception.Message)))) }
    }
    return @(ConvertTo-DtUiResults $Out.ToArray())
}
