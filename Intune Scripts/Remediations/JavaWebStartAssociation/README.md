# Java Web Start file association (.jnlp, .jsp)

Makes `.jnlp` and `.jsp` files open with
`C:\Program Files\Java\latest\jre-1.8\bin\javaws.exe` on Intune devices.

Two parts, assigned to the same device group:

| Part | What it sets | Files |
|---|---|---|
| Remediation (SYSTEM) | Machine-wide registration in `HKLM\SOFTWARE\Classes` | `JavaWebStartAssociationDetection.ps1`, `JavaWebStartAssociationRemediation.ps1` |
| Settings Catalog policy | Each user's default app (`UserChoice`), at sign-in | `DefaultAssociations.xml`, `DefaultAssociations.base64.txt` |

The machine-wide registration is used only when a user has no `UserChoice`
for the extension. The policy sets `UserChoice`, but only works if the
ProgId (`JNLPFile`) is registered, which the remediation makes sure of.

## Part 1: Remediation

Intune admin center > Devices > Scripts and remediations > Remediations > Create.

- Detection script: `JavaWebStartAssociationDetection.ps1`
- Remediation script: `JavaWebStartAssociationRemediation.ps1`
- Run this script using the logged-on credentials: **No** (runs as SYSTEM)
- Enforce script signature check: per your environment
- Run script in 64-bit PowerShell: **Yes** (the scripts also open the
  64-bit registry view directly, so 32-bit works too)
- Schedule: daily is enough. Java updates can rewrite the `JNLPFile`
  command to a versioned path; the next run sets it back.

Registry values written (nothing else is changed or removed):

| Key under `HKLM\SOFTWARE\Classes` | Value | Data |
|---|---|---|
| `.jnlp` | (Default) | `JNLPFile` |
| `.jsp` | (Default) | `JNLPFile` |
| `.jnlp\OpenWithProgids` | `JNLPFile` | empty string |
| `.jsp\OpenWithProgids` | `JNLPFile` | empty string |
| `JNLPFile\shell\open\command` | (Default) | `"C:\Program Files\Java\latest\jre-1.8\bin\javaws.exe" "%1"` |

If `javaws.exe` is not at that path, detection reports compliant with the
message "Java 8 is not installed; nothing to do", and remediation changes
nothing. To use another path, change `$JavawsPath` in both scripts.

## Part 2: Default Associations Configuration policy

Intune admin center > Devices > Configuration > Create > Windows 10 and later >
Settings catalog. Add **Application Defaults > Default Associations
Configuration** and paste the contents of `DefaultAssociations.base64.txt`.

- **A device can have only one default associations XML.** If you already
  deploy one (for PDF, browser and so on), add the two `<Association>` lines
  from `DefaultAssociations.xml` to that XML, re-encode it, and update the
  existing policy. Do not create a second policy.
- The policy applies at user sign-in, and again at every sign-in.
- `ApplicationName` is informational. To get the exact text Windows uses,
  set the association by hand on a test device and run
  `Dism /Online /Export-DefaultAppAssociations:C:\Temp\assoc.xml`.

To re-encode after editing the XML (UTF-8, no byte order mark):

```powershell
[Convert]::ToBase64String([IO.File]::ReadAllBytes('.\DefaultAssociations.xml')) | Set-Content .\DefaultAssociations.base64.txt -NoNewline
```

## About .jsp

`.jsp` is normally JavaServer Pages source code. This association is for web
apps that send JNLP content in a file with a `.jsp` name (for example
`launch.jsp`); `javaws` reads the JNLP content, not the extension. On a device
where someone edits real `.jsp` source files, those files will also open with
Java Web Start.

## Checking a device

After the user signs in, both should show `ProgId : JNLPFile`:

```powershell
Get-ItemProperty "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\.jnlp\UserChoice"
Get-ItemProperty "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\FileExts\.jsp\UserChoice"
```

## Version history

- 1.0 (2026-12-11): First version.
