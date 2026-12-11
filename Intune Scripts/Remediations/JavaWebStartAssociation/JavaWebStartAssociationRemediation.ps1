<#
.SYNOPSIS
    Intune Remediation script: registers .jnlp and .jsp machine-wide to
    open with Java Web Start (javaws.exe).

.DESCRIPTION
    Writes these values in HKLM\SOFTWARE\Classes (64-bit registry view):
      .jnlp                         (Default) = JNLPFile
      .jsp                          (Default) = JNLPFile
      .jnlp\OpenWithProgids         value JNLPFile (empty string)
      .jsp\OpenWithProgids          value JNLPFile (empty string)
      JNLPFile\shell\open\command   (Default) = "<javaws.exe>" "%1"

    It does not remove or change any other value. Then it checks the
    values again and exits 0 if all are correct, 1 if not.

    If javaws.exe does not exist, the script changes nothing and exits 1,
    so the association never points to a missing file.

    This sets the machine-wide registration only. The per-user default
    (UserChoice) is set by the Default Associations Configuration policy
    (see README.md).

    Run as SYSTEM. Works in 32-bit or 64-bit PowerShell because it opens
    the 64-bit registry view directly.

.NOTES
    Version 1.0 - 2026-12-11 - First version.
#>

$ProgId     = 'JNLPFile'
$JavawsPath = 'C:\Program Files\Java\latest\jre-1.8\bin\javaws.exe'
$Command    = '"' + $JavawsPath + '" "%1"'
$Extensions = @('.jnlp', '.jsp')
$ClassesKey = 'SOFTWARE\Classes'

try {
    if (-not (Test-Path -LiteralPath $JavawsPath -PathType Leaf)) {
        Write-Output "javaws.exe not found at $($JavawsPath). No changes made."
        exit 1
    }

    $Hklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
        [Microsoft.Win32.RegistryHive]::LocalMachine,
        [Microsoft.Win32.RegistryView]::Registry64)

    $Changes = New-Object System.Collections.Generic.List[string]

    foreach ($Extension in $Extensions) {
        $Key = $Hklm.CreateSubKey("$($ClassesKey)\$($Extension)")
        try {
            if ($Key.GetValue('') -ne $ProgId) {
                $Key.SetValue('', $ProgId, [Microsoft.Win32.RegistryValueKind]::String)
                $Changes.Add("$($Extension) ProgId")
            }
        }
        finally { $Key.Close() }

        $OpenWith = $Hklm.CreateSubKey("$($ClassesKey)\$($Extension)\OpenWithProgids")
        try {
            if (@($OpenWith.GetValueNames()) -notcontains $ProgId) {
                $OpenWith.SetValue($ProgId, '', [Microsoft.Win32.RegistryValueKind]::String)
                $Changes.Add("$($Extension)\OpenWithProgids")
            }
        }
        finally { $OpenWith.Close() }
    }

    $CommandKey = $Hklm.CreateSubKey("$($ClassesKey)\$($ProgId)\shell\open\command")
    try {
        if ($CommandKey.GetValue('') -ne $Command) {
            $CommandKey.SetValue('', $Command, [Microsoft.Win32.RegistryValueKind]::String)
            $Changes.Add("$($ProgId) open command")
        }
    }
    finally { $CommandKey.Close() }

    # Check the values again after writing.
    $Failed = New-Object System.Collections.Generic.List[string]
    foreach ($Extension in $Extensions) {
        $Key = $Hklm.OpenSubKey("$($ClassesKey)\$($Extension)")
        if ($null -eq $Key -or $Key.GetValue('') -ne $ProgId) { $Failed.Add("$($Extension) ProgId") }
        if ($null -ne $Key) { $Key.Close() }

        $OpenWith = $Hklm.OpenSubKey("$($ClassesKey)\$($Extension)\OpenWithProgids")
        if ($null -eq $OpenWith -or @($OpenWith.GetValueNames()) -notcontains $ProgId) { $Failed.Add("$($Extension)\OpenWithProgids") }
        if ($null -ne $OpenWith) { $OpenWith.Close() }
    }
    $CommandKey = $Hklm.OpenSubKey("$($ClassesKey)\$($ProgId)\shell\open\command")
    if ($null -eq $CommandKey -or $CommandKey.GetValue('') -ne $Command) { $Failed.Add("$($ProgId) open command") }
    if ($null -ne $CommandKey) { $CommandKey.Close() }

    $Hklm.Close()

    if ($Failed.Count -gt 0) {
        Write-Output "Remediation incomplete. Still wrong: $($Failed -join '; ')"
        exit 1
    }

    if ($Changes.Count -eq 0) {
        Write-Output "No changes needed."
    }
    else {
        Write-Output "Fixed: $($Changes -join '; ')"
    }
    exit 0
}
catch {
    Write-Output "Remediation error: $($_.Exception.Message)"
    exit 1
}
