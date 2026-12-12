# GetAutopilotLogs

Collects Autopilot, Entra ID (device registration and sign-in), Intune and
network diagnostics from one device into a single ZIP file, for troubleshooting
after an Autopilot build. It is written with hybrid joined devices in mind.

## How to run

1. Keep the affected user signed in.
2. Open PowerShell **as administrator** (your admin account is fine).
3. Run:

   ```powershell
   powershell.exe -ExecutionPolicy Bypass -File .\GetAutopilotLogs.ps1
   ```

4. The output is saved to `C:\Temp\AutopilotCollection_<date>_<time>.zip`.

A command window flashes briefly in the signed-in user's session. That is the
user-context step (below).

## Settings

At the top of the script:

| Setting | Default | Meaning |
|---|---|---|
| `$OrgName` | `COMPANY` | Organization registry folder. `HKLM\SOFTWARE\<OrgName>\HybridJoinWait` is exported as `Registry\HybridJoinWait.reg` if it exists (a warning is shown if it does not). |
| `$SecurityDaysBack` | `7` | Days of sign-in events to export from the Security log. |
| `$MaxLogFileMB` | `50` | Citrix and VPN log files larger than this are skipped. |
| `$EndpointsToTest` | Microsoft sign-in and Intune endpoints | Tested on port 443. Add your federation identity provider (for example `yourtenant.okta.com`) or VPN gateway. |

## What it collects

| Folder or file | Contents |
|---|---|
| `Transcript.txt` | Everything shown in the PowerShell window, including warnings and errors |
| `NotFound.txt` | Items looked for but not present on this device (registry keys, event logs, 802.1X) |
| `CollectionInfo.txt` | Who ran it, the signed-in user, local and UTC time, time zone, last boot |
| `dsregcmd-status.txt` | `dsregcmd /status` as the admin running the script |
| `User\` | `dsregcmd /status` and `whoami /all` as the **signed-in user** |
| `EventLogs\` | Autopilot, MDM Admin and Operational, User Device Registration, AAD, Group Policy, User Profile Service, Shell-Core, WLAN-AutoConfig, NetworkProfile, Task Scheduler, System, Application, DHCP Admin and Operational, Wired-AutoConfig (802.1X), NCSI, VPN-Client |
| `EventLogs\Security-Logons.evtx` | Sign-in, failed sign-in, sign-out, lock and unlock events |
| `EventLogs\Security-Logons-Interactive.csv` | Interactive sign-ins only, with logon type |
| `GroupPolicy\` | `gpresult` HTML for the computer and the signed-in user |
| `MDMDiag\` | `MDMDiagReport.html` (applied policies, blocked Group Policies, certificates) |
| `AutopilotDiag.cab` | `mdmdiagnosticstool` CAB for Autopilot, DeviceEnrollment, DeviceProvisioning |
| `IntuneManagementExtension\` | All IME logs (Win32 apps, Remediations) |
| `Network\` | `ipconfig /all`, WinHTTP proxy, DC locator, secure channel, network profiles, endpoint tests |
| `CitrixVPN\Network\` | Adapters, adapter bindings (shows filter drivers such as Citrix DNE), interface metrics, IP configuration, routes, ARP, DNS servers, NRPT (split DNS), DNS resolution tests, wired 802.1X, Windows Filtering Platform state and filters |
| `CitrixVPN\Citrix\` | Citrix Secure Access installed versions, services, drivers, registry (`HKLM\SOFTWARE\Citrix` and policies), log folders from Program Files, ProgramData and every user profile (including defaultuser0 and SYSTEM), installer logs from `C:\Windows\Temp` |
| `CitrixVPN\` | Windows built-in VPN connections and the all-users phonebook (`rasphone.pbk`) |
| `Registry\` | Enrollments, Autopilot, OOBE, setup state, IME, MDM device policies, HybridJoinWait |
| `AutopilotProfile\` | Autopilot profile JSON files |
| `Panther\` | Setup logs (the `Rollback` folder is excluded) |
| `AutomaticDeviceJoinTask.txt` | State, last result and triggers of the hybrid join task |
| `Certificates.txt` | Machine certificates (Entra device certificate, Intune MDM certificate) |
| `LocalAdministrators.txt` | Members of the local Administrators group |
| `TimeZone.txt`, `ComputerInfo.txt`, `ComputerSystem.txt`, `BIOS.txt` | Device information |

## Reading the results

- **User PRT state:** use `User\dsregcmd-status-user.txt`, not
  `dsregcmd-status.txt`. The root file shows the **admin's** User State and
  SSO State, because the script runs as admin.
- **Cached sign-ins:** in `Security-Logons-Interactive.csv`, logon type
  `11 (CachedInteractive)` means no domain controller or network was available
  at sign-in. A cached sign-in does not get a PRT.
- **Join timing:** compare event 306 ("Automatic registration Succeeded") in
  `UserDeviceRegistration.evtx` with the user's first sign-in in the CSV. If the
  join finished after the sign-in, the user has no PRT until the next password
  sign-in or unlock.
- **Device certificate time:** the start date of the Entra device certificate is
  set 30 minutes before it was issued. Use event 306 for the real join time.

- **Network lost during setup:** in `CitrixVPN\Network\adapter-bindings.txt`, check
  which filters are bound to the Ethernet adapter. In `ip-configuration.txt`, a
  `169.254.x.x` address means DHCP did not answer. `wfp-filters.xml` shows
  whether Windows Filtering Platform filters (used by Citrix Always On) are
  blocking traffic.
- **VPN on the office network:** in `ip-interface-metrics.txt`, a VPN adapter
  with a lower metric than Ethernet is preferred. `dns-servers.txt` and
  `dns-resolution-tests.txt` show whether name lookups go to the VPN's DNS server.

## Notes

- `TaskScheduler.evtx` is empty unless the Task Scheduler Operational log was
  turned on before the build. The script adds `TaskScheduler-DISABLED.txt` when
  it is off.
- The MDM and AAD logs are small by default and roll over. Collect soon after
  the build.
- `wfp-filters.xml` can be several MB. The ZIP compresses it well.
- Citrix log locations differ between client versions. The script copies every
  log-type file it finds in the known folders and writes `NO-CITRIX-LOGS.txt` if
  none exist.
- If no user is signed in, the user-context step and the user `gpresult` are
  skipped, and `User\NO-USER.txt` is written.
- It can be run from **Shift+F10** on the Autopilot/ESP screen. That session
  belongs to the temporary account `defaultuser0`, which the script treats as
  no user.
