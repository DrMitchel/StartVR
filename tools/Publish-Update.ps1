<#
    tools\Publish-Update.ps1 - for the PUBLISHER only (the person who changes
    the kit). Builds the kit zip, signs it, and puts latest.json + the zip
    where every installed Start VR looks for updates.

    One-time setup on the publisher's PC:
      Publish-Update.ps1 -InitKey
          Makes the signing key. The PRIVATE key stays in -KeyDir (default
          Documents\StartVR-publisher) - back it up, never share it, never put
          it in the kit. The PUBLIC key is written to the kit (update-key.xml).
      Publish-Update.ps1 -SetSource "https://github.com/OWNER/REPO/releases/latest/download"
          (or a folder / network share). Written to the kit (update-source.txt).
      Then give StartVR.exe (built with every release) to each PC once.
      From then on they update themselves.

    Every release:
      1. Change the kit, bump $StartVRVersion in Start-VR.ps1, add a CHANGELOG entry.
      2. Publish-Update.ps1 -Output <folder> -Notes "what changed"
           Runs the self-tests, builds in <folder>:
             StartVR-App-vX.Y.Z.exe  the Start VR app, built ONCE here, so every PC runs the exact
                                     same file (antivirus can recognise it; report it to Microsoft
                                     as a false positive once if Defender ever flags it)
             StartVR-vX.Y.Z.zip      the kit (text files only) + launcher/app-release.txt, which
                                     pins the app's SHA-256 (so the app is covered by the signature)
             latest.json             signed manifest
             StartVR.exe             the one file to give a PC (kit + app inside)
         Then copy the zip, the app and latest.json to the update source (network share), or:
         Publish-Update.ps1 -Output <folder> -GitHubRepo OWNER/REPO -Notes "..."
           also creates GitHub release vX.Y.Z with all four files (needs gh, logged in).
#>
[CmdletBinding()]
param(
    [switch]$InitKey,
    [switch]$ForceNewKey,
    [string]$SetSource,
    [string]$Output,
    [string]$Notes = '',
    [string]$GitHubRepo = '',
    [switch]$SkipTests,
    [string]$KeyDir = (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'StartVR-publisher')
)

$ErrorActionPreference = 'Stop'
$Kit = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$PrivateKey = Join-Path $KeyDir 'startvr-update-private.xml'
$PublicKey = Join-Path $Kit 'update-key.xml'
$Utf8 = New-Object Text.UTF8Encoding $false

function Get-SignedText($m) { return "StartVR-update`n$($m.version)`n$($m.file)`n$($m.sha256)".ToLowerInvariant() }   # keep in sync with Update-StartVR.ps1

function New-Rsa { $r = New-Object Security.Cryptography.RSACryptoServiceProvider 3072; $r.PersistKeyInCsp = $false; return $r }

# Compiles C# sources into a Windows exe (.NET Framework compiler, C# 5).
function New-Exe([string]$out, [string[]]$sources, [string[]]$refs, [string]$options) {
    if (Test-Path $out) { Remove-Item $out }
    $cp = New-Object CodeDom.Compiler.CompilerParameters
    $cp.GenerateExecutable = $true
    $cp.OutputAssembly = $out
    $cp.CompilerOptions = "/target:winexe /optimize+ $options"
    foreach ($ref in $refs) { [void]$cp.ReferencedAssemblies.Add($ref) }
    $res = (New-Object Microsoft.CSharp.CSharpCodeProvider).CompileAssemblyFromSource($cp, $sources)
    if ($res.Errors.HasErrors -or -not (Test-Path $out)) { throw ("Building $(Split-Path $out -Leaf) failed: " + (($res.Errors | ForEach-Object { $_.ToString() }) -join '; ')) }
}

if ($InitKey) {
    if ((Test-Path $PrivateKey) -and -not $ForceNewKey) {
        throw "A signing key already exists: $PrivateKey`nInstalled PCs trust it. Use -ForceNewKey only if it is lost (then every PC needs a new zip once)."
    }
    New-Item -ItemType Directory -Path $KeyDir -Force | Out-Null
    $rsa = New-Rsa
    [IO.File]::WriteAllText($PrivateKey, $rsa.ToXmlString($true), $Utf8)
    [IO.File]::WriteAllText($PublicKey, $rsa.ToXmlString($false), $Utf8)
    $rsa.Clear()
    Write-Host "Private signing key: $PrivateKey" -ForegroundColor Green
    Write-Host '  BACK THIS FILE UP and never share it. Without it you cannot publish updates.' -ForegroundColor Yellow
    Write-Host "Public key written to the kit: $PublicKey" -ForegroundColor Green
}

