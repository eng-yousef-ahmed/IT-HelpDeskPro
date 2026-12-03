# ==========================================================
# ADMIN TOOLS
#   - Export Settings (copy of Settings.json into the Reports folder)
#   - Update folder security check (read-only look at who can write to the update share)
#   - Copy ticket text (selected Service Log entry, or the form, as plain text)
#
#   Dot-sourced by IT-HelpDeskPro.ps1 and inlined by build/bundle.py.
# ==========================================================

function Export-AppSettingsFile {
    $Paths = Get-AppStoragePaths
    $Source = Join-Path $Paths.Config 'Settings.json'

    try {
        # Make sure the file reflects the current values, then copy it.
        Save-AppSettings -Settings $script:Settings
        if (-not (Test-Path -LiteralPath $Source)) { Show-AppMessage 'There is no Settings.json to export yet.' 'Settings' 'Information'; return }

        $Dest = Join-Path $Paths.Reports ('Settings_{0}.json' -f (Get-Date -Format 'yyyyMMdd_HHmm'))
        Copy-Item -LiteralPath $Source -Destination $Dest -Force -ErrorAction Stop
        Set-Status ('Settings exported: ' + $Dest)
        Open-PathExternal $Dest
    }
    catch { Show-AppMessage ('Could not export the settings: ' + $_.Exception.Message) 'Settings' 'Error' }
}

# Identities that normally mean "ordinary users". If one of them can write to the update folder,
# anyone can replace the update (and its .sha256 file).
function Get-UpdateFolderSecurityReport {
    param([string]$Folder)

    $Lines = New-Object System.Collections.Generic.List[string]

    if ([string]::IsNullOrWhiteSpace($Folder)) { return @('No update folder is set.') }
    if (-not (Test-Path -LiteralPath $Folder -PathType Container)) { return @('The update folder was not found or is not reachable: ' + $Folder) }

    $Broad = @('Everyone', 'BUILTIN\Users', 'NT AUTHORITY\Authenticated Users', 'NT AUTHORITY\INTERACTIVE')
    $WriteRights = [System.Security.AccessControl.FileSystemRights]::WriteData -bor
                   [System.Security.AccessControl.FileSystemRights]::AppendData -bor
                   [System.Security.AccessControl.FileSystemRights]::Delete -bor
                   [System.Security.AccessControl.FileSystemRights]::ChangePermissions -bor
                   [System.Security.AccessControl.FileSystemRights]::TakeOwnership

    $Risky = New-Object System.Collections.Generic.List[string]
    $AclError = ''

    try {
        $Acl = Get-Acl -LiteralPath $Folder -ErrorAction Stop
        foreach ($Rule in $Acl.Access) {
            if ($Rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }

            $Who = [string]$Rule.IdentityReference
            $IsBroad = ($Broad -contains $Who) -or ($Who -like '*\Domain Users') -or ($Who -like '*\Users')
            if (-not $IsBroad) { continue }

            if (([int]$Rule.FileSystemRights -band [int]$WriteRights) -ne 0) {
                $Risky.Add(('{0} can write here ({1})' -f $Who, $Rule.FileSystemRights))
            }
        }
    }
    catch { $AclError = $_.Exception.Message }

    $Lines.Add('Update folder: ' + $Folder)
    $Exe = @(Get-ChildItem -LiteralPath $Folder -Filter '*.exe' -File -ErrorAction SilentlyContinue)
    foreach ($F in $Exe) {
        if (Test-Path -LiteralPath ($F.FullName + '.sha256')) { $Lines.Add('[OK]   ' + $F.Name + ' has a .sha256 file.') }
        else { $Lines.Add('[WARN] ' + $F.Name + ' has no .sha256 file. Clients will refuse it. Publish again with Publish-Update.ps1.') }
    }
    if ($Exe.Count -eq 0) { $Lines.Add('[WARN] No .exe found in the folder.') }

    if ($AclError.Length -gt 0) {
        $Lines.Add('[N/A]  Could not read the folder permissions: ' + $AclError)
    }
    elseif ($Risky.Count -eq 0) {
        $Lines.Add('[OK]   No ordinary-user group (Everyone, Users, Authenticated Users, Domain Users) has write access in the folder permissions.')
        $Lines.Add('Note: share-level permissions are separate. Check them too (see docs/ADMIN-GUIDE.md).')
    }
    else {
        foreach ($R in $Risky) { $Lines.Add('[WARN] ' + $R) }
        $Lines.Add('Anyone with write access can replace the update. Give staff Read & execute only (docs/ADMIN-GUIDE.md).')
    }
    $Lines.Add('This check only reads; nothing was changed.')

    return $Lines.ToArray()
}

