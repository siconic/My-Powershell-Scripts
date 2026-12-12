# =====================================================================
# Intune Remediations - Detection Script
# Purpose:
#   - Check whether desired account exists
#   - Check whether desired account is a Local Administrator
#
# Exit 0 = Compliant
# Exit 1 = Non-Compliant
# =====================================================================

$ErrorActionPreference = "Stop"

$AccountName = "test"
$AdministratorsSID = "S-1-5-32-544"

try {

    # ---------------------------------------------------------------
    # Check whether local account exists
    # ---------------------------------------------------------------

    $LocalUser = Get-LocalUser `
        -Name $AccountName `
        -ErrorAction SilentlyContinue

    if ($null -eq $LocalUser) {

        Write-Output "Non-Compliant: Local account '$AccountName' does not exist."
        Exit 1
    }

    # ---------------------------------------------------------------
    # Check Local Administrators membership
    # ---------------------------------------------------------------

    # Get-LocalGroupMember is not used: it fails with error 1789 when the
    # group has a domain member and no domain controller can be reached
    # (devices off the corporate network). The WinNT ADSI provider returns
    # each member's SID without a name lookup.

    $AdminGroupName = (New-Object System.Security.Principal.SecurityIdentifier $AdministratorsSID).Translate(
        [System.Security.Principal.NTAccount]).Value.Split('\')[-1]

    $AdminGroup = [ADSI]"WinNT://$env:COMPUTERNAME/$AdminGroupName,group"

    $AdminSids = New-Object System.Collections.Generic.List[string]

    foreach ($Member in @($AdminGroup.Invoke('Members'))) {

        try {

            $SidBytes = $Member.GetType().InvokeMember('objectSid', 'GetProperty', $null, $Member, $null)
            $AdminSids.Add((New-Object System.Security.Principal.SecurityIdentifier($SidBytes, 0)).Value)
        }
        catch {

            # Member SID could not be read; it cannot be the local account.
        }
    }

    if ($AdminSids -notcontains $LocalUser.SID.Value) {

        Write-Output "Non-Compliant: '$AccountName' exists but is not a member of Local Administrators."
        Exit 1
    }

    # ---------------------------------------------------------------
    # Compliant
    # ---------------------------------------------------------------

    Write-Output "Compliant: '$AccountName' exists and is a member of Local Administrators."
    Exit 0

}
catch {

    Write-Output "Detection failed: $($_.Exception.Message)"
    Exit 1
}