if ($SetSource) {
    $body = "# Where Start VR looks for updates (latest.json + zip). Set by tools\Publish-Update.ps1 -SetSource.`r`n$($SetSource.Trim())`r`n"
    [IO.File]::WriteAllText((Join-Path $Kit 'update-source.txt'), $body, [Text.Encoding]::ASCII)
    Write-Host "Update source set to: $($SetSource.Trim())" -ForegroundColor Green
}

if (-not $Output) {
    if (-not $InitKey -and -not $SetSource) { Write-Host 'Nothing to do. See the help at the top of this file.' -ForegroundColor Yellow }
    exit 0
}

# ---------------- build a release ----------------
if (-not (Test-Path $PrivateKey)) { throw "No signing key at $PrivateKey. Run with -InitKey first (once)." }
if (-not (Test-Path $PublicKey)) { throw "The kit has no update-key.xml. Run with -InitKey first." }
$rsa = New-Rsa
$rsa.FromXmlString([IO.File]::ReadAllText($PrivateKey))
$pubInKit = New-Rsa; $pubInKit.FromXmlString([IO.File]::ReadAllText($PublicKey))
if ([Convert]::ToBase64String($rsa.ExportParameters($false).Modulus) -ne [Convert]::ToBase64String($pubInKit.ExportParameters($false).Modulus)) {
    throw 'update-key.xml in the kit does not match your private key - installed PCs would refuse this update.'
}

$verMatch = [regex]::Match([IO.File]::ReadAllText((Join-Path $Kit 'Start-VR.ps1')), "(?m)^\`$StartVRVersion\s*=\s*'(\d+(\.\d+){1,3})'")
if (-not $verMatch.Success) { throw 'Could not read $StartVRVersion from Start-VR.ps1' }
$version = $verMatch.Groups[1].Value
$changelog = Join-Path $Kit 'CHANGELOG.md'
if ((Test-Path $changelog) -and -not ([IO.File]::ReadAllText($changelog) -match "(?m)^##\s*\[?$([regex]::Escape($version))\]?")) {
    Write-Host "Warning: CHANGELOG.md has no entry for $version" -ForegroundColor Yellow
}
$src = Join-Path $Kit 'update-source.txt'
if (-not (Test-Path $src) -or -not ([IO.File]::ReadAllLines($src) | Where-Object { $_.Trim() -and -not $_.Trim().StartsWith('#') })) {
    Write-Host 'Warning: update-source.txt is empty - PCs installed from this zip cannot update themselves. Use -SetSource.' -ForegroundColor Yellow
}

if (-not $SkipTests) {
    Write-Host 'Running self-tests...' -ForegroundColor Cyan
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Kit 'tests\Test-StartVR.ps1') | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "Self-tests failed ($LASTEXITCODE). Not publishing." }
}

# Every kit file must be pure ASCII (PS 5.1) and .bat files CRLF.
$files = Get-ChildItem $Kit -Recurse -File | Where-Object {
    $rel = $_.FullName.Substring($Kit.Length + 1)
    $rel -notmatch '^(StartVR\.local\.ps1|update-staging\\|update-backups\\|\.git\\|launcher\\app-release\.txt$)' -and $_.Extension -match '^\.(ps1|bat|txt|md|cs|html|xml|json)$'
}
foreach ($f in $files) {
    $b = [IO.File]::ReadAllBytes($f.FullName)
    if (@($b | Where-Object { $_ -gt 127 }).Count) { throw "Not pure ASCII: $($f.FullName)" }
    if ($f.Extension -eq '.bat' -and ([Text.Encoding]::ASCII.GetString($b) -match "[^`r]`n")) { throw ".bat file is not CRLF: $($f.FullName)" }
}

New-Item -ItemType Directory -Path $Output -Force | Out-Null

