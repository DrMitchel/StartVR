<#
    Update-StartVR.ps1 - safe, signed self-update for Start VR.

    Where updates come from: the first line of update-source.txt (or
    $UpdateSource in StartVR.local.ps1). Either
      - a web address, e.g. https://github.com/OWNER/REPO/releases/latest/download
      - a folder / network share, e.g. \\SERVER\Share\StartVR
    That place holds latest.json + StartVR-vX.Y.Z.zip + StartVR-App-vX.Y.Z.exe, made by
    tools\Publish-Update.ps1.

    The app (Start VR.exe) is the publisher's ready-made file, the same on every PC. The zip
    only holds text files; its launcher\app-release.txt pins the app's SHA-256, so the app is
    covered by the signature too. An app file with any other checksum is never used. If the
    app can't be fetched, Install builds it on this PC and the next check fetches it
    ("Up to date" also puts the ready-made app in place if the installed one isn't it).

    SAFETY
      - Only installs an update whose latest.json is signed with the publisher's
        private key (checked against update-key.xml) AND whose zip matches the
        signed SHA-256. Anything else is refused. No key = no updates.
      - Never updates while SteamVR is running.
      - Zip contents are checked (only StartVR/..., no "..", only script/text
        file types, all .ps1 files must parse, version must match).
      - The current files are backed up first (last 3 kept) and put back
        automatically if the install fails. StartVR.local.ps1, calibration
        backups, logs and reports are never touched.

    Usage:
      Update-StartVR.ps1               check and install an update
      Update-StartVR.ps1 -CheckOnly    only say whether an update is available
      Update-StartVR.ps1 -Auto         quiet mode used by Start VR (exit 10 = updated)
      Update-StartVR.ps1 -Rollback     put back the previous version
#>
[CmdletBinding()]
param(
    [switch]$Auto,
    [switch]$CheckOnly,
    [switch]$Force,                 # reinstall even if not newer
    [switch]$Rollback,
    [string]$Source = '',
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'StartVR'),
    [string[]]$ShortcutDir = @()    # advanced (tests)
)

$ErrorActionPreference = 'Stop'
$ExitUpdated = 10
$BackupsToKeep = 3
$Product = 'StartVR'
$AllowedExt = '^\.(ps1|bat|txt|md|cs|html|xml|json)$'

# Kit settings ($UpdateSource, $AutoUpdate, $KitFiles, StartVR.local.ps1 overrides).
# Dot-sourcing re-binds Start-VR.ps1's parameters in this scope, so keep ours.
$wantCheckOnly = [bool]$CheckOnly
. (Join-Path $PSScriptRoot 'Start-VR.ps1') -LoadOnly -InstallDir $InstallDir -ShortcutDir $ShortcutDir
$CheckOnly = $wantCheckOnly

