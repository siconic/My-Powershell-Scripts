# Win32 app install script: copies the rename files and registers the RenameHost scheduled task.
# Settings come from Settings.psd1 in the package folder (the folder this script runs from).
# Can be run again (reinstall): existing files and the existing task are replaced.
# Exit 0 = success, Exit 1 = failure

# Intune starts install commands as a 32-bit process on 64-bit Windows. Restart in 64-bit PowerShell
# so the registry values go to HKLM\SOFTWARE (not WOW6432Node), where the other scripts read them.
if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess)
{
    & "$env:WINDIR\Sysnative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath
    exit $LASTEXITCODE
}

$TaskName = "RenameHost"
$RegistryPath = "HKLM:\SOFTWARE\Packages\HostRename"
$Files = @("Settings.psd1", "RenameHost.xml", "RenameComputer.ps1", "ServiceUI.exe")

# Rights a computer account needs on its own AD object to rename itself (see README.md,
# "Active Directory permission"). Validated writes are control access rights, identified by these GUIDs.
$ValidatedWriteDnsHostName = [Guid]'72e39547-7b18-11d1-adef-00c04fd8d5cd'
$ValidatedWriteSpn = [Guid]'f3a64788-5306-11d1-a9c5-00c04fd8d5cd'
$ComputerClassGuid = [Guid]'bf967a86-0de6-11d0-a285-00aa003049e2'

function Test-ValidatedWrite
{
    # True when an Allow ACE gives one of the SIDs the validated write $RightGuid on this computer object.
    # A matching Deny ACE returns False (Deny is checked first by Windows in a canonical ACL).
    param(
        $Rules,
        [string[]]$Sids,
        [Guid]$RightGuid
    )

    $Allowed = $false
    foreach ($Rule in $Rules)
    {
        if ($Sids -notcontains $Rule.IdentityReference.Value) { continue }
        if (($Rule.ActiveDirectoryRights -band [System.DirectoryServices.ActiveDirectoryRights]::Self) -eq 0) { continue }
        if ($Rule.ObjectType -ne [Guid]::Empty -and $Rule.ObjectType -ne $RightGuid) { continue }
        if ($Rule.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::InheritOnly) { continue }
        if ($Rule.InheritedObjectType -ne [Guid]::Empty -and $Rule.InheritedObjectType -ne $ComputerClassGuid) { continue }

        if ($Rule.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Deny) { return $false }
        $Allowed = $true
    }
    return $Allowed
}

function Test-SelfRenamePermission
{
    # Checks whether this computer's account may rename its own AD computer object, the way
    # RenameComputer.ps1 does it (Rename-Computer as SYSTEM, without -DomainCredential).
    # The installer runs as SYSTEM, so every LDAP call here uses the computer account (DOMAIN\NAME$).
    # Returns 'Granted', 'Missing', 'NotDomainJoined' or 'Unknown'. Messages go to the log through Write-Host.

    $ComputerSystem = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
    if (-not $ComputerSystem.PartOfDomain)
    {
        Write-Host "AD permission check: the device is not joined to a domain. No AD permission is needed."
        return 'NotDomainJoined'
    }

    try
    {
        $Searcher = New-Object System.DirectoryServices.DirectorySearcher
        $Searcher.Filter = "(&(objectCategory=computer)(sAMAccountName=$($env:COMPUTERNAME)`$))"
        $Result = $Searcher.FindOne()
        if (-not $Result)
        {
            Write-Host "AD permission check: computer object '$($env:COMPUTERNAME)`$' was not found in domain '$($ComputerSystem.Domain)'."
            return 'Unknown'
        }

        $Entry = $Result.GetDirectoryEntry()
        $Entry.Options.SecurityMasks = [System.DirectoryServices.SecurityMasks]::Dacl
        $Entry.RefreshCache(@('allowedAttributesEffective', 'objectSid', 'tokenGroups', 'distinguishedName'))
        Write-Host "AD permission check: computer object '$($Entry.Properties['distinguishedName'][0])'."

        # allowedAttributesEffective: attributes the caller (this computer account) may write on the object, computed by the DC
        $Writable = @($Entry.Properties['allowedAttributesEffective'] | ForEach-Object { "$_".ToLowerInvariant() })

        # SIDs that apply to the computer account: SELF, Everyone, Authenticated Users, its own SID and its groups
        $Sids = @('S-1-5-10', 'S-1-1-0', 'S-1-5-11')
        $Sids += (New-Object System.Security.Principal.SecurityIdentifier($Entry.Properties['objectSid'][0], 0)).Value
        foreach ($GroupSid in $Entry.Properties['tokenGroups'])
        {
            $Sids += (New-Object System.Security.Principal.SecurityIdentifier($GroupSid, 0)).Value
        }
        $Rules = $Entry.ObjectSecurity.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])

        # Write property also covers the validated writes, so either one is enough for dNSHostName and servicePrincipalName
        $Checks = [ordered]@{
            'Write sAMAccountName'                       = ($Writable -contains 'samaccountname')
            'Validated write to DNS host name'           = (($Writable -contains 'dnshostname') -or (Test-ValidatedWrite -Rules $Rules -Sids $Sids -RightGuid $ValidatedWriteDnsHostName))
            'Validated write to service principal name'  = (($Writable -contains 'serviceprincipalname') -or (Test-ValidatedWrite -Rules $Rules -Sids $Sids -RightGuid $ValidatedWriteSpn))
        }

        $Missing = @()
        foreach ($Name in $Checks.Keys)
        {
            if ($Checks[$Name])
            {
                Write-Host "AD permission check: '$Name' granted."
            }
            else
            {
                Write-Host "AD permission check: '$Name' MISSING."
                $Missing += $Name
            }
        }

        if ($Missing.Count -gt 0)
        {
            Write-Host "WARNING: This computer cannot rename its own AD computer object. The rename will fail with 'Access is denied'"
            Write-Host "         until SELF is granted these rights on computer objects in its OU: $($Missing -join ', ')."
            Write-Host "         See 'Active Directory permission' in README.md. The task stays installed and retries after the fix."
            return 'Missing'
        }

        Write-Host "AD permission check: this computer may rename its own AD computer object."
        return 'Granted'
    }
    catch
    {
        Write-Host "WARNING: AD permission check could not run: $($_.Exception.Message)"
        Write-Host "         This is expected when no domain controller is reachable (off network, no VPN). The rename itself also needs a domain controller."
        return 'Unknown'
    }
}

