#Requires -RunAsAdministrator

<#
.SYNOPSIS
    Collects Microsoft Autopilot, Entra ID, Intune, and enrollment diagnostics.

.DESCRIPTION
    Run in an elevated PowerShell window on the affected device, ideally while the
    affected user is still signed in (some items are collected in that user's context).

.OUTPUTS
    ZIP archive containing:
    - CollectionInfo.txt          Who ran it, which user was signed in, times (local and UTC)
    - dsregcmd-status.txt         dsregcmd as the admin running this script
    - User\                       dsregcmd and whoami as the SIGNED-IN USER (PRT state)
    - EventLogs\                  Autopilot, MDM, device registration, AAD, Group Policy,
                                  User Profile, Shell-Core, network, Task Scheduler, System, Application,
                                  DHCP, wired 802.1X, NCSI, Windows VPN client
    - CitrixVPN\Network\          Adapters, filter bindings, interface metrics, IP config, routes, ARP,
                                  DNS servers, NRPT, DNS tests, 802.1X, WFP filters
    - CitrixVPN\Citrix\           Citrix Secure Access versions, services, drivers, registry,
                                  device and user log folders, installer logs
    - CitrixVPN\                  Windows built-in VPN profiles
    - EventLogs\Security-Logons   Filtered sign-in, sign-out, lock and unlock events + readable CSV
    - GroupPolicy\                gpresult for computer and signed-in user
    - MDMDiag\                    MDMDiagReport.html and related files
    - AutopilotDiag.cab           MDM diagnostic CAB (Autopilot, enrollment, provisioning)
    - IntuneManagementExtension\  All IME logs (Win32 apps, Remediations, Wait-HybridJoin)
    - Network\                    ipconfig, proxy, DC locator, endpoint tests
    - Registry\                   Enrollment, Autopilot, OOBE, setup state, IME, HybridJoinWait
    - AutopilotProfile\           Autopilot profile JSON files
    - Panther\                    Setup logs (Rollback folder excluded)
    - Certificates.txt, LocalAdministrators.txt, AutomaticDeviceJoinTask.txt,
      TimeZone.txt, ComputerInfo.txt, ComputerSystem.txt, BIOS.txt

.NOTES
    Recommended for post-Autopilot troubleshooting.
    The user-context step briefly opens a command window in the signed-in user's session.
#>

# =====================================================================
# Settings
# =====================================================================

$OrgName          = 'COMPANY'  # Registry folder used by Wait-HybridJoin (HKLM\SOFTWARE\<OrgName>\HybridJoinWait).
$SecurityDaysBack = 7        # How many days of sign-in events to export from the Security log.
$MaxLogFileMB     = 50       # Citrix and VPN log files larger than this are skipped.

$EndpointsToTest = @(
    'login.microsoftonline.com'
    'enterpriseregistration.windows.net'
    'device.login.microsoftonline.com'
    'enrollment.manage.microsoft.com'
    'manage.microsoft.com'
    # Add your federation identity provider if you use one, for example:
    # 'yourtenant.okta.com'
)

# =====================================================================
# Setup
# =====================================================================

$Timestamp  = Get-Date -Format "yyyyMMdd_HHmmss"
$OutputRoot = "C:\Temp\AutopilotCollection_$Timestamp"

New-Item -ItemType Directory -Path $OutputRoot -Force | Out-Null

# Record everything shown in this window (including warnings and errors) into the collection.
try { Start-Transcript -Path (Join-Path $OutputRoot "Transcript.txt") -Force | Out-Null } catch { }

# Lists items that were looked for but are not on this device (instead of showing warnings).
$NotFoundFile = Join-Path $OutputRoot "NotFound.txt"
function Add-NotFound
{
    param([string]$Item)
    "$(Get-Date -Format 'HH:mm:ss')  $Item" | Out-File -FilePath $NotFoundFile -Append
}

function Export-RegKey
{
    # Exports a registry key if it exists. Missing keys are listed in NotFound.txt.
    param([string]$Key, [string]$File)
    if (-not (Test-Path "Registry::$Key"))
    {
        Add-NotFound "Registry key: $Key"
        return
    }
    reg export $Key $File /y 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Warning "Registry export failed: $Key (exit code $LASTEXITCODE)" }
}

Write-Host "Collecting Autopilot diagnostics..." -ForegroundColor Green

function New-SubFolder
{
    param([string]$Name)
    $Path = Join-Path $OutputRoot $Name
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
    return $Path
}

