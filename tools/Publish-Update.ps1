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
           Runs the self-tests, builds StartVR-vX.Y.Z.zip + latest.json in <folder>.
         Then copy both files to the update source (network share), or:
         Publish-Update.ps1 -Output <folder> -GitHubRepo OWNER/REPO -Notes "..."
           also creates GitHub release vX.Y.Z with both files (needs gh, logged in).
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
    $rel -notmatch '^(StartVR\.local\.ps1|update-staging\\|update-backups\\|\.git\\)' -and $_.Extension -match '^\.(ps1|bat|txt|md|cs|html|xml|json)$'
}
foreach ($f in $files) {
    $b = [IO.File]::ReadAllBytes($f.FullName)
    if (@($b | Where-Object { $_ -gt 127 }).Count) { throw "Not pure ASCII: $($f.FullName)" }
    if ($f.Extension -eq '.bat' -and ([Text.Encoding]::ASCII.GetString($b) -match "[^`r]`n")) { throw ".bat file is not CRLF: $($f.FullName)" }
}

New-Item -ItemType Directory -Path $Output -Force | Out-Null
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
} finally { $zip.Dispose() }

$sha = ((Get-FileHash $zipPath -Algorithm SHA256).Hash).ToLowerInvariant()
$m = [ordered]@{ product = 'StartVR'; version = $version; file = $zipName; sha256 = $sha; size = (Get-Item $zipPath).Length;
                 notes = $Notes; published = (Get-Date).ToString('yyyy-MM-dd HH:mm') ; signature = '' }
$m.signature = [Convert]::ToBase64String($rsa.SignData([Text.Encoding]::UTF8.GetBytes((Get-SignedText ([pscustomobject]$m))), 'SHA256'))
$rsa.Clear()
[IO.File]::WriteAllText((Join-Path $Output 'latest.json'), ($m | ConvertTo-Json), $Utf8)
Write-Host "Built $zipPath ($($files.Count) files) and latest.json (v$version, signed)" -ForegroundColor Green

# ---- StartVR.exe: the one file to give a PC (the release zip embedded; installs, then opens the app) ----
$setupPath = Join-Path $Output 'StartVR.exe'
if (Test-Path $setupPath) { Remove-Item $setupPath }
$src = [IO.File]::ReadAllText((Join-Path $Kit 'tools\Setup.cs')).Replace('__VERSION__', $version)
$cp = New-Object CodeDom.Compiler.CompilerParameters
$cp.GenerateExecutable = $true
$cp.OutputAssembly = $setupPath
$cp.CompilerOptions = "/target:winexe /optimize+ /resource:`"$zipPath`",kit.zip"
foreach ($ref in 'System.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll', 'System.IO.Compression.dll') { [void]$cp.ReferencedAssemblies.Add($ref) }
$res = (New-Object Microsoft.CSharp.CSharpCodeProvider).CompileAssemblyFromSource($cp, $src)
if ($res.Errors.HasErrors -or -not (Test-Path $setupPath)) { throw ('Building StartVR.exe failed: ' + (($res.Errors | ForEach-Object { $_.ToString() }) -join '; ')) }
Write-Host "Built $setupPath (give this ONE file to a PC)" -ForegroundColor Green
if ($GitHubRepo) {
    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) { throw 'GitHub CLI (gh) not found.' }
    $n = if ($Notes) { $Notes } else { "Start VR v$version" }
    & gh release create "v$version" $zipPath (Join-Path $Output 'latest.json') $setupPath --repo $GitHubRepo --title "Start VR v$version" --notes $n
    if ($LASTEXITCODE -ne 0) { throw 'gh release create failed.' }
    Write-Host "Published GitHub release v$version on $GitHubRepo" -ForegroundColor Green
} else {
    Write-Host 'Now copy latest.json and the zip to the update source (and give StartVR.exe to new PCs).' -ForegroundColor Cyan
}
