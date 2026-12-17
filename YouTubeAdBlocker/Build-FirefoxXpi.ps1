<#
.SYNOPSIS
    Packages the extension as a Firefox add-on file (.xpi).

.DESCRIPTION
    Writes dist\youtube-ad-blocker-fixed-<version>.xpi with manifest.json at
    the root of the archive, as Firefox requires. Only the files the add-on
    needs are included (no tests, README, dist or this script).

    The archive is written with System.IO.Compression and forward-slash entry
    names. Compress-Archive in Windows PowerShell 5.1 writes backslashes
    (images\icon32.png), and Firefox rejects such a file as corrupt.

    The .xpi is not signed. Release Firefox installs unsigned add-ons only as
    a temporary add-on (about:debugging). See README.md, "Firefox".

.EXAMPLE
    .\Build-FirefoxXpi.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$Root = $PSScriptRoot
$Manifest = Get-Content -Path (Join-Path $Root 'manifest.json') -Raw | ConvertFrom-Json
$Version = $Manifest.version

$Files = @(
    'manifest.json'
    'content-main.js'
    'content.js'
    'content.css'
    'popup.html'
    'popup.js'
    'images/icon32.png'
    'images/icon48.png'
    'images/icon128.png'
    'images/logo.png'
)

foreach ($File in $Files) {
    if (-not (Test-Path -Path (Join-Path $Root $File))) {
        throw "Missing file: $($File)"
    }
}

$DistFolder = Join-Path $Root 'dist'
if (-not (Test-Path -Path $DistFolder)) {
    New-Item -ItemType Directory -Path $DistFolder | Out-Null
}
$XpiPath = Join-Path $DistFolder "youtube-ad-blocker-fixed-$($Version).xpi"
if (Test-Path -Path $XpiPath) {
    Remove-Item -Path $XpiPath -Force
}

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$Zip = [System.IO.Compression.ZipFile]::Open($XpiPath, [System.IO.Compression.ZipArchiveMode]::Create)
try {
    foreach ($File in $Files) {
        $SourcePath = Join-Path $Root ($File -replace '/', '\')
        [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
            $Zip, $SourcePath, $File, [System.IO.Compression.CompressionLevel]::Optimal)
    }
}
finally {
    $Zip.Dispose()
}

$Size = (Get-Item -Path $XpiPath).Length
Write-Host "Created $($XpiPath) ($($Size) bytes, $($Files.Count) files, version $($Version))"