function Invoke-ToFile
{
    # Runs a native command and saves its output (stdout and stderr) to a file.
    param([string]$File, [scriptblock]$Command)
    try
    {
        & $Command 2>&1 | Out-File -FilePath $File -Width 4096
        if ($LASTEXITCODE -and $LASTEXITCODE -ne 0)
        {
            "`r`n[Exit code: $LASTEXITCODE]" | Out-File -FilePath $File -Append
        }
    }
    catch
    {
        "FAILED: $($_.Exception.Message)" | Out-File -FilePath $File
    }
}

# Domain and signed-in user
$CS     = Get-CimInstance Win32_ComputerSystem
$Domain = $CS.Domain

$SignedInUser = $CS.UserName
if (-not $SignedInUser)
{
    # Win32_ComputerSystem.UserName is empty for Remote Desktop sessions. Use the owner of explorer.exe instead.
    $Explorer = Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($Explorer)
    {
        $Owner = Invoke-CimMethod -InputObject $Explorer -MethodName GetOwner -ErrorAction SilentlyContinue
        if ($Owner -and $Owner.User) { $SignedInUser = "$($Owner.Domain)\$($Owner.User)" }
    }
}

# During Autopilot / OOBE (for example Shift+F10 on the ESP screen) the session belongs to the
# temporary account defaultuser0. It is not a real user, so the user-context steps are skipped.
$DuringOobe = $false
if ($SignedInUser -match '\\defaultuser\d*$')
{
    $DuringOobe   = $true
    $SignedInUser = $null
}

# =====================================================================
# Collection Info
# =====================================================================

$Now = Get-Date
@(
    "Collected (local) : $($Now.ToString('yyyy-MM-dd HH:mm:ss'))"
    "Collected (UTC)   : $($Now.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss'))"
    "Time zone         : $((Get-TimeZone).Id)"
    "Computer          : $env:COMPUTERNAME"
    "AD domain         : $Domain"
    "Run by (admin)    : $([Security.Principal.WindowsIdentity]::GetCurrent().Name)"
    "Signed-in user    : $(if ($SignedInUser) { $SignedInUser } elseif ($DuringOobe) { 'NONE (collected during OOBE/ESP as defaultuser0)' } else { 'NONE DETECTED' })"
    "Last boot         : $((Get-CimInstance Win32_OperatingSystem).LastBootUpTime)"
) | Out-File (Join-Path $OutputRoot "CollectionInfo.txt")

# =====================================================================
# Device Registration Status (admin context)
# =====================================================================

Write-Host "Collecting dsregcmd status..."

cmd /c "dsregcmd /status > `"$OutputRoot\dsregcmd-status.txt`""

# =====================================================================
# NEW: Signed-in user context (dsregcmd + whoami)
# The admin-context dsregcmd shows the ADMIN's PRT, not the user's.
# This runs a one-time scheduled task as the signed-in user to capture the user's state.
# =====================================================================

$UserFolder = New-SubFolder "User"

if ($SignedInUser)
{
    Write-Host "Collecting dsregcmd as signed-in user $SignedInUser..."

    $TaskName   = "AutopilotCollect_User_$Timestamp"
    # Public Documents is writable by standard users, so the user-context task can save its output there.
    $TempPrefix = Join-Path "$env:PUBLIC\Documents" "AutopilotCollect_$Timestamp"
    $DsregFile  = "$TempPrefix`_dsregcmd.txt"
    $WhoamiFile = "$TempPrefix`_whoami.txt"
    $DoneFile   = "$TempPrefix`_done.txt"

    try
    {
        $Arg = "/c dsregcmd /status > `"$DsregFile`" 2>&1 & whoami /all > `"$WhoamiFile`" 2>&1 & echo done > `"$DoneFile`""
        $Action    = New-ScheduledTaskAction -Execute "cmd.exe" -Argument $Arg
        $Principal = New-ScheduledTaskPrincipal -UserId $SignedInUser -LogonType Interactive -RunLevel Limited
        $Settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 2)

        Register-ScheduledTask -TaskName $TaskName -Action $Action -Principal $Principal -Settings $Settings -Force | Out-Null
        Start-ScheduledTask -TaskName $TaskName

        # Wait up to 60 seconds for the task to finish.
        $Deadline = (Get-Date).AddSeconds(60)
        while (-not (Test-Path $DoneFile) -and (Get-Date) -lt $Deadline) { Start-Sleep -Seconds 2 }

        if (Test-Path $DsregFile)  { Move-Item $DsregFile  (Join-Path $UserFolder "dsregcmd-status-user.txt") -Force }
        if (Test-Path $WhoamiFile) { Move-Item $WhoamiFile (Join-Path $UserFolder "whoami-user.txt") -Force }
        if (Test-Path $DoneFile)   { Remove-Item $DoneFile -Force }
        else { Write-Warning "User-context task did not finish within 60 seconds." }
    }
    catch
    {
        Write-Warning "User-context collection failed: $($_.Exception.Message)"
        "FAILED: $($_.Exception.Message)" | Out-File (Join-Path $UserFolder "ERROR.txt")
    }
    finally
    {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    }
}
else
{
    if ($DuringOobe)
    {
        Write-Host "Running during OOBE/ESP (defaultuser0). Skipping user-context collection."
        "Collected during OOBE/ESP as defaultuser0. No real user was signed in, so user-context items were skipped." |
            Out-File (Join-Path $UserFolder "NO-USER.txt")
    }
    else
    {
        Write-Warning "No signed-in user found. Skipping user-context collection."
        "No signed-in user was found when the script ran." | Out-File (Join-Path $UserFolder "NO-USER.txt")
    }
}