try
{
    $Settings = Import-PowerShellDataFile -Path (Join-Path $PSScriptRoot "Settings.psd1") -ErrorAction Stop
}
catch
{
    Write-Output "ERROR: Cannot read Settings.psd1 in '$PSScriptRoot': $($_.Exception.Message)"
    exit 1
}

$OrgName = $Settings.OrgName
if ($OrgName -notmatch '^[A-Za-z0-9_-]+$')
{
    Write-Output "ERROR: OrgName '$OrgName' in Settings.psd1 may contain only letters, digits, - and _."
    exit 1
}

if ($Settings.HostnamePrefix -and $Settings.HostnamePrefix -notmatch '^[A-Za-z0-9-]{1,5}$')
{
    Write-Output "ERROR: HostnamePrefix '$($Settings.HostnamePrefix)' in Settings.psd1 must be 1 to 5 letters, digits or -."
    exit 1
}

$BaseFolder = "C:\ProgramData\$OrgName"
$InstallFolder = "$BaseFolder\RenameHost"
$LogFolder = "$BaseFolder\Log"
$LogPath = "$LogFolder\RenameInstall.log"

foreach ($Folder in @($BaseFolder, $InstallFolder, $LogFolder))
{
    if (!(Test-Path -Path $Folder))
    {
        New-Item -ItemType Directory -Path $Folder -Force | Out-Null
        Write-Output "Folder '$Folder' created."
    }
}

Start-Transcript -Path $LogPath -Append | Out-Null

try
{
    foreach ($File in $Files)
    {
        Copy-Item -Path (Join-Path $PSScriptRoot $File) -Destination $InstallFolder -Force -ErrorAction Stop
        Write-Output "Copied '$File' to '$InstallFolder'."
    }

    # RenameHost.xml has the token __ORGNAME__ in its paths; it is replaced with OrgName here
    $TaskXml = (Get-Content (Join-Path $InstallFolder "RenameHost.xml") -Raw -ErrorAction Stop).Replace("__ORGNAME__", $OrgName)
    Register-ScheduledTask -Xml $TaskXml -TaskName $TaskName -TaskPath "\" -User "SYSTEM" -Force -ErrorAction Stop | Out-Null
    Write-Output "Scheduled task '$TaskName' registered."

    # Record the install folder. detection.ps1 and Uninstall.ps1 read it from here,
    # because Intune runs detection.ps1 outside the package folder.
    if (!(Test-Path $RegistryPath))
    {
        New-Item -Path $RegistryPath -Force -ErrorAction Stop | Out-Null
    }
    New-ItemProperty -Path $RegistryPath -Name "InstallFolder" -Value $InstallFolder -PropertyType String -Force -ErrorAction Stop | Out-Null
    New-ItemProperty -Path $RegistryPath -Name "OrgName" -Value $OrgName -PropertyType String -Force -ErrorAction Stop | Out-Null
    Write-Output "Install folder recorded in '$RegistryPath'."

    # Check the AD permission for the self-rename. A missing permission is logged and recorded, but the
    # install does not fail: the task must stay in place so it can rename the device once the OU is fixed,
    # and a failed install would only make Intune retry an install that cannot fix AD permissions.
    $PermissionStatus = 'Unknown'
    try
    {
        $PermissionStatus = Test-SelfRenamePermission
    }
    catch
    {
        Write-Output "WARNING: AD permission check could not run: $($_.Exception.Message)"
    }
    New-ItemProperty -Path $RegistryPath -Name "ADPermission" -Value $PermissionStatus -PropertyType String -Force -ErrorAction Stop | Out-Null
    Write-Output "AD permission check result '$PermissionStatus' recorded in '$RegistryPath'."

    Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
    Write-Output "Scheduled task '$TaskName' started."
}
catch
{
    Write-Output "ERROR: $($_.Exception.Message)"
    Stop-Transcript | Out-Null
    exit 1
}

Stop-Transcript | Out-Null
exit 0