function Start-UpdateFolderCheck {
    $Folder = ([string]$script:UI.txtSetUpdate.Text).Trim()
    $Text = (Get-UpdateFolderSecurityReport -Folder $Folder) -join "`r`n"
    $script:UI.txtUpdateOutput.Text = $Text
    Write-AppLog -Source 'Update' -Message 'Update folder security check ran.'
}

function Copy-LogTicketText {
    $Row = Get-SelectedRow 'dgLog'

    if ($null -ne $Row) {
        $Client = [string]$Row['Client']; $Device = [string]$Row['Device']; $Tech = [string]$Row['Tech']
        $Issue = [string]$Row['Issue']; $Action = [string]$Row['Action']; $Status = [string]$Row['Status']; $When = [string]$Row['Date']
    }
    else {
        $Client = [string]$script:UI.txtLogClient.Text; $Device = [string]$script:UI.txtLogDevice.Text; $Tech = [string]$script:UI.txtLogTech.Text
        $Issue = [string]$script:UI.txtLogIssue.Text; $Action = [string]$script:UI.txtLogAction.Text; $Status = (Get-LogStatusFromForm); $When = (Get-Date -Format 'yyyy-MM-dd HH:mm')
    }

    if ([string]::IsNullOrWhiteSpace($Issue) -and [string]::IsNullOrWhiteSpace($Action)) {
        Show-AppMessage 'Select an entry in the list, or fill in the issue and action first.' 'Service log' 'Information'
        return
    }

    $Text = @(
        ('Date:    ' + $When),
        ('Client:  ' + $Client),
        ('Device:  ' + $Device),
        ('Tech:    ' + $Tech),
        ('Status:  ' + $Status),
        ('Issue:   ' + $Issue),
        ('Action:  ' + $Action)
    ) -join "`r`n"

    try { [System.Windows.Clipboard]::SetText($Text); Set-Status 'Ticket text copied to the clipboard.' }
    catch { Show-AppMessage ('Could not copy: ' + $_.Exception.Message) 'Service log' 'Error' }
}

# When UAC was answered with another account, "current user" settings and folders belong to THAT account.
# Returns a warning text for the confirmation dialog, or '' when it is the same user (or it cannot be told).
function Get-OtherUserNote {
    try {
        $Mine = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $Session = (Get-Process -Id $PID).SessionId
        $Shell = @(Get-CimInstance Win32_Process -Filter ("Name='explorer.exe' AND SessionId={0}" -f $Session) -ErrorAction Stop)[0]
        if ($null -eq $Shell) { return '' }
        $Sid = [string](Invoke-CimMethod -InputObject $Shell -MethodName GetOwnerSid -ErrorAction Stop).Sid
        if (-not $Sid -or $Sid -eq $Mine) { return '' }
        $User = [string](Invoke-CimMethod -InputObject $Shell -MethodName GetOwner -ErrorAction Stop).User
        return (Get-UiString ("WARNING: the program runs as '{0}', but '{1}' is signed in to Windows. Per-user changes will apply to '{0}', not to '{1}'." -f $env:USERNAME, $User))
    }
    catch { return '' }
}