# =====================================================================
# Event Logs
# =====================================================================

$LogsFolder = New-SubFolder "EventLogs"

$EventLogs = @(
    @{ Name = "Autopilot";              Log = "Microsoft-Windows-ModernDeployment-Diagnostics-Provider/Autopilot" }
    @{ Name = "MDM";                    Log = "Microsoft-Windows-DeviceManagement-Enterprise-Diagnostics-Provider/Admin" }
    @{ Name = "MDM-Operational";        Log = "Microsoft-Windows-DeviceManagement-Enterprise-Diagnostics-Provider/Operational" }   # NEW
    @{ Name = "UserDeviceRegistration"; Log = "Microsoft-Windows-User Device Registration/Admin" }
    @{ Name = "AAD";                    Log = "Microsoft-Windows-AAD/Operational" }
    @{ Name = "GroupPolicy";            Log = "Microsoft-Windows-GroupPolicy/Operational" }                                      # NEW
    @{ Name = "UserProfileService";     Log = "Microsoft-Windows-User Profile Service/Operational" }                             # NEW
    @{ Name = "ShellCore";              Log = "Microsoft-Windows-Shell-Core/Operational" }                                       # NEW
    @{ Name = "WLAN-AutoConfig";        Log = "Microsoft-Windows-WLAN-AutoConfig/Operational" }                                  # NEW
    @{ Name = "NetworkProfile";         Log = "Microsoft-Windows-NetworkProfile/Operational" }                                   # NEW
    @{ Name = "TaskScheduler";          Log = "Microsoft-Windows-TaskScheduler/Operational" }                                    # NEW (off by default)
    @{ Name = "Dhcp-Admin";             Log = "Microsoft-Windows-Dhcp-Client/Admin" }                                            # VPN/network: DHCP failures
    @{ Name = "Dhcp-Operational";       Log = "Microsoft-Windows-Dhcp-Client/Operational" }                                      # VPN/network
    @{ Name = "Wired-AutoConfig";       Log = "Microsoft-Windows-Wired-AutoConfig/Operational" }                                 # VPN/network: wired 802.1X
    @{ Name = "NCSI";                   Log = "Microsoft-Windows-NCSI/Operational" }                                             # VPN/network: internet detection
    @{ Name = "VPN-Client";             Log = "Microsoft-Windows-VPN-Client/Operational" }                                       # VPN/network: Windows VPN client
    @{ Name = "System";                 Log = "System" }                                                                         # NEW
    @{ Name = "Application";            Log = "Application" }                                                                    # NEW
)

foreach ($Evt in $EventLogs)
{
    $File = Join-Path $LogsFolder "$($Evt.Name).evtx"

    # Some logs do not exist on every Windows build. List those in NotFound.txt instead of warning.
    if (-not (Get-WinEvent -ListLog $Evt.Log -ErrorAction SilentlyContinue))
    {
        Add-NotFound "Event log: $($Evt.Log)"
        continue
    }

    wevtutil epl $Evt.Log $File /ow:true 2>$null

    # try/catch does not catch failures of .exe tools, so check the exit code.
    if ($LASTEXITCODE -ne 0) { Write-Warning "Not exported: $($Evt.Name) (log missing or exit code $LASTEXITCODE)" }
    else { Write-Host "Exported: $($Evt.Name)" }
}

