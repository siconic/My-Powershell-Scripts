<#
.SYNOPSIS
    Intune Remediation detection script: checks that .jnlp and .jsp are
    registered machine-wide to open with Java Web Start (javaws.exe).

.DESCRIPTION
    Checks these values in HKLM\SOFTWARE\Classes (64-bit registry view):
      .jnlp                         (Default) = JNLPFile
      .jsp                          (Default) = JNLPFile
      .jnlp\OpenWithProgids         value JNLPFile exists
      .jsp\OpenWithProgids          value JNLPFile exists
      JNLPFile\shell\open\command   (Default) = "<javaws.exe>" "%1"

    Exit 0 = compliant, or javaws.exe is not installed (nothing to fix).
    Exit 1 = one or more values are missing or wrong; Intune runs the
             remediation script.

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
        Write-Output "javaws.exe not found at $($JavawsPath). Java 8 is not installed; nothing to do."
        exit 0
    }

    $Hklm = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
        [Microsoft.Win32.RegistryHive]::LocalMachine,
        [Microsoft.Win32.RegistryView]::Registry64)

    $Problems = New-Object System.Collections.Generic.List[string]

    foreach ($Extension in $Extensions) {
        $Key = $Hklm.OpenSubKey("$($ClassesKey)\$($Extension)")
        if ($null -eq $Key) {
            $Problems.Add("$($Extension) key missing")
        }
        else {
            try {
                $Default = $Key.GetValue('')
                if ($Default -ne $ProgId) {
                    $Problems.Add("$($Extension) ProgId is '$($Default)'")
                }
            }
            finally { $Key.Close() }
        }

        $OpenWith = $Hklm.OpenSubKey("$($ClassesKey)\$($Extension)\OpenWithProgids")
        if ($null -eq $OpenWith) {
            $Problems.Add("$($Extension)\OpenWithProgids missing")
        }
        else {
            try {
                if (@($OpenWith.GetValueNames()) -notcontains $ProgId) {
                    $Problems.Add("$($Extension)\OpenWithProgids has no $($ProgId)")
                }
            }
            finally { $OpenWith.Close() }
        }
    }

    $CommandKey = $Hklm.OpenSubKey("$($ClassesKey)\$($ProgId)\shell\open\command")
    if ($null -eq $CommandKey) {
        $Problems.Add("$($ProgId) open command missing")
    }
    else {
        try {
            $Current = $CommandKey.GetValue('')
            if ($Current -ne $Command) {
                $Problems.Add("$($ProgId) open command is '$($Current)'")
            }
        }
        finally { $CommandKey.Close() }
    }

    $Hklm.Close()

    if ($Problems.Count -gt 0) {
        Write-Output "Not compliant: $($Problems -join '; ')"
        exit 1
    }

    Write-Output "Compliant: .jnlp and .jsp open with $($JavawsPath)"
    exit 0
}
catch {
    Write-Output "Detection error: $($_.Exception.Message)"
    exit 1
}