# ---- the Start VR app: built once, here. Every PC gets this exact file. ----
$ico = Join-Path $Kit 'tools\app.ico'
$icoOpt = if (Test-Path $ico) { "/win32icon:`"$ico`"" } else { '' }
$appName = "StartVR-App-v$version.exe"
$appPath = Join-Path $Output $appName
$info = "using System.Reflection;`n[assembly: AssemblyCompany(`"Start VR`")]`n[assembly: AssemblyDescription(`"Starts and troubleshoots a SteamVR setup (VIVE Focus Vision + Index controllers)`")]`n" +
        "[assembly: AssemblyCopyright(`"Start VR`")]`n[assembly: AssemblyVersion(`"$version`")]`n[assembly: AssemblyFileVersion(`"$version`")]`n"
New-Exe $appPath @([IO.File]::ReadAllText((Join-Path $Kit 'launcher\StartVRApp.cs')), [IO.File]::ReadAllText((Join-Path $Kit 'debug\TrackingProbe.cs')), $info) `
        @('System.dll', 'System.Core.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll') $icoOpt
$appSha = ((Get-FileHash $appPath -Algorithm SHA256).Hash).ToLowerInvariant()
$pin = "# The ready-made Start VR app of this release (made by tools\Publish-Update.ps1).`r`n" +
       "# Install and Update only use an app file with exactly this SHA-256; this file is inside the signed zip.`r`n" +
       "file=$appName`r`nsha256=$appSha`r`n"
Write-Host "Built $appPath" -ForegroundColor Green

$zipName = "StartVR-v$version.zip"
$zipPath = Join-Path $Output $zipName
if (Test-Path $zipPath) { Remove-Item $zipPath }
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$zip = [IO.Compression.ZipFile]::Open($zipPath, [IO.Compression.ZipArchiveMode]::Create)
try {
    foreach ($f in $files | Sort-Object FullName) {
        $entry = 'StartVR/' + ($f.FullName.Substring($Kit.Length + 1) -replace '\\', '/')    # forward slashes
        [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $f.FullName, $entry)
    }
    $e = $zip.CreateEntry('StartVR/launcher/app-release.txt')
    $w = New-Object IO.StreamWriter($e.Open(), [Text.Encoding]::ASCII); $w.Write($pin); $w.Dispose()
} finally { $zip.Dispose() }

$sha = ((Get-FileHash $zipPath -Algorithm SHA256).Hash).ToLowerInvariant()
$m = [ordered]@{ product = 'StartVR'; version = $version; file = $zipName; sha256 = $sha; size = (Get-Item $zipPath).Length;
                 app = $appName; notes = $Notes; published = (Get-Date).ToString('yyyy-MM-dd HH:mm') ; signature = '' }   # app: its SHA-256 is pinned inside the zip
$m.signature = [Convert]::ToBase64String($rsa.SignData([Text.Encoding]::UTF8.GetBytes((Get-SignedText ([pscustomobject]$m))), 'SHA256'))
$rsa.Clear()
[IO.File]::WriteAllText((Join-Path $Output 'latest.json'), ($m | ConvertTo-Json), $Utf8)
Write-Host "Built $zipPath ($($files.Count) files) and latest.json (v$version, signed)" -ForegroundColor Green

# ---- StartVR.exe: the one file to give a PC (the release zip + the app embedded; installs, then opens the app) ----
$setupPath = Join-Path $Output 'StartVR.exe'
New-Exe $setupPath @([IO.File]::ReadAllText((Join-Path $Kit 'tools\Setup.cs')).Replace('__VERSION__', $version)) `
        @('System.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll', 'System.IO.Compression.dll') `
        "/resource:`"$zipPath`",kit.zip /resource:`"$appPath`",app.exe $icoOpt"
Write-Host "Built $setupPath (give this ONE file to a PC)" -ForegroundColor Green
if ($GitHubRepo) {
    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) { throw 'GitHub CLI (gh) not found.' }
    $n = if ($Notes) { $Notes } else { "Start VR v$version" }
    & gh release create "v$version" $zipPath (Join-Path $Output 'latest.json') $appPath $setupPath --repo $GitHubRepo --title "Start VR v$version" --notes $n
    if ($LASTEXITCODE -ne 0) { throw 'gh release create failed.' }
    Write-Host "Published GitHub release v$version on $GitHubRepo" -ForegroundColor Green
} else {
    Write-Host "Now copy latest.json, the zip and $appName to the update source (and give StartVR.exe to new PCs)." -ForegroundColor Cyan
}