$script:UpdLog = $null
function Say([string]$m, [string]$color = 'Gray') {
    if (-not $Auto) { Write-Host "  $m" -ForegroundColor $color }
    if ($script:UpdLog) { try { Add-Content -Path $script:UpdLog -Value ("{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date), $m) } catch { } }
}
function Start-UpdateLog {
    $d = Join-Path $InstallDir 'logs'
    New-Item -ItemType Directory -Path $d -Force | Out-Null
    $script:UpdLog = Join-Path $d ("update-{0:yyyy-MM-dd}.log" -f (Get-Date))
}

function Get-KitVersion([string]$scriptPath) {
    if (-not (Test-Path $scriptPath)) { return $null }
    $m = [regex]::Match([IO.File]::ReadAllText($scriptPath), "(?m)^\`$StartVRVersion\s*=\s*'(\d+(\.\d+){1,3})'")
    if ($m.Success) { return [version]$m.Groups[1].Value }
    return $null
}

function Get-UpdateSource {
    if ($Source) { return $Source.Trim() }
    if ($UpdateSource) { return $UpdateSource.Trim() }
    $f = Join-Path $PSScriptRoot 'update-source.txt'
    if (Test-Path $f) {
        foreach ($l in [IO.File]::ReadAllLines($f)) { $l = $l.Trim(); if ($l -and -not $l.StartsWith('#')) { return $l } }
    }
    return ''
}

function Test-IsUrl([string]$s) { return $s -match '^https?://' }

# Reads a file from the update source into a byte array (web or folder).
function Get-SourceBytes([string]$src, [string]$name, [int]$maxBytes) {
    if ($name -notmatch '^[A-Za-z0-9._-]+$') { throw "Refused file name from update source: $name" }
    if (Test-IsUrl $src) {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $tmp = [IO.Path]::GetTempFileName()
        try {
            $old = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
            Invoke-WebRequest -Uri ($src.TrimEnd('/') + '/' + $name) -OutFile $tmp -UseBasicParsing -TimeoutSec 30
            $ProgressPreference = $old
            if ((Get-Item $tmp).Length -gt $maxBytes) { throw "$name is too large" }
            return [IO.File]::ReadAllBytes($tmp)
        } finally { Remove-Item $tmp -ErrorAction SilentlyContinue }
    }
    $p = Join-Path $src $name
    if (-not (Test-Path -LiteralPath $p)) { throw "Not found: $p" }
    if ((Get-Item -LiteralPath $p).Length -gt $maxBytes) { throw "$name is too large" }
    return [IO.File]::ReadAllBytes($p)
}

function Get-Sha256Hex([byte[]]$bytes) {
    $h = [Security.Cryptography.SHA256]::Create()
    try { return (($h.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join '') } finally { $h.Dispose() }
}

# The exact text that the publisher signs (keep in sync with tools\Publish-Update.ps1).
function Get-SignedText($m) { return "$Product-update`n$($m.version)`n$($m.file)`n$($m.sha256)".ToLowerInvariant() }

function Test-ManifestSignature($m, [string]$keyXmlPath) {
    if (-not (Test-Path $keyXmlPath)) { return $false }
    try {
        $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider
        $rsa.PersistKeyInCsp = $false
        $rsa.FromXmlString([IO.File]::ReadAllText($keyXmlPath))
        $sig = [Convert]::FromBase64String([string]$m.signature)
        return $rsa.VerifyData([Text.Encoding]::UTF8.GetBytes((Get-SignedText $m)), 'SHA256', $sig)
    } catch { return $false }
}

function Get-Backups {
    $d = Join-Path $InstallDir 'update-backups'
    if (-not (Test-Path $d)) { return @() }
    return @(Get-ChildItem $d -Directory | Where-Object { $_.Name -match '^v[\d.]+_\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}$' } | Sort-Object { $_.Name.Split('_', 2)[1] } -Descending)
}

function Backup-CurrentKit([string]$label) {
    $dest = Join-Path $InstallDir ("update-backups\v{0}_{1:yyyy-MM-dd_HH-mm-ss}" -f $label, (Get-Date))
    Get-Backups | Select-Object -Skip ($BackupsToKeep - 1) | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    $n = 0
    foreach ($f in @($script:KitFiles) + 'Start VR.exe') {
        $src = Join-Path $InstallDir $f
        if (-not (Test-Path $src)) { continue }
        $to = Join-Path $dest $f
        New-Item -ItemType Directory -Path (Split-Path $to) -Force | Out-Null
        Copy-Item $src $to -Force; $n++
    }
    return @{ Path = $dest; Count = $n; Name = (Split-Path $dest -Leaf) }
}

function Restore-Kit([string]$backupPath) {
    foreach ($file in Get-ChildItem $backupPath -Recurse -File) {
        $rel = $file.FullName.Substring($backupPath.Length).TrimStart('\')
        $to = Join-Path $InstallDir $rel
        New-Item -ItemType Directory -Path (Split-Path $to) -Force | Out-Null
        if ($rel -ieq 'Start VR.exe') { Set-AppExe $file.FullName } else { Copy-Item $file.FullName $to -Force }   # the app may be running
    }
}

# Downloads the pinned ready-made app; returns its bytes, or throws.
function Get-PinnedApp($pin) {
    $bytes = Get-SourceBytes $src $pin.File 20MB
    if ((Get-Sha256Hex $bytes) -ne $pin.Sha256) { throw "$($pin.File) does not match the checksum in the signed update - not used" }
    return , $bytes
}

# Installed kit is current, but the app isn't the ready-made one (e.g. updated by an older
# updater, or the download failed last time): fetch it now.
function Repair-App {
    $pin = Get-AppPin $InstallDir
    if (-not $pin -or (Get-FileSha256 (Join-Path $InstallDir 'Start VR.exe')) -eq $pin.Sha256) { return }
    Start-UpdateLog
    $tmp = Join-Path $InstallDir 'launcher\StartVR-App.download'
    try {
        [IO.File]::WriteAllBytes($tmp, (Get-PinnedApp $pin))
        Set-AppExe $tmp
        Say 'Installed the ready-made Start VR app.' 'Green'
    } catch { Say "Could not get the ready-made Start VR app: $($_.Exception.Message)" 'Yellow' }
    finally { Remove-Item $tmp -ErrorAction SilentlyContinue }
}

# Unpacks the zip into $dest after checking every entry. Returns the kit folder.
function Expand-CheckedZip([byte[]]$zipBytes, [string]$dest) {
    Add-Type -AssemblyName System.IO.Compression
    $ms = New-Object IO.MemoryStream(, $zipBytes)
    $zip = New-Object IO.Compression.ZipArchive($ms, [IO.Compression.ZipArchiveMode]::Read)
    try {
        foreach ($e in $zip.Entries) {
            $name = $e.FullName -replace '\\', '/'
            if ($name.EndsWith('/')) { continue }
            if ($name -notmatch '^StartVR/' -or $name -match '(^|/)\.\.(/|$)' -or $name -match ':' -or $name.StartsWith('/')) { throw "Refused zip entry: $name" }
            if ([IO.Path]::GetExtension($name) -notmatch $AllowedExt) { throw "Refused file type in update: $name" }
            if ($e.Length -gt 5MB) { throw "Refused large file in update: $name" }
            $to = Join-Path $dest ($name -replace '/', '\')
            $full = [IO.Path]::GetFullPath($to)
            if (-not $full.StartsWith([IO.Path]::GetFullPath($dest) + '\', [StringComparison]::OrdinalIgnoreCase)) { throw "Refused zip entry: $name" }
            New-Item -ItemType Directory -Path (Split-Path $full) -Force | Out-Null
            $in = $e.Open(); $out = [IO.File]::Create($full)
            try { $in.CopyTo($out) } finally { $out.Dispose(); $in.Dispose() }
        }
    } finally { $zip.Dispose(); $ms.Dispose() }
    return (Join-Path $dest 'StartVR')
}

function Test-KitScripts([string]$kit) {
    foreach ($ps in Get-ChildItem $kit -Recurse -Filter '*.ps1') {
        $tokens = $null; $errs = $null
        [void][Management.Automation.Language.Parser]::ParseFile($ps.FullName, [ref]$tokens, [ref]$errs)
        if ($errs -and $errs.Count) { throw "Update contains a broken script: $($ps.Name) ($($errs[0].Message))" }
    }
}

# ==================================================================
$current = Get-KitVersion (Join-Path $InstallDir 'Start-VR.ps1')
if (-not $current) { $current = [version]$StartVRVersion }

if ($Rollback) {
    Write-Host ''
    $b = Get-Backups | Where-Object { $_.Name -notmatch ("^v" + [regex]::Escape([string]$current) + "_") } | Select-Object -First 1
    if (-not $b) { Write-Host 'No previous version saved - nothing to roll back to.' -ForegroundColor Yellow; exit 1 }
    if (Get-VRServer) { Write-Host 'Close SteamVR first, then run this again.' -ForegroundColor Yellow; exit 1 }
    Start-UpdateLog
    Restore-Kit $b.FullName
    Say "Rolled back to $($b.Name) (from v$current)" 'Green'
    exit 0
}

$src = Get-UpdateSource
if (-not $src) {
    if (-not $Auto) { Write-Host ''; Write-Host 'No update source set up (update-source.txt is empty). Ask whoever gave you Start VR.' -ForegroundColor Yellow }
    exit $(if ($Auto) { 0 } else { 2 })
}
$keyFile = Join-Path $PSScriptRoot 'update-key.xml'
if (-not (Test-Path $keyFile)) {
    if (-not $Auto) { Write-Host ''; Write-Host 'update-key.xml is missing, so updates cannot be verified - refusing to update.' -ForegroundColor Red }
    exit $(if ($Auto) { 0 } else { 1 })
}

if (-not $Auto) { Write-Host ''; Write-Host "Start VR update check (installed: v$current)" -ForegroundColor Cyan }
try {
    $mBytes = Get-SourceBytes $src 'latest.json' 64KB
    $m = [Text.Encoding]::UTF8.GetString($mBytes).TrimStart([char]0xFEFF) | ConvertFrom-Json
} catch {
    if (-not $Auto) { Write-Host "  Could not reach the update source ($src): $($_.Exception.Message)" -ForegroundColor Yellow }
    exit $(if ($Auto) { 0 } else { 1 })
}

$ok = $m.product -eq $Product -and $m.version -match '^\d+(\.\d+){1,3}$' -and $m.file -match '^[A-Za-z0-9._-]+\.zip$' -and $m.sha256 -match '^[0-9a-fA-F]{64}$'
if (-not $ok -or -not (Test-ManifestSignature $m $keyFile)) {
    Start-UpdateLog
    Say "REFUSED: latest.json from $src is not correctly signed by the Start VR publisher." 'Red'
    exit 1
}
$newVer = [version]$m.version
if ($newVer -le $current -and -not $Force) {
    Say "Up to date (v$current)." 'Green'
    if (-not $CheckOnly -and -not (Get-VRServer)) { Repair-App }
    exit 0
}
Say "Update available: v$current -> v$newVer" 'Cyan'
if ($m.notes) { Say "  $($m.notes)" 'DarkGray' }
if ($CheckOnly) { exit 0 }

if (Get-VRServer) { Say 'SteamVR is running - the update will be installed next time you use Start VR with SteamVR closed.' 'Yellow'; exit 0 }

Start-UpdateLog
Say "Updating v$current -> v$newVer from $src"
$staging = Join-Path $InstallDir 'update-staging'
$backup = $null
try {
    if (Test-Path $staging) { Remove-Item $staging -Recurse -Force }        # our own temp folder
    New-Item -ItemType Directory -Path $staging -Force | Out-Null

    $zipBytes = Get-SourceBytes $src $m.file 50MB
    if ((Get-Sha256Hex $zipBytes) -ne ([string]$m.sha256).ToLowerInvariant()) { throw 'Downloaded file does not match the signed checksum (corrupt or tampered) - refused.' }
    $kit = Expand-CheckedZip $zipBytes $staging
    if ((Get-KitVersion (Join-Path $kit 'Start-VR.ps1')) -ne $newVer) { throw 'Version inside the update does not match latest.json - refused.' }
    Test-KitScripts $kit
    Say 'Download verified (signature + checksum + contents).'
    $pin = Get-AppPin $kit
    if ($pin) {
        try { [IO.File]::WriteAllBytes((Join-Path $kit 'launcher\StartVR-App.exe'), (Get-PinnedApp $pin)); Say 'Ready-made Start VR app downloaded and verified.' }
        catch { Say "Could not get the ready-made Start VR app ($($_.Exception.Message)) - it will be built on this PC for now." 'Yellow' }
    }

    $backup = Backup-CurrentKit $current
    Say "Backed up current version to $($backup.Path)"

    $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$kit\Start-VR.ps1`" -Install -NoUpdate -InstallDir `"$InstallDir`""
    if ($ShortcutDir.Count) { $argList += ' -ShortcutDir ' + (($ShortcutDir | ForEach-Object { "`"$_`"" }) -join ',') }
    $p = Start-Process powershell.exe -ArgumentList $argList -WindowStyle Hidden -Wait -PassThru
    $installed = Join-Path $InstallDir 'Start-VR.ps1'
    if ((Get-FileHash $installed).Hash -ne (Get-FileHash (Join-Path $kit 'Start-VR.ps1')).Hash) { throw "Install step failed (exit code $($p.ExitCode))." }
    Say "Updated to v$newVer." 'Green'
    Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue
    exit $ExitUpdated
} catch {
    Say "Update failed: $($_.Exception.Message)" 'Red'
    if ($backup -and $backup.Count -gt 0) {
        try { Restore-Kit $backup.Path; Say "Previous version v$current put back." 'Yellow'; Remove-Item $backup.Path -Recurse -Force -ErrorAction SilentlyContinue } catch { Say "Could not put back the previous version: $($_.Exception.Message). Backup: $($backup.Path)" 'Red' }
    }
    Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue
    exit 1
}