# Task Scheduler Operational log is off by default. Note its state so an empty file is not misread.
$TsLog = Get-WinEvent -ListLog "Microsoft-Windows-TaskScheduler/Operational" -ErrorAction SilentlyContinue
if ($TsLog -and -not $TsLog.IsEnabled)
{
    "Task Scheduler Operational log is DISABLED on this device, so TaskScheduler.evtx is empty." |
        Out-File (Join-Path $LogsFolder "TaskScheduler-DISABLED.txt")
}

# =====================================================================
# NEW: Security log - sign-in events only
# 4624 sign-in, 4625 failed sign-in, 4634/4647 sign-out, 4800/4801 lock/unlock
# =====================================================================

Write-Host "Exporting sign-in events from the Security log ($SecurityDaysBack days)..."

$Ms = $SecurityDaysBack * 24 * 60 * 60 * 1000
$Query = "*[System[(EventID=4624 or EventID=4625 or EventID=4634 or EventID=4647 or EventID=4800 or EventID=4801) and TimeCreated[timediff(@SystemTime) <= $Ms]]]"

wevtutil epl Security (Join-Path $LogsFolder "Security-Logons.evtx") /q:"$Query" /ow:true 2>$null
if ($LASTEXITCODE -ne 0) { Write-Warning "Security log export failed (exit code $LASTEXITCODE)" }

# Readable CSV of interactive sign-ins only (skips service and computer accounts).
# Logon types: 2 = Interactive, 7 = Unlock, 10 = Remote Desktop, 11 = CACHED (no DC/network at sign-in)
$LogonTypeNames = @{ '2' = 'Interactive'; '7' = 'Unlock'; '10' = 'RemoteDesktop'; '11' = 'CachedInteractive' }
try
{
    $Start = (Get-Date).AddDays(-$SecurityDaysBack)
    Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = 4624, 4625, 4800, 4801; StartTime = $Start } -ErrorAction Stop |
        ForEach-Object {
            $X = [xml]$_.ToXml()
            $D = @{}
            foreach ($N in $X.Event.EventData.Data) { $D[$N.Name] = $N.'#text' }
            $Type = $D['LogonType']
            if ($_.Id -in 4800, 4801 -or $Type -in '2', '7', '10', '11')
            {
                [pscustomobject]@{
                    TimeLocal = $_.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')
                    TimeUTC   = $_.TimeCreated.ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss')
                    EventId   = $_.Id
                    Event     = switch ($_.Id) { 4624 { 'SignIn' } 4625 { 'FailedSignIn' } 4800 { 'Locked' } 4801 { 'Unlocked' } }
                    LogonType = if ($Type) { "$Type ($($LogonTypeNames[$Type]))" } else { '' }
                    User      = "$($D['TargetDomainName'])\$($D['TargetUserName'])"
                    Status    = $D['Status']
                    SubStatus = $D['SubStatus']
                }
            }
        } |
        Sort-Object TimeLocal |
        Export-Csv (Join-Path $LogsFolder "Security-Logons-Interactive.csv") -NoTypeInformation
}
catch
{
    Write-Warning "Could not build sign-in summary: $($_.Exception.Message)"
}

# =====================================================================
# NEW: Group Policy results
# =====================================================================

Write-Host "Collecting Group Policy results..."

$GpFolder = New-SubFolder "GroupPolicy"

gpresult /scope computer /h (Join-Path $GpFolder "gpresult-computer.html") /f 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Warning "gpresult (computer) exit code: $LASTEXITCODE" }

if ($SignedInUser)
{
    gpresult /user $SignedInUser /scope user /h (Join-Path $GpFolder "gpresult-user.html") /f 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Warning "gpresult (user) exit code: $LASTEXITCODE. The user may not have Group Policy data yet." }
}

# =====================================================================
# Intune Management Extension Logs
# =====================================================================

$ImeSource = "C:\ProgramData\Microsoft\IntuneManagementExtension\Logs"
$ImeDest   = Join-Path $OutputRoot "IntuneManagementExtension"

if (Test-Path $ImeSource)
{
    Write-Host "Collecting IME logs..."

    # Create the destination folder first. Without this, Copy-Item creates a single FILE
    # and each log overwrites the previous one.
    New-Item -ItemType Directory -Path $ImeDest -Force | Out-Null

    Copy-Item `
        -Path "$ImeSource\*" `
        -Destination $ImeDest `
        -Recurse `
        -Force `
        -ErrorAction SilentlyContinue
}

# =====================================================================
# Panther Logs (CHANGED: Rollback folder excluded; UnattendGC is included as a subfolder)
# =====================================================================

Write-Host "Collecting Panther logs..."

$PantherDest = New-SubFolder "Panther"

if (Test-Path "C:\Windows\Panther")
{
    robocopy "C:\Windows\Panther" $PantherDest /E /XD Rollback /R:0 /W:0 /NFL /NDL /NJH /NJS /NP | Out-Null
    # robocopy exit codes 0-7 mean success; 8 or higher means some files failed (usually locked files).
    if ($LASTEXITCODE -ge 8) { Write-Warning "Some Panther files could not be copied (robocopy exit code $LASTEXITCODE)" }
}

# =====================================================================
# NEW: Autopilot profile files
# =====================================================================

$ApProfileFolder = New-SubFolder "AutopilotProfile"

foreach ($Pattern in @("C:\Windows\ServiceState\wmansvc\*.json", "C:\Windows\Provisioning\Autopilot\*.json"))
{
    Copy-Item -Path $Pattern -Destination $ApProfileFolder -Force -ErrorAction SilentlyContinue
}

# =====================================================================
# Registry
# =====================================================================

$RegFolder = New-SubFolder "Registry"

Write-Host "Exporting registry data..."

$RegistryExports = [ordered]@{
    "Enrollments.reg"           = "HKLM\SOFTWARE\Microsoft\Enrollments"
    "Autopilot.reg"             = "HKLM\SOFTWARE\Microsoft\Provisioning\Diagnostics\AutoPilot"
    "OOBE.reg"                  = "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\OOBE"
    "SetupState.reg"            = "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\State"
    "HybridJoinWait.reg"        = "HKLM\SOFTWARE\$OrgName\HybridJoinWait"
    "IntuneManagementExt.reg"   = "HKLM\SOFTWARE\Microsoft\IntuneManagementExtension"            # NEW: Win32 app and Remediation state
    "PolicyManager-current.reg" = "HKLM\SOFTWARE\Microsoft\PolicyManager\current\device"        # NEW: MDM policies applied to the device
}

foreach ($Item in $RegistryExports.GetEnumerator())
{
    Export-RegKey -Key $Item.Value -File (Join-Path $RegFolder $Item.Key)
}

# =====================================================================
# MDM Diagnostics
# =====================================================================

Write-Host "Creating MDM Diagnostic CAB..."

# The area list must be in quotes, or PowerShell treats each ";" as the end of a command.
mdmdiagnosticstool.exe `
    -area "Autopilot;DeviceEnrollment;DeviceProvisioning" `
    -cab (Join-Path $OutputRoot "AutopilotDiag.cab")
if ($LASTEXITCODE -ne 0) { Write-Warning "mdmdiagnosticstool (cab) exit code: $LASTEXITCODE" }

# NEW: MDMDiagReport.html (blocked GPOs, applied policies, certificates). The CAB does not include it.
Write-Host "Creating MDMDiagReport..."

$MdmFolder = New-SubFolder "MDMDiag"
mdmdiagnosticstool.exe -out $MdmFolder
if ($LASTEXITCODE -ne 0) { Write-Warning "mdmdiagnosticstool (report) exit code: $LASTEXITCODE" }

# =====================================================================
# NEW: Network snapshot
# =====================================================================

Write-Host "Collecting network information..."

$NetFolder = New-SubFolder "Network"

Invoke-ToFile (Join-Path $NetFolder "ipconfig.txt")      { ipconfig /all }
Invoke-ToFile (Join-Path $NetFolder "winhttp-proxy.txt") { netsh winhttp show proxy }
Invoke-ToFile (Join-Path $NetFolder "dc-locator.txt")    { nltest "/dsgetdc:$Domain" }
Invoke-ToFile (Join-Path $NetFolder "secure-channel.txt"){ nltest "/sc_query:$Domain" }

Get-NetConnectionProfile -ErrorAction SilentlyContinue |
    Format-List Name, InterfaceAlias, NetworkCategory, IPv4Connectivity, IPv6Connectivity |
    Out-File (Join-Path $NetFolder "connection-profiles.txt")

$EndpointsToTest | ForEach-Object {
    $R = Test-NetConnection $_ -Port 443 -WarningAction SilentlyContinue
    [pscustomobject]@{
        Endpoint    = $_
        RemoteIP    = $R.RemoteAddress
        Port443Open = $R.TcpTestSucceeded
    }
} | Format-Table -AutoSize | Out-File (Join-Path $NetFolder "endpoint-tests.txt") -Width 4096

# =====================================================================
# Citrix and VPN
# Network adapters, bindings and filters, routes, DNS, Windows VPN profiles,
# and Citrix Secure Access logs, registry, services and network filter rules.
# =====================================================================

Write-Host "Collecting Citrix and VPN information..."

$VpnFolder = New-SubFolder "CitrixVPN"

function Copy-LogFiles
{
    # Copies log-type files from a folder (recursively), skipping very large files.
    param([string]$Source, [string]$Destination, [string[]]$Include = @('*.log', '*.txt', '*.xml', '*.etl', '*.json', '*.ini'))
    if (-not (Test-Path $Source)) { return $false }
    Get-ChildItem -Path $Source -Recurse -File -Include $Include -ErrorAction SilentlyContinue |
        Where-Object { $_.Length -le ($MaxLogFileMB * 1MB) } |
        ForEach-Object {
            $Relative = $_.FullName.Substring($Source.TrimEnd('\').Length).TrimStart('\')
            $Target   = Join-Path $Destination $Relative
            New-Item -ItemType Directory -Path (Split-Path $Target -Parent) -Force | Out-Null
            Copy-Item -Path $_.FullName -Destination $Target -Force -ErrorAction SilentlyContinue
        }
    return $true
}

# --- Adapters, bindings, IP configuration, routes, DNS ---
$NetDetail = New-SubFolder "CitrixVPN\Network"

Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue |
    Select-Object Name, InterfaceDescription, ifIndex, Status, MediaConnectionState, LinkSpeed, MacAddress, DriverVersion, Hidden |
    Format-Table -AutoSize | Out-File (Join-Path $NetDetail "adapters.txt") -Width 4096

# Shows which filter drivers (for example Citrix DNE) are bound to each adapter.
Get-NetAdapterBinding -AllBindings -IncludeHidden -ErrorAction SilentlyContinue |
    Sort-Object Name, DisplayName |
    Select-Object Name, DisplayName, ComponentID, Enabled |
    Format-Table -AutoSize | Out-File (Join-Path $NetDetail "adapter-bindings.txt") -Width 4096

# Interface metrics decide which adapter (Ethernet or VPN) Windows prefers.
Get-NetIPInterface -ErrorAction SilentlyContinue |
    Sort-Object AddressFamily, InterfaceMetric |
    Select-Object InterfaceAlias, InterfaceIndex, AddressFamily, InterfaceMetric, AutomaticMetric, Dhcp, ConnectionState |
    Format-Table -AutoSize | Out-File (Join-Path $NetDetail "ip-interface-metrics.txt") -Width 4096

Get-NetIPConfiguration -All -Detailed -ErrorAction SilentlyContinue |
    Out-File (Join-Path $NetDetail "ip-configuration.txt") -Width 4096

Invoke-ToFile (Join-Path $NetDetail "route-print.txt") { route print }
Invoke-ToFile (Join-Path $NetDetail "arp.txt")         { arp -a }

Get-DnsClientServerAddress -ErrorAction SilentlyContinue |
    Select-Object InterfaceAlias, InterfaceIndex, AddressFamily, ServerAddresses |
    Format-Table -AutoSize | Out-File (Join-Path $NetDetail "dns-servers.txt") -Width 4096

# NRPT: per-namespace DNS rules used by VPN clients for split DNS.
Get-DnsClientNrptPolicy -ErrorAction SilentlyContinue |
    Out-File (Join-Path $NetDetail "dns-nrpt-policy.txt") -Width 4096

# DNS test for the AD domain and the Intune service, showing which server answered.
& {
    foreach ($Name in @($Domain, 'manage.microsoft.com', 'login.microsoftonline.com'))
    {
        "=== $Name ==="
        try { Resolve-DnsName $Name -ErrorAction Stop | Format-Table -AutoSize | Out-String -Width 4096 }
        catch { "FAILED: $($_.Exception.Message)" }
    }
} | Out-File (Join-Path $NetDetail "dns-resolution-tests.txt") -Width 4096

# Wired 802.1X details are only available when the Wired AutoConfig service is running.
if ((Get-Service dot3svc -ErrorAction SilentlyContinue).Status -eq 'Running')
{
    Invoke-ToFile (Join-Path $NetDetail "wired-8021x-interfaces.txt") { netsh lan show interfaces }
    Invoke-ToFile (Join-Path $NetDetail "wired-8021x-profiles.txt")   { netsh lan show profiles }
}
else
{
    Add-NotFound "Wired 802.1X: Wired AutoConfig service (dot3svc) is not running, so 802.1X is not in use"
}

# Windows Filtering Platform filters. Citrix Always On uses WFP filters to block
# traffic when the VPN is not connected, so this shows whether traffic is being blocked.
Invoke-ToFile (Join-Path $NetDetail "wfp-state-info.txt") { netsh wfp show state file="$NetDetail\wfp-state.xml" }
Invoke-ToFile (Join-Path $NetDetail "wfp-filters-info.txt") { netsh wfp show filters file="$NetDetail\wfp-filters.xml" }

# --- Windows built-in VPN profiles ---
& {
    "=== Device (all users) VPN connections ==="
    Get-VpnConnection -AllUserConnection -ErrorAction SilentlyContinue | Format-List | Out-String -Width 4096
    "=== Current account VPN connections ==="
    Get-VpnConnection -ErrorAction SilentlyContinue | Format-List | Out-String -Width 4096
} | Out-File (Join-Path $VpnFolder "Windows-VPN-Connections.txt") -Width 4096

$Pbk = "$env:ProgramData\Microsoft\Network\Connections\Pbk\rasphone.pbk"
if (Test-Path $Pbk) { Copy-Item $Pbk (Join-Path $VpnFolder "rasphone-allusers.pbk") -Force }

# --- Citrix Secure Access ---
$CitrixFolder = New-SubFolder "CitrixVPN\Citrix"

# Installed version
Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                       'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName -match 'Citrix|Secure Access|Endpoint Analysis' } |
    Select-Object DisplayName, DisplayVersion, Publisher, InstallDate |
    Format-Table -AutoSize | Out-File (Join-Path $CitrixFolder "installed-versions.txt") -Width 4096

# Services and network drivers (Secure Access, Always On, Device Posture, DNE filter, callout driver, virtual adapter)
Get-CimInstance Win32_SystemDriver -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match 'ctx|cag|dne|nsv' -or $_.DisplayName -match 'Citrix|DNE' } |
    Select-Object Name, DisplayName, State, StartMode, PathName |
    Format-Table -AutoSize | Out-File (Join-Path $CitrixFolder "drivers.txt") -Width 4096

Get-CimInstance Win32_Service -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName -match 'Citrix' -or $_.PathName -match 'Citrix' } |
    Select-Object Name, DisplayName, State, StartMode, StartName, PathName |
    Format-Table -AutoSize | Out-File (Join-Path $CitrixFolder "services.txt") -Width 4096

# Registry (client settings, Always On configuration, Citrix policies)
$CitrixRegExports = [ordered]@{
    "Citrix.reg"            = "HKLM\SOFTWARE\Citrix"
    "Citrix-WOW6432.reg"    = "HKLM\SOFTWARE\WOW6432Node\Citrix"
    "Citrix-Policies.reg"   = "HKLM\SOFTWARE\Policies\Citrix"
}
foreach ($Item in $CitrixRegExports.GetEnumerator())
{
    Export-RegKey -Key $Item.Value -File (Join-Path $CitrixFolder $Item.Key)
}

# Log folders (device-wide)
$CitrixLogSources = [ordered]@{
    "ProgramFiles-SecureAccessClient" = "$env:ProgramFiles\Citrix\Secure Access Client\logs"
    "ProgramFilesX86-SecureAccess"    = "${env:ProgramFiles(x86)}\Citrix\Secure Access Client\logs"
    "ProgramData-Citrix"              = "$env:ProgramData\Citrix"
}
$FoundCitrixLogs = $false
foreach ($Src in $CitrixLogSources.GetEnumerator())
{
    if (Copy-LogFiles -Source $Src.Value -Destination (Join-Path $CitrixFolder "Logs\$($Src.Key)")) { $FoundCitrixLogs = $true }
}

# Log folders in every user profile, including defaultuser0 (Autopilot/OOBE) and the
# SYSTEM profile, because the Citrix plug-in and services log under the account they run as.
$ProfilePaths = @(Get-CimInstance Win32_UserProfile -ErrorAction SilentlyContinue | Where-Object { $_.LocalPath } | ForEach-Object { $_.LocalPath })
foreach ($ProfilePath in $ProfilePaths)
{
    $ProfileName = Split-Path $ProfilePath -Leaf
    foreach ($Sub in @('AppData\Local\Citrix', 'AppData\Roaming\Citrix', 'AppData\LocalLow\Citrix'))
    {
        $Dest = Join-Path $CitrixFolder "Logs\Profile-$ProfileName-$($Sub -replace '\\','-')"
        if (Copy-LogFiles -Source (Join-Path $ProfilePath $Sub) -Destination $Dest) { $FoundCitrixLogs = $true }
    }
}

# Installer logs left in the Windows temp folder by the Win32 app installs
Get-ChildItem -Path "$env:SystemRoot\Temp" -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match 'citrix|nsepa|agee|secure.?access|epa' -and $_.Length -le ($MaxLogFileMB * 1MB) } |
    ForEach-Object {
        $Dest = New-SubFolder "CitrixVPN\Citrix\InstallerLogs"
        Copy-Item $_.FullName $Dest -Force -ErrorAction SilentlyContinue
    }

if (-not $FoundCitrixLogs)
{
    "No Citrix log folders were found. Citrix Secure Access may not be installed on this device." |
        Out-File (Join-Path $CitrixFolder "NO-CITRIX-LOGS.txt")
}

# =====================================================================
# Device Information
# =====================================================================

Write-Host "Collecting device information..."

Get-ComputerInfo |
    Out-File (Join-Path $OutputRoot "ComputerInfo.txt")

$CS |
    Format-List * |
    Out-File (Join-Path $OutputRoot "ComputerSystem.txt")

Get-CimInstance Win32_BIOS |
    Format-List * |
    Out-File (Join-Path $OutputRoot "BIOS.txt")

# Time zone, so log times can be lined up with UTC.
Get-TimeZone |
    Out-File (Join-Path $OutputRoot "TimeZone.txt")

# Triggers and last result of the hybrid join task.
$JoinTask = Get-ScheduledTask -TaskPath '\Microsoft\Windows\Workplace Join\' -TaskName 'Automatic-Device-Join' -ErrorAction SilentlyContinue
if ($JoinTask)
{
    & {
        "=== Task state ==="
        $JoinTask | Select-Object TaskName, State | Format-List
        "=== Last run ==="
        $JoinTask | Get-ScheduledTaskInfo | Select-Object LastRunTime, @{n='LastTaskResult';e={'0x{0:X8}' -f $_.LastTaskResult}}, NextRunTime | Format-List
        "=== Triggers ==="
        $JoinTask.Triggers | Select-Object @{n='Type';e={$_.CimClass.CimClassName}}, Enabled, Delay, Subscription | Format-List
    } | Out-File (Join-Path $OutputRoot "AutomaticDeviceJoinTask.txt") -Width 4096
}

# NEW: Machine certificates (Entra device certificate, Intune MDM certificate, others)
Get-ChildItem Cert:\LocalMachine\My -ErrorAction SilentlyContinue |
    Select-Object Subject, Issuer, Thumbprint, NotBefore, NotAfter, HasPrivateKey,
                  @{n='EKU';e={ ($_.EnhancedKeyUsageList | ForEach-Object { $_.FriendlyName }) -join ', ' }} |
    Format-List |
    Out-File (Join-Path $OutputRoot "Certificates.txt") -Width 4096

# NEW: Local Administrators group members.
# net localgroup is used because Get-LocalGroupMember fails when the group contains Entra or orphaned members.
$AdminGroup = (Get-LocalGroup -SID 'S-1-5-32-544' -ErrorAction SilentlyContinue).Name
if (-not $AdminGroup) { $AdminGroup = 'Administrators' }
Invoke-ToFile (Join-Path $OutputRoot "LocalAdministrators.txt") { net localgroup "$AdminGroup" }

# =====================================================================
# ZIP Everything
# =====================================================================

$ZipFile = "$OutputRoot.zip"

Write-Host "Creating ZIP archive..."

# Stop the transcript so Transcript.txt is complete and not locked when it is zipped.
try { Stop-Transcript | Out-Null } catch { }

Compress-Archive `
    -Path "$OutputRoot\*" `
    -DestinationPath $ZipFile `
    -Force

Write-Host ""
Write-Host "Collection Complete" -ForegroundColor Green
Write-Host "Folder: $OutputRoot"
Write-Host "ZIP:    $ZipFile"
