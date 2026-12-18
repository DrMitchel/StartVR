<#
    Start-VR.ps1
    One-click launcher + problem finder for:
      VIVE Focus Vision (DisplayPort) + Index controllers + base stations
      + OpenVR Space Calibrator + face tracking, on SteamVR.

    Works on any PC with that setup: everything is auto-detected.
    The "Start VR" app (launcher\StartVRApp.cs) is the normal way to use it.

    NOTHING IS FIXED WITHOUT BEING ASKED (user's choice). Problems are printed
    as "[NEEDS FIX] <text>  (fix: <id>)" and only fixed when that id is passed
    with -Fix (the app's "Fix" / "Fix all" buttons do that). Fix ids:
      steamvr      SteamVR settings (safe mode, blocked/disabled drivers, multi-driver)
      calibration  put back the last Space Calibrator calibration backup
      openxr       make SteamVR the OpenXR runtime (admin prompt)
      usb          turn off USB selective suspend
      apps         start Space Calibrator / companion apps that are not running
      vivehub      start VIVE Hub
      all          everything above
    While VR runs, the hidden watchdog REPORTS problems (SteamVR crash, VIVE Hub
    or an app closed) to the app via live-issues.json; it does not fix them.

    SAFETY RULES this script follows
      - Never deletes user data. The only files it ever removes are its own
        (old logs/backups it created, and its own shortcuts/scripts on uninstall).
      - Never closes VIVE Hub (it may be updating the headset firmware).
      - Only closes processes it can positively identify by full path:
        SteamVR's own processes, Space Calibrator and companion apps.
      - SteamVR settings: written only while SteamVR is closed, written to a
        temp file first, verified, then swapped in. The untouched original is
        kept forever, plus the last 10 versions.
      - Changes only the specific settings listed below, never anything else,
        and doesn't override a choice that looks deliberate.
      - Everything system-level it changes (OpenXR runtime, USB power
        setting) is recorded and reverted by -Uninstall.
      - Never fixes anything on its own: only the fix ids passed with -Fix.

    WHAT IT CHANGES
      Steam\config\steamvr.vrsettings:
        activateMultipleDrivers -> true      (Index controllers + VIVE headset)
        enableSafeMode          -> false     (SteamVR sets this after a crash)
        blocked_by_safe_mode    -> false     (drivers SteamVR blocked after a crash)
        lighthouse / Space Calibrator driver "enable" -> true
        VIVE driver "enable"    -> true      (only if exactly one VIVE driver exists)
        forcedDriver            -> removed   (only if it forces a known OTHER headset)
      HKLM\SOFTWARE\Khronos\OpenXR\1 ActiveRuntime -> SteamVR  (admin prompt)
      USB selective suspend (current power plan) -> off
      HKCU\Software\OpenVR-SpaceCalibrator  -> restored from backup, only if lost
    (each only when its fix id is requested)

    Usage:
      Start-VR.ps1              launch + watchdog (reports what needs fixing)
      Start-VR.ps1 -Fix all     fix everything found, then launch
      Start-VR.ps1 -FixOnly -Fix steamvr,usb    fix just these, don't launch
      Start-VR.ps1 -Restart     restart SteamVR + apps from a clean state
      Start-VR.ps1 -CheckOnly   report only, change nothing
      Start-VR.ps1 -Install     install on this PC (shortcuts), then check
      Start-VR.ps1 -Uninstall   remove shortcuts/scripts, revert system changes
#>
[CmdletBinding()]
param(
    [switch]$CheckOnly,
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$Restart,
    [switch]$Watch,                 # internal: the background watchdog
    [switch]$LoadOnly,              # internal: dot-source to load functions only (Debug-VR, Update)
    [switch]$NoUpdate,              # internal: skip the automatic update check
    [string[]]$Fix = @(),           # fix ids to apply (see above); "a,b" also works
    [switch]$FixOnly,               # apply -Fix and exit without starting VR
    [int]$WaitForPid = 0,           # internal (-Uninstall): wait until the Start VR app that asked has closed
    [switch]$ShowDone,              # internal (-Uninstall): show a "removed" message at the end
    [int]$HubWaitSeconds = 15,
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'StartVR'),  # advanced
    [string[]]$ShortcutDir = @()    # advanced: default is Desktop + Start Menu
)

$StartVRVersion = '1.4.0'          # bump on every change; see CHANGELOG.md

# ------------------------------------------------------------------
# Settings. The defaults work on any PC. For a PC that needs something
# different, put overrides in StartVR.local.ps1 next to this script, e.g.
#     $ViveHubExe = 'D:\Apps\VIVE Hub\VIVE Hub.exe'
# ------------------------------------------------------------------
$ViveHubExe = ''                                  # blank = auto-detect
$ViveDriverPattern = 'vive|htc|wave'              # VIVE headset driver names
$AlwaysOnDriverPattern = 'lighthouse|spacecalibrat'  # must never be disabled
# forcedDriver values that force a DIFFERENT headset (removed if found):
$OtherHeadsetDriverPattern = '^(null|lighthouse|oculus|holographic|vrlink|alvr|alvr_server|virtualdesktop|pico\w*|pimax\w*|varjo\w*|bigscreen\w*)$'

# Started after SteamVR, by NAME (Start Menu, Store apps, Program Files,
# Steam libraries). Not installed on a PC = skipped.
$CompanionAppNames = @(
    'VRCFaceTracking'
)
$CompanionAppPaths = @()                          # exact paths (optional)

$SteamVRStartTimeoutSeconds = 90
$CompanionStartDelaySeconds = 10                  # after SteamVR is up
$WatchdogEnabled = $true                          # watches for problems during play and reports them
$CalibrationBackupsToKeep = 20
$SettingsBackupsToKeep = 10
$FixUsbSelectiveSuspend = $true
$AutoUpdate = $true                                # check for a signed update at each Start VR
$UpdateSource = ''                                # blank = first line of update-source.txt
# ------------------------------------------------------------------

$localSettings = Join-Path $PSScriptRoot 'StartVR.local.ps1'
if (Test-Path $localSettings) { . $localSettings }

$ErrorActionPreference = 'Stop'
$script:Unresolved = 0
$script:NeedsFix   = 0
$script:FixSet     = @($Fix | ForEach-Object { "$_" -split '[,; ]+' } | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ })
$script:IssueFile  = Join-Path $InstallDir 'live-issues.json'
$script:Shell      = New-Object -ComObject WScript.Shell
$script:StartMenus = @("$env:ProgramData\Microsoft\Windows\Start Menu\Programs",
                       "$env:APPDATA\Microsoft\Windows\Start Menu\Programs")
$script:Skip       = 'unins|update|crash|helper|report|setup|install'
$script:VrProcessNames = 'vrserver', 'vrmonitor', 'vrcompositor', 'vrdashboard', 'vrwebhelper', 'vrstartup'
$script:CalKey     = 'HKCU:\Software\OpenVR-SpaceCalibrator'
$script:CalKeyReg  = 'HKCU\Software\OpenVR-SpaceCalibrator'
$script:CalDir     = Join-Path $InstallDir 'calibration-backups'
$script:StateFile  = Join-Path $InstallDir 'original-settings.json'
$script:KitFiles   = 'Start-VR.ps1', 'README.txt', 'Debug-VR.ps1', 'debug\TrackingProbe.cs', 'debug\debug-view.html',
                     'Update-StartVR.ps1', 'update-source.txt', 'update-key.xml', 'launcher\StartVRApp.cs', 'launcher\app-release.txt'
# The one .exe: the Start VR app. Normally the publisher's ready-made file (the same on every PC;
# its SHA-256 is pinned in launcher\app-release.txt inside the signed zip). Only if that is not
# available it is compiled on this PC from launcher\StartVRApp.cs + debug\TrackingProbe.cs.
$script:LauncherNames = 'Start VR'
# Files of older versions (v1.0/1.1 .bat files, v1.2 launchers) - removed on install/update
$script:OldKitFiles = 'Start VR.bat', 'Restart VR.bat', 'Check VR Setup.bat', 'Install Start VR.bat', 'Uninstall Start VR.bat',
                      'Debug VR.bat', 'Update Start VR.bat', 'launcher\Launcher.cs',
                      'Restart VR.exe', 'Check VR Setup.exe', 'Debug VR.exe', 'Update Start VR.exe', 'Uninstall Start VR.exe'
$script:LogFile    = $null
$script:Utf8NoBom  = New-Object Text.UTF8Encoding $false

# ---------------- logging / output ----------------
function Write-Log([string]$level, [string]$m) {
    if (-not $script:LogFile) { return }
    try { Add-Content -Path $script:LogFile -Value ("{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}" -f (Get-Date), $level, $m) } catch { }
}
function Ok($m)   { Write-Host "  [OK]    $m" -ForegroundColor Green;  Write-Log 'OK' $m }
function Fixed($m){ Write-Host "  [FIXED] $m" -ForegroundColor Yellow; Write-Log 'FIXED' $m }
function Bad($m)  { $script:Unresolved++; Write-Host "  [!!]    $m" -ForegroundColor Red; Write-Log 'PROBLEM' $m }
function Info($m) { Write-Host "  [i]     $m" -ForegroundColor DarkGray; Write-Log 'INFO' $m }
function Need([string]$id, $m) { $script:NeedsFix++; Write-Host "  [NEEDS FIX] $m  (fix: $id)" -ForegroundColor Yellow; Write-Log 'NEEDS-FIX' "$m (fix: $id)" }
function Test-Fix([string]$id) { return (-not $CheckOnly) -and ($script:FixSet -contains 'all' -or $script:FixSet -contains $id) }

# ---- live issues: what the watchdog found during play, shown by the Start VR app ----
function Get-LiveIssues {
    if (-not (Test-Path $script:IssueFile)) { return @() }
    # PS 5.1: ConvertFrom-Json emits a JSON array as ONE object - unroll it
    try { $j = [IO.File]::ReadAllText($script:IssueFile, [Text.Encoding]::UTF8) | ConvertFrom-Json; return @($j | ForEach-Object { $_ } | Where-Object { $_ -and $_.id }) } catch { return @() }
}
function Save-LiveIssues($list) {
    try {
        New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
        $tmp = "$($script:IssueFile).tmp"
        $json = if (@($list).Count) { ConvertTo-Json -InputObject @($list) -Depth 4 } else { '[]' }
        [IO.File]::WriteAllText($tmp, $json, $script:Utf8NoBom)
        Move-Item $tmp $script:IssueFile -Force
    } catch { Write-Log 'WARN' "Could not write live issues: $($_.Exception.Message)" }
}
function Set-LiveIssue([string]$id, [string]$title, [string]$text, [string]$fix, [switch]$Urgent) {
    $list = @(Get-LiveIssues | Where-Object { $_.id -ne $id })
    $isNew = @(Get-LiveIssues | Where-Object { $_.id -eq $id }).Count -eq 0
    $list += [pscustomobject]@{ id = $id; title = $title; text = $text; fix = $fix; urgent = [bool]$Urgent; time = (Get-Date).ToString('HH:mm') }
    Save-LiveIssues $list
    if ($isNew) { Write-Log 'PROBLEM' "$title - $text"; Show-AppQuietly }
}
function Remove-LiveIssue([string]$id) {
    $all = @(Get-LiveIssues)
    $list = @($all | Where-Object { $_.id -ne $id })
    if ($list.Count -ne $all.Count) { Save-LiveIssues $list; Write-Log 'INFO' "Issue '$id' is gone." }
}
function Clear-LiveIssues { if (Test-Path $script:IssueFile) { Save-LiveIssues @() } }
# Starts the app minimized (no focus stealing) if it is not open; an open app notices the file by itself.
function Show-AppQuietly {
    $exe = Join-Path $InstallDir 'Start VR.exe'
    if (-not (Test-Path $exe)) { return }
    $open = @(Get-Process -Name 'Start VR' -ErrorAction SilentlyContinue | Where-Object { try { $_.Path -ieq $exe } catch { $false } })
    if ($open.Count) { return }
    try { Start-Process $exe -ArgumentList '/notify' -WindowStyle Minimized } catch { }
}

function Start-Logging([string]$prefix) {
    $logDir = Join-Path $InstallDir 'logs'
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
    $script:LogFile = Join-Path $logDir ("{0}-{1:yyyy-MM-dd}.log" -f $prefix, (Get-Date))
    # only our own old log files
    Get-ChildItem $logDir -Filter '*.log' -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^(start-vr|watchdog)-\d{4}-\d{2}-\d{2}\.log$' -and $_.LastWriteTime -lt (Get-Date).AddDays(-14) } |
        Remove-Item -ErrorAction SilentlyContinue
}

# ---------------- remembered original values (for -Uninstall) ----------------
function Get-State {
    if (Test-Path $script:StateFile) {
        try { return ([IO.File]::ReadAllText($script:StateFile, [Text.Encoding]::UTF8) | ConvertFrom-Json) } catch { }
    }
    return [pscustomobject]@{}
}
function Set-State([string]$name, $value, [switch]$Once) {
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    $st = Get-State
    if ($st.PSObject.Properties[$name]) {
        if ($Once) { return }
        $st.$name = $value
    } else {
        $st | Add-Member -NotePropertyName $name -NotePropertyValue $value
    }
    [IO.File]::WriteAllText($script:StateFile, ($st | ConvertTo-Json), $script:Utf8NoBom)
}

# ---------------- discovery ----------------
function Get-SteamPath {
    foreach ($k in 'HKCU:\Software\Valve\Steam', 'HKLM:\SOFTWARE\WOW6432Node\Valve\Steam', 'HKLM:\SOFTWARE\Valve\Steam') {
        $p = Get-ItemProperty -Path $k -ErrorAction SilentlyContinue
        if (-not $p) { continue }
        foreach ($name in 'SteamPath', 'InstallPath') {
            $v = $p.$name
            if ($v -and (Test-Path $v)) { return (Resolve-Path $v).Path }
        }
    }
    return $null
}

function Get-SteamLibraries([string]$steam) {
    $libs = @($steam)
    $vdf = Join-Path $steam 'steamapps\libraryfolders.vdf'
    if (Test-Path $vdf) {
        foreach ($m in [regex]::Matches([IO.File]::ReadAllText($vdf), '"path"\s+"([^"]+)"')) {
            $libs += ($m.Groups[1].Value -replace '\\\\', '\')
        }
    }
    return @($libs | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique)
}

# Kind = 'exe' (Target = full exe path) or 'appx' (Target = AUMID, Dir = package folder)
function New-AppResult($name, $target, $kind, $proc, $dir) {
    if (-not $dir -and $kind -eq 'exe') { $dir = Split-Path $target }
    [pscustomobject]@{ Name = $name; Target = $target; Kind = $kind; Process = $proc; Dir = $dir }
}

function Find-App([string]$pattern, [string[]]$libs, [string]$dirPattern = $pattern) {
    $skip = $script:Skip
    foreach ($menu in $script:StartMenus) {
        if (-not (Test-Path $menu)) { continue }
        $lnks = Get-ChildItem $menu -Recurse -Filter '*.lnk' -ErrorAction SilentlyContinue |
                Where-Object { $_.BaseName -match $pattern -and $_.BaseName -notmatch $skip }
        foreach ($lnk in $lnks) {
            $t = $script:Shell.CreateShortcut($lnk.FullName).TargetPath
            if ($t -and $t -like '*.exe' -and (Test-Path $t) -and ([IO.Path]::GetFileName($t) -notmatch $skip)) {
                return New-AppResult $lnk.BaseName $t 'exe' ([IO.Path]::GetFileNameWithoutExtension($t))
            }
        }
    }
    try {
        $pkg = Get-AppxPackage -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $pattern } | Select-Object -First 1
        if ($pkg) {
            $app  = @((Get-AppxPackageManifest $pkg).Package.Applications.Application)[0]
            $proc = [IO.Path]::GetFileNameWithoutExtension([string]$app.Executable)
            return New-AppResult $pkg.Name "$($pkg.PackageFamilyName)!$($app.Id)" 'appx' $proc $pkg.InstallLocation
        }
    } catch { }
    $roots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, "$env:LOCALAPPDATA\Programs")
    foreach ($lib in $libs) { $roots += (Join-Path $lib 'steamapps\common') }
    foreach ($root in $roots) {
        if (-not $root -or -not (Test-Path $root)) { continue }
        $dirs = Get-ChildItem $root -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $dirPattern }
        foreach ($dir in $dirs) {
            $exe = Get-ChildItem $dir.FullName -Recurse -Depth 3 -Filter '*.exe' -ErrorAction SilentlyContinue |
                   Where-Object { $_.BaseName -match $pattern -and $_.BaseName -notmatch $skip } | Select-Object -First 1
            if ($exe) { return New-AppResult $exe.BaseName $exe.FullName 'exe' $exe.BaseName }
        }
    }
    return $null
}

function Get-ProcPath($p) { try { return $p.Path } catch { return $null } }

# Processes that are positively this app (matched by full path, not just name).
function Get-AppProcesses($app) {
    @(Get-Process -Name $app.Process -ErrorAction SilentlyContinue | Where-Object {
        $path = Get-ProcPath $_
        if (-not $path) { return $false }
        if ($app.Kind -eq 'appx') { return ($app.Dir -and $path -like "$($app.Dir)\*") }
        return ($path -ieq $app.Target)
    })
}

function Test-AppRunning($app) {
    $procs = @(Get-Process -Name $app.Process -ErrorAction SilentlyContinue)
    if ($procs.Count -eq 0) { return $false }
    if ((Get-AppProcesses $app).Count -gt 0) { return $true }
    # same name but path unreadable (e.g. elevated): assume running so we never start a duplicate
    foreach ($p in $procs) { if (-not (Get-ProcPath $p)) { return $true } }
    return $false
}

function Start-App($app) {
    if ($app.Kind -eq 'appx') { Start-Process explorer.exe -ArgumentList "shell:AppsFolder\$($app.Target)" }
    else { Start-Process -FilePath $app.Target -WorkingDirectory (Split-Path $app.Target) }
}

# Polite close first (lets the app save), force only what is still running after 5 s.
function Stop-Processes($procs) {
    $procs = @($procs | Where-Object { $_ })
    if ($procs.Count -eq 0) { return }
    foreach ($p in $procs) { try { [void]$p.CloseMainWindow() } catch { } }
    $deadline = (Get-Date).AddSeconds(5)
    while ((Get-Date) -lt $deadline -and @($procs | Where-Object { -not (Test-Exited $_) }).Count) { Start-Sleep -Milliseconds 500 }
    foreach ($p in $procs) { if (-not (Test-Exited $p)) { try { $p.Kill() } catch { } } }
}

function Stop-App($app) { Stop-Processes (Get-AppProcesses $app) }

function Test-Exited($p) {
    try { return $p.HasExited }
    catch { return -not (Get-Process -Id $p.Id -ErrorAction SilentlyContinue) }
}

# SteamVR's own processes only (must live inside the SteamVR install folder).
function Get-SteamVRProcesses($S) {
    @(Get-Process -Name $script:VrProcessNames -ErrorAction SilentlyContinue | Where-Object {
        $path = Get-ProcPath $_
        $path -and $path -like "$($S.SteamVR)\*"
    })
}

function Resolve-Setup {
    $S = @{}
    $S.Steam = Get-SteamPath
    if (-not $S.Steam) { Bad 'Steam is not installed (or not found).'; return $null }
    Ok "Steam: $($S.Steam)"
    $S.Libs = Get-SteamLibraries $S.Steam

    foreach ($lib in $S.Libs) {
        $c = Join-Path $lib 'steamapps\common\SteamVR'
        if (Test-Path (Join-Path $c 'steamxr_win64.json')) { $S.SteamVR = $c; break }
    }
    if (-not $S.SteamVR) { Bad 'SteamVR is not installed. Install it from Steam (Library > Tools > SteamVR).'; return $null }
    Ok "SteamVR: $($S.SteamVR)"

    if ($ViveHubExe -and (Test-Path $ViveHubExe)) {
        $S.Hub = New-AppResult 'VIVE Hub' $ViveHubExe 'exe' ([IO.Path]::GetFileNameWithoutExtension($ViveHubExe))
    } else {
        $S.Hub = Find-App 'VIVE\s*Hub' @() 'VIVE|HTC'
    }
    if ($S.Hub) { Ok "VIVE Hub: $($S.Hub.Target)" }
    else { Bad 'VIVE Hub not found. Install it, or set $ViveHubExe in StartVR.local.ps1.' }

    $driverDirs = @(Join-Path $S.SteamVR 'drivers')
    $vrpath = Join-Path $env:LOCALAPPDATA 'openvr\openvrpaths.vrpath'
    if (Test-Path $vrpath) {
        try { $ext = ([IO.File]::ReadAllText($vrpath) | ConvertFrom-Json).external_drivers; if ($ext) { $driverDirs += $ext } } catch { }
    }
    foreach ($d in $driverDirs) {
        if (-not $d -or -not (Test-Path $d)) { continue }
        if ((Split-Path $d -Leaf) -match 'spacecalibrat') { $S.SpaceCalDriver = $d; break }
        $hit = Get-ChildItem $d -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'spacecalibrat' } | Select-Object -First 1
        if ($hit) { $S.SpaceCalDriver = $hit.FullName; break }
    }
    $S.SpaceCal = Find-App 'space\s*-?calibrat' $S.Libs
    if ($S.SpaceCalDriver) { Ok "Space Calibrator driver: $($S.SpaceCalDriver)" }
    elseif ($S.SpaceCal)   { Bad 'Space Calibrator is installed but its SteamVR driver is not registered. Open Space Calibrator once with SteamVR running, or reinstall it.' }
    else                   { Bad 'OpenVR Space Calibrator not found. Install it (Steam) - needed for Index controllers with this headset.' }
    if ($S.SpaceCal) { Ok "Space Calibrator app: $($S.SpaceCal.Target)" }

    $S.Companions = @()
    if ($S.SpaceCal) { $S.Companions += $S.SpaceCal }
    foreach ($name in $CompanionAppNames) {
        if (-not $name) { continue }
        $app = Find-App ([regex]::Escape($name) -replace '\\ ', '\s*') $S.Libs
        if ($app) { Ok "Companion app: $name -> $($app.Target)"; $S.Companions += $app }
        else      { Info "Companion app '$name' not installed on this PC (skipped)" }
    }
    foreach ($path in $CompanionAppPaths) {
        if (-not $path) { continue }
        if (Test-Path $path) {
            Ok "Companion app: $path"
            $S.Companions += New-AppResult (Split-Path $path -Leaf) $path 'exe' ([IO.Path]::GetFileNameWithoutExtension($path))
        } else { Bad "Companion app not found: $path" }
    }
    return $S
}

# ---------------- repairs ----------------
function Repair-SteamVRSettings($S) {
    $settingsFile = Join-Path $S.Steam 'config\steamvr.vrsettings'
    if (-not (Test-Path $settingsFile)) { Info 'No steamvr.vrsettings yet (SteamVR has never run on this PC).'; return }
    try { $json = [IO.File]::ReadAllText($settingsFile, [Text.Encoding]::UTF8) | ConvertFrom-Json }
    catch { Bad "Could not read $settingsFile ($($_.Exception.Message)). Left it untouched."; return }

    $changes = @()
    if (-not $json.steamvr) { $json | Add-Member -NotePropertyName steamvr -NotePropertyValue ([pscustomobject]@{}) }
    $sv = $json.steamvr
    if (-not ($sv.PSObject.Properties['activateMultipleDrivers'] -and $sv.activateMultipleDrivers)) {
        if (-not $CheckOnly) { $sv | Add-Member -NotePropertyName activateMultipleDrivers -NotePropertyValue $true -Force }
        $changes += 'Turned on activateMultipleDrivers (Index controllers + VIVE headset)'
    }
    if ($sv.PSObject.Properties['enableSafeMode'] -and $sv.enableSafeMode) {
        if (-not $CheckOnly) { $sv.enableSafeMode = $false }
        $changes += 'SteamVR Safe Mode turned off'
    }
    if ($sv.PSObject.Properties['forcedDriver'] -and $sv.forcedDriver) {
        $fd = [string]$sv.forcedDriver
        if ($fd -match $OtherHeadsetDriverPattern) {
            if (-not $CheckOnly) { $sv.PSObject.Properties.Remove('forcedDriver') }
            $changes += "Removed forcedDriver '$fd' (it forces a different headset)"
        } elseif ($fd -notmatch $ViveDriverPattern) {
            Info "SteamVR forcedDriver is '$fd' - left as is. If the headset isn't found, clear it in SteamVR settings."
        }
    }

    $driverProps = @($json.PSObject.Properties | Where-Object { $_.Name -like 'driver_*' -and $null -ne $_.Value })
    $viveDrivers = @($driverProps | Where-Object { $_.Name -match $ViveDriverPattern })
    foreach ($prop in $driverProps) {
        $sec = $prop.Value
        if ($sec.PSObject.Properties['blocked_by_safe_mode'] -and $sec.blocked_by_safe_mode) {
            if (-not $CheckOnly) { $sec.blocked_by_safe_mode = $false }
            $changes += "Unblocked $($prop.Name) (SteamVR blocked it after a crash)"
        }
        $isOff = $sec.PSObject.Properties['enable'] -and -not $sec.enable
        if (-not $isOff) { continue }
        if ($prop.Name -match $AlwaysOnDriverPattern) {
            if (-not $CheckOnly) { $sec.enable = $true }
            $changes += "Re-enabled $($prop.Name)"
        } elseif ($prop.Name -match $ViveDriverPattern) {
            if ($viveDrivers.Count -eq 1) {
                if (-not $CheckOnly) { $sec.enable = $true }
                $changes += "Re-enabled $($prop.Name)"
            } else {
                Bad ("$($prop.Name) is turned off and there are several VIVE drivers (" + (($viveDrivers | ForEach-Object Name) -join ', ') + "). Not changed - check SteamVR > Settings > Startup > Manage Add-ons and uninstall old HTC software.")
            }
        }
    }
    if ($driverProps.Count) { Info ("SteamVR driver entries: " + (($driverProps | ForEach-Object Name) -join ', ')) }

    if ($changes.Count -eq 0) { Ok 'SteamVR settings: multi-driver on, no Safe Mode, no blocked drivers'; return }
    if (-not (Test-Fix 'steamvr')) { $changes | ForEach-Object { Need 'steamvr' $_ }; return }
    if (Get-VRServer) { Bad 'SteamVR is running, so its settings could not be repaired (it would overwrite them). Close SteamVR, then press Fix again.'; return }

    # --- safe write: keep original forever + rolling backups, write temp, verify, swap ---
    $original = "$settingsFile.startvr-original"
    if (-not (Test-Path $original)) { Copy-Item $settingsFile $original }
    $bakDir = Join-Path $InstallDir 'settings-backups'
    New-Item -ItemType Directory -Path $bakDir -Force | Out-Null
    Copy-Item $settingsFile (Join-Path $bakDir ("steamvr.vrsettings.{0:yyyy-MM-dd_HH-mm-ss}" -f (Get-Date))) -Force
    Get-ChildItem $bakDir -Filter 'steamvr.vrsettings.*' | Sort-Object Name -Descending |
        Select-Object -Skip $SettingsBackupsToKeep | Remove-Item -ErrorAction SilentlyContinue

    $newText = $json | ConvertTo-Json -Depth 64
    if ($newText -match 'System\.Management\.Automation|System\.Object\[\]') {
        Bad 'SteamVR settings are too deeply nested to rewrite safely. Left untouched.'; return
    }
    $tmp = "$settingsFile.startvr-tmp"
    [IO.File]::WriteAllText($tmp, $newText, $script:Utf8NoBom)
    try {
        $check = [IO.File]::ReadAllText($tmp, [Text.Encoding]::UTF8) | ConvertFrom-Json
        if (($check | ConvertTo-Json -Depth 64 -Compress) -ne ($json | ConvertTo-Json -Depth 64 -Compress)) { throw 'verification mismatch' }
    } catch {
        Remove-Item $tmp -ErrorAction SilentlyContinue
        Bad "Could not verify the new SteamVR settings ($($_.Exception.Message)). Left untouched."; return
    }
    try {
        [IO.File]::Replace($tmp, $settingsFile, [NullString]::Value)   # atomic swap
    } catch {
        Remove-Item $tmp -ErrorAction SilentlyContinue
        Bad "Could not save the new SteamVR settings ($($_.Exception.Message)). Left untouched."; return
    }
    $changes | ForEach-Object { Fixed $_ }
}

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Invoke-Elevated([string]$command) {
    if (Test-IsAdmin) { try { Invoke-Expression $command; return $true } catch { return $false } }
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    try {
        $p = Start-Process powershell.exe -Verb RunAs -Wait -PassThru -WindowStyle Hidden `
             -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded
        return ($p.ExitCode -eq 0)
    } catch { return $false }
}

$script:XrKey = 'HKLM:\SOFTWARE\Khronos\OpenXR\1'
function Get-OpenXRRuntime { (Get-ItemProperty -Path $script:XrKey -Name ActiveRuntime -ErrorAction SilentlyContinue).ActiveRuntime }
function ConvertTo-NormPath($p) { if ($p) { ($p -replace '/', '\').TrimEnd('\').ToLowerInvariant() } else { '' } }
function Set-OpenXRRuntime([string]$value) {
    $v = $value -replace "'", "''"
    $k = $script:XrKey
    return Invoke-Elevated ("if (-not (Test-Path '$k')) { New-Item -Path '$k' -Force | Out-Null }; " +
                            "Set-ItemProperty -Path '$k' -Name ActiveRuntime -Value '$v'")
}

function Repair-OpenXR($S) {
    $wanted  = Join-Path $S.SteamVR 'steamxr_win64.json'
    $current = Get-OpenXRRuntime
    if ((ConvertTo-NormPath $current) -eq (ConvertTo-NormPath $wanted)) { Ok 'OpenXR runtime: SteamVR'; return }
    $desc = if ($current) { $current } else { '(none)' }
    if (-not (Test-Fix 'openxr')) { Need 'openxr' "OpenXR runtime is $desc, not SteamVR"; return }
    Set-State 'OriginalOpenXRRuntime' ([string]$current) -Once
    if (Set-OpenXRRuntime $wanted) {
        Set-State 'StartVRSetOpenXRRuntime' $wanted
        Fixed "OpenXR runtime set to SteamVR (was $desc)"
    } else { Bad 'Could not set OpenXR runtime (admin prompt declined?). Set it in SteamVR > Settings > OpenXR.' }
}

$script:UsbSub = '2a737441-1930-4402-8d77-b2bebba308a3'
$script:UsbSet = '48e6b7a6-50f5-4782-a5d4-53bb8f07e226'
function Get-UsbSuspend {
    $out = (cmd.exe /c "powercfg /query SCHEME_CURRENT $($script:UsbSub) $($script:UsbSet) 2>nul") -join "`n"
    $vals = @([regex]::Matches($out, '0x([0-9a-fA-F]{8})') | ForEach-Object { [Convert]::ToInt32($_.Groups[1].Value, 16) })
    if ($vals.Count -lt 2) { return $null }
    return @{ AC = $vals[-2]; DC = $vals[-1] }
}
function Set-UsbSuspend([int]$ac, [int]$dc) {
    cmd.exe /c "powercfg /setacvalueindex SCHEME_CURRENT $($script:UsbSub) $($script:UsbSet) $ac >nul 2>&1 && powercfg /setdcvalueindex SCHEME_CURRENT $($script:UsbSub) $($script:UsbSet) $dc >nul 2>&1 && powercfg /setactive SCHEME_CURRENT >nul 2>&1"
    return ($LASTEXITCODE -eq 0)
}

function Repair-UsbSuspend {
    if (-not $FixUsbSelectiveSuspend) { return }
    $cur = Get-UsbSuspend
    if (-not $cur) { Info 'USB selective suspend setting not exposed on this PC (skipped)'; return }
    if ($cur.AC -eq 0 -and $cur.DC -eq 0) { Ok 'USB selective suspend: off'; return }
    if (-not (Test-Fix 'usb')) { Need 'usb' 'USB selective suspend is on (it can drop the headset USB link / controller dongles)'; return }
    Set-State 'OriginalUsbSuspendAC' $cur.AC -Once
    Set-State 'OriginalUsbSuspendDC' $cur.DC -Once
    if (Set-UsbSuspend 0 0) { Fixed 'USB selective suspend turned off' }
    else { Bad 'Could not turn off USB selective suspend (Control Panel > Power Options > Change plan settings > Advanced > USB settings).' }
}

# ---------------- Space Calibrator calibration protection ----------------
function Get-CalibrationState {
    if (-not (Test-Path $script:CalKey)) { return 'missing' }
    $p = Get-ItemProperty $script:CalKey -ErrorAction SilentlyContinue
    if (-not $p) { return 'empty' }
    $vals = @($p.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' -and "$($_.Value)".Trim() -ne '' })
    if ($vals.Count -eq 0) { return 'empty' }
    return 'ok'
}

function Get-CalibrationBackups {
    if (-not (Test-Path $script:CalDir)) { return @() }
    return @(Get-ChildItem $script:CalDir -Filter 'calibration-*.reg' |
             Where-Object { $_.Name -match '^calibration-\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}\.reg$' } |
             Sort-Object Name -Descending)
}

# A backup may only ever contain the Space Calibrator key - anything else is refused.
function Test-CalibrationFile([string]$path) {
    $allowed = '^\[' + [regex]::Escape(($script:CalKeyReg -replace '^HKCU\\', 'HKEY_CURRENT_USER\')) + '(\\[^\]]*)?\]$'
    $lines = [IO.File]::ReadAllLines($path) | Where-Object { $_ -match '^\[' }
    if (-not $lines) { return $false }
    foreach ($l in $lines) { if ($l -notmatch $allowed) { return $false } }
    return $true
}

function Backup-Calibration {
    if ((Get-CalibrationState) -ne 'ok') { return $false }
    New-Item -ItemType Directory -Path $script:CalDir -Force | Out-Null
    $tmp = Join-Path $script:CalDir 'pending.tmp'
    cmd.exe /c "reg export $($script:CalKeyReg) `"$tmp`" /y >nul 2>&1"
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $tmp)) { return $false }
    $latest = Get-CalibrationBackups | Select-Object -First 1
    if ($latest -and (Get-FileHash $latest.FullName).Hash -eq (Get-FileHash $tmp).Hash) { Remove-Item $tmp; return $false }
    Move-Item $tmp (Join-Path $script:CalDir ("calibration-{0:yyyy-MM-dd_HH-mm-ss}.reg" -f (Get-Date))) -Force
    Get-CalibrationBackups | Select-Object -Skip $CalibrationBackupsToKeep | Remove-Item -ErrorAction SilentlyContinue
    return $true
}

function Restore-Calibration {
    foreach ($b in Get-CalibrationBackups) {
        if (-not (Test-CalibrationFile $b.FullName)) { Write-Log 'WARN' "Skipped unexpected backup file $($b.Name)"; continue }
        cmd.exe /c "reg import `"$($b.FullName)`" >nul 2>&1"
        if ($LASTEXITCODE -eq 0) { return $b }
        return $null
    }
    return $null
}

function Protect-Calibration($S) {
    if (-not $S.SpaceCal -and -not $S.SpaceCalDriver) { return }
    $state = Get-CalibrationState
    $backups = Get-CalibrationBackups
    if ($state -eq 'ok') {
        Ok 'Space Calibrator calibration is saved'
        if (-not $CheckOnly -and (Backup-Calibration)) { Info 'Backed up the current calibration' }
        $text = ((Get-ItemProperty $script:CalKey).PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } |
                 ForEach-Object { "$($_.Name)=$($_.Value)" }) -join "`n"
        if ($text -match 'autostart_continuous_calibration"?\s*[:=]\s*"?(false|0)\b') {
            Info 'Tip: turn on "auto-start continuous calibration" in Space Calibrator so drift is corrected automatically.'
        }
    } elseif ($backups.Count) {
        if (-not (Test-Fix 'calibration')) { Need 'calibration' "Space Calibrator calibration is $state (a backup from $($backups[0].LastWriteTime.ToString('yyyy-MM-dd HH:mm')) can be put back)"; return }
        if ($S.SpaceCal) { Stop-App $S.SpaceCal }   # so it can't overwrite the restore
        $r = Restore-Calibration
        if ($r) { Fixed "Space Calibrator calibration was $state - restored $($r.Name)" }
        else    { Bad 'Space Calibrator calibration is lost and no valid backup could be restored.' }
    } else {
        Info 'No Space Calibrator calibration saved yet. Calibrate once; Start VR backs it up automatically from then on.'
    }
}

# ---------------- session control ----------------
function Get-VRServer { return Get-Process -Name vrserver -ErrorAction SilentlyContinue | Select-Object -First 1 }

function Wait-VRServer([int]$seconds) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $deadline) {
        $p = Get-VRServer
        if ($p) { return $p }
        Start-Sleep -Seconds 2
    }
    return $null
}

# Closes SteamVR + Space Calibrator + companion apps. Never VIVE Hub, never games.
function Stop-VR($S) {
    foreach ($app in $S.Companions) { Stop-App $app }
    Stop-Processes (Get-SteamVRProcesses $S)
    Start-Sleep -Seconds 3
}

function Start-HubAndSteamVR($S) {
    if ($S.Hub -and -not (Test-AppRunning $S.Hub)) {
        Write-Host "  Starting VIVE Hub, waiting $HubWaitSeconds s for the headset..." -ForegroundColor Cyan
        Write-Log 'INFO' 'Starting VIVE Hub'
        Start-App $S.Hub
        Start-Sleep -Seconds $HubWaitSeconds
    }
    Write-Host '  Launching SteamVR...' -ForegroundColor Cyan
    Write-Log 'INFO' 'Launching SteamVR'
    Start-Process 'steam://rungameid/250820'
}

function Start-Companions($S) {
    foreach ($app in $S.Companions) {
        if (Test-AppRunning $app) { Info "$($app.Name) already running" }
        else { Start-App $app; Ok "Started $($app.Name)" }
    }
}

function Start-Watchdog {
    $argList = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`" -Watch -InstallDir `"$InstallDir`""
    Start-Process powershell.exe -ArgumentList $argList -WindowStyle Hidden
}

function Stop-Watchdog {
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match 'Start-VR\.ps1' -and $_.CommandLine -match '\s-Watch\b' -and
                       $_.CommandLine -match [regex]::Escape($InstallDir) } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

# ---------------- watchdog ----------------
# Watches the VR session and REPORTS problems (live-issues.json -> Start VR app).
# It never fixes anything itself: the app shows the problem with a Fix button.
# The only things it does on its own are the normal start of the companion apps
# once SteamVR is ready, and backing up the calibration.
function Invoke-Watchdog {
    $created = $false
    $script:Mutex = New-Object System.Threading.Mutex($true, 'Local\StartVR-Watchdog', [ref]$created)
    if (-not $created) { return }
    Start-Logging 'watchdog'
    Write-Log 'INFO' "===== Watchdog started (v$StartVRVersion) ====="

    $S = Resolve-Setup
    if (-not $S) { Write-Log 'PROBLEM' 'Setup not found; watchdog stopping.'; return }
    $lastBackup = Get-Date

    $vr = Wait-VRServer $SteamVRStartTimeoutSeconds
    if (-not $vr) {
        Set-LiveIssue 'steamvr-start' 'SteamVR did not start' 'Check the headset is switched on and its cable is plugged into the graphics card, then press Fix to try again.' 'restart'
        return
    }
    Remove-LiveIssue 'steamvr-start'

    while ($true) {
        try { $null = $vr.Handle } catch { }       # keep a handle so the exit code can be read
        $vrStartedAt = Get-Date
        $companionsStarted = $false
        Write-Log 'INFO' "SteamVR running (pid $($vr.Id))"

        while (-not (Test-Exited $vr)) {
            Start-Sleep -Seconds 5
            if (Test-Exited $vr) { break }
            $age = ((Get-Date) - $vrStartedAt).TotalSeconds

            if (-not $companionsStarted -and $age -ge $CompanionStartDelaySeconds) {
                Start-Companions $S             # normal start, part of "Start VR"
                $companionsStarted = $true
            }

            if ($S.Hub) {
                if (Test-AppRunning $S.Hub) { Remove-LiveIssue 'vivehub' }
                else { Set-LiveIssue 'vivehub' 'VIVE Hub closed' 'The headset needs VIVE Hub to track. Press Fix to start it again - your game keeps running.' 'vivehub' }
            }

            if ($companionsStarted -and $age -ge ($CompanionStartDelaySeconds + 20)) {
                foreach ($app in $S.Companions) {
                    $id = 'app-' + ($app.Name -replace '[^A-Za-z0-9]', '')
                    if (Test-AppRunning $app) { Remove-LiveIssue $id; continue }
                    $why = if ($S.SpaceCal -and $app.Target -eq $S.SpaceCal.Target) { 'Your hands and trackers can drift away from the headset until it runs again.' } else { 'It stopped while VR was running.' }
                    Set-LiveIssue $id "$($app.Name) closed" "$why Press Fix to start it again." 'apps'
                }
            }

            if (((Get-Date) - $lastBackup).TotalMinutes -ge 5) {
                if (Backup-Calibration) { Write-Log 'INFO' 'Calibration changed - backed up' }
                $lastBackup = Get-Date
            }
        }

        # ---- SteamVR exited ----
        $code = $null
        try { $code = $vr.ExitCode } catch { }
        Start-Sleep -Seconds 10

        $again = Get-VRServer
        if ($again) {                       # SteamVR restarted itself (e.g. after a settings change)
            Write-Log 'INFO' "SteamVR restarted itself (old exit code $code)."
            $vr = $again
            continue
        }

        # Crash = Windows exception exit code (0xC0000005 etc. are negative as Int32),
        # a fresh SteamVR crash dump, or the SteamVR status window left behind (error dialog).
        # A normal quit closes vrmonitor too and exits with 0/1, so it is never "crashed".
        $dumps = @(Get-ChildItem (Join-Path $S.Steam 'dumps') -Filter '*.dmp' -ErrorAction SilentlyContinue |
                   Where-Object { $_.LastWriteTime -gt $vrStartedAt -and $_.Name -match 'vr(server|compositor|monitor|dashboard)' })
        $monitorLeft = (@(Get-SteamVRProcesses $S | Where-Object { $_.ProcessName -eq 'vrmonitor' })).Count -gt 0
        $crashed = (($null -ne $code) -and ($code -lt 0)) -or $dumps.Count -gt 0 -or $monitorLeft
        Write-Log 'INFO' ("SteamVR exited. exit code={0} crash dumps={1} vrmonitor left open={2}" -f $code, $dumps.Count, $monitorLeft)

        [void](Backup-Calibration)
        if (-not $crashed) {
            Clear-LiveIssues
            Write-Log 'INFO' 'SteamVR was closed normally. Watchdog stopping.'
            return
        }
        Clear-LiveIssues
        Set-LiveIssue 'crash' 'SteamVR crashed' 'Press Fix: it closes what is left of SteamVR, repairs its settings, puts your calibration back if it was lost, and starts VR again.' 'restart' -Urgent
        Write-Log 'INFO' 'Crash reported to the Start VR app; watchdog stopping (Fix starts a new one).'
        return
    }
}
# ---------------- install / uninstall ----------------
function Get-ShortcutFolders {
    if ($ShortcutDir -and $ShortcutDir.Count) { return $ShortcutDir }
    return @([Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('Programs'))
}
function Test-OurShortcut([string]$lnkPath) {
    $l = $script:Shell.CreateShortcut($lnkPath)
    return (($l.TargetPath -and $l.TargetPath -like "$InstallDir\*") -or ($l.Arguments -and $l.Arguments -like "*$InstallDir\*"))
}

# Apps & features entry (per user). The default install uses the key "StartVR";
# any other install folder (tests) gets its own key so it can never touch the real one.
function Get-UninstallKey {
    $name = 'StartVR'
    if ($InstallDir.TrimEnd('\') -ine (Join-Path $env:LOCALAPPDATA 'StartVR')) {
        $sha = [Security.Cryptography.SHA1]::Create()
        $name += '-' + (($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($InstallDir.ToLowerInvariant())) | Select-Object -First 4 | ForEach-Object { $_.ToString('x2') }) -join '')
    }
    return "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\$name"
}

# ---- the Start VR app (Start VR.exe) ----
# The publisher's pinned app file: launcher\app-release.txt = "file=<name>" + "sha256=<hex>".
function Get-AppPin([string]$dir) {
    $f = Join-Path $dir 'launcher\app-release.txt'
    if (-not (Test-Path $f)) { return $null }
    $h = @{}
    foreach ($l in [IO.File]::ReadAllLines($f)) { if ($l -match '^\s*(file|sha256)\s*=\s*(\S+)\s*$') { $h[$Matches[1]] = $Matches[2] } }
    if ($h['file'] -notmatch '^[A-Za-z0-9._-]+\.exe$' -or $h['sha256'] -notmatch '^[0-9a-fA-F]{64}$') { return $null }
    return [pscustomobject]@{ File = $h['file']; Sha256 = $h['sha256'].ToLowerInvariant() }
}
function Get-FileSha256([string]$p) {
    if (-not $p -or -not (Test-Path -LiteralPath $p)) { return '' }
    return (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLowerInvariant()
}
# Puts $src in place as "Start VR.exe". A running copy can't be overwritten but can be renamed,
# so it is moved aside (Start VR.exe.old-<ticks>, removed next time).
function Set-AppExe([string]$src) {
    $dst = Join-Path $InstallDir 'Start VR.exe'
    if (Test-Path $dst) {
        try { Remove-Item $dst -Force -ErrorAction Stop }
        catch { Rename-Item $dst ('Start VR.exe.old-{0}' -f [DateTime]::Now.Ticks) -ErrorAction Stop }
    }
    Copy-Item $src $dst -Force
    Get-ChildItem $InstallDir -Filter '*.exe.old-*' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
}
# Installs the app: the publisher's ready-made file if it is here and matches the pinned SHA-256
# (StartVR.exe and the updater put it in <kit>\launcher\StartVR-App.exe), otherwise builds it on
# this PC. Returns 'ready-made', 'built' or $null.
function Install-App([string]$iconExe = '') {
    $pin = Get-AppPin $InstallDir
    if ($pin) {
        if ((Get-FileSha256 (Join-Path $InstallDir 'Start VR.exe')) -eq $pin.Sha256) { return 'ready-made' }
        foreach ($cand in (Join-Path $PSScriptRoot 'launcher\StartVR-App.exe'), (Join-Path $PSScriptRoot $pin.File)) {
            if (-not (Test-Path $cand)) { continue }
            if ((Get-FileSha256 $cand) -ne $pin.Sha256) { Write-Log 'WARN' "$cand does not match the checksum in app-release.txt - not used."; continue }
            try { Set-AppExe $cand; return 'ready-made' } catch { Write-Log 'WARN' "Could not put the app in place: $($_.Exception.Message)" }
        }
        Write-Log 'INFO' 'The ready-made Start VR app is not here - building it on this PC for now (Update-StartVR.ps1 fetches the ready-made one).'
    }
    if (Build-Launchers $iconExe) { return 'built' }
    return $null
}

# FALLBACK: compiles the Start VR app ON THIS PC (launcher\StartVRApp.cs + debug\TrackingProbe.cs)
# into "Start VR.exe". Used only when the publisher's ready-made app isn't available (e.g. installed
# from a copy of the repository). Returns $true if built. $iconExe = an exe whose icon the app gets.
function Build-Launchers([string]$iconExe = '') {
    $src = Join-Path $InstallDir 'launcher\StartVRApp.cs'
    $probe = Join-Path $InstallDir 'debug\TrackingProbe.cs'
    if (-not (Test-Path $src) -or -not (Test-Path $probe)) { return $false }
    $tmp = Join-Path $InstallDir 'launcher\launcher.tmp.exe'
    $ico = Join-Path $InstallDir 'launcher\app.ico'
    try {
        Add-Type -AssemblyName System.Drawing
        if ($iconExe -and (Test-Path $iconExe)) {
            try { $i = [Drawing.Icon]::ExtractAssociatedIcon($iconExe); $fs = [IO.File]::Create($ico); $i.Save($fs); $fs.Close() } catch { }
        }
        $cp = New-Object CodeDom.Compiler.CompilerParameters
        $cp.GenerateExecutable = $true
        $cp.OutputAssembly = $tmp
        $cp.CompilerOptions = '/target:winexe /optimize+'
        if (Test-Path $ico) { $cp.CompilerOptions += " /win32icon:`"$ico`"" }
        foreach ($ref in 'System.dll', 'System.Core.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll') { [void]$cp.ReferencedAssemblies.Add($ref) }
        $info = "[assembly: System.Reflection.AssemblyVersion(`"$StartVRVersion`")]`n[assembly: System.Reflection.AssemblyCompany(`"Start VR`")]`n"
        $r = (New-Object Microsoft.CSharp.CSharpCodeProvider).CompileAssemblyFromSource($cp, [string[]]@([IO.File]::ReadAllText($src), [IO.File]::ReadAllText($probe), $info))
        if ($r.Errors.HasErrors -or -not (Test-Path $tmp)) { Write-Log 'WARN' ('Launcher build failed: ' + (($r.Errors | ForEach-Object { $_.ErrorText }) -join '; ')); return $false }
        $ok = $true
        foreach ($n in $script:LauncherNames) {
            $dst = Join-Path $InstallDir "$n.exe"
            if (Test-Path $dst) {
                try { Remove-Item $dst -Force -ErrorAction Stop }
                catch { try { Rename-Item $dst ("$n.exe.old-{0}" -f [DateTime]::Now.Ticks) -ErrorAction Stop } catch { $ok = $false; continue } }   # in use: move aside
            }
            Copy-Item $tmp $dst -Force
        }
        Get-ChildItem $InstallDir -Filter '*.exe.old-*' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
        return $ok
    } catch { Write-Log 'WARN' "Launcher build failed: $($_.Exception.Message)"; return $false }
    finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
}

function Install-StartVR($S) {
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    $same = (Resolve-Path $PSScriptRoot).Path.TrimEnd('\') -eq (Resolve-Path $InstallDir).Path.TrimEnd('\')
    if (-not $same) {
        foreach ($f in $script:KitFiles + 'StartVR.local.ps1') {
            $src = Join-Path $PSScriptRoot $f
            if (-not (Test-Path $src)) { continue }
            $dst = Join-Path $InstallDir $f
            New-Item -ItemType Directory -Path (Split-Path $dst) -Force | Out-Null
            Copy-Item $src -Destination $dst -Force
        }
        # no pin in this kit (e.g. a copy of the repository): don't keep an older release's pin
        $pinHere = Join-Path $InstallDir 'launcher\app-release.txt'
        if (-not (Test-Path (Join-Path $PSScriptRoot 'launcher\app-release.txt')) -and (Test-Path $pinHere)) { Remove-Item $pinHere -ErrorAction SilentlyContinue }
    }
    foreach ($f in $script:KitFiles) { $p = Join-Path $InstallDir $f; if (Test-Path $p) { Unblock-File $p -ErrorAction SilentlyContinue } }
    foreach ($f in $script:OldKitFiles) { $p = Join-Path $InstallDir $f; if (Test-Path $p) { Remove-Item $p -ErrorAction SilentlyContinue } }   # files of older versions

    $icon = $null
    foreach ($cand in (Join-Path $S.SteamVR 'bin\win64\vrmonitor.exe'), (Join-Path $S.SteamVR 'bin\win32\vrmonitor.exe')) {
        if (Test-Path $cand) { $icon = $cand; break }
    }
    $exes = Install-App $icon
    if ($exes -eq 'ready-made') { Ok 'Start VR app installed' }
    elseif ($exes -eq 'built') { Info 'Start VR app was built on this PC (the ready-made one is fetched by the next update check).' }
    else { Info 'Could not set up the Start VR app on this PC - the icon starts the script directly instead.' }
    $appIcon = Join-Path $InstallDir 'Start VR.exe'

    $made = @()
    foreach ($folder in Get-ShortcutFolders) {
        if (-not $folder -or -not (Test-Path $folder)) { continue }
        foreach ($old in 'Restart VR.lnk', 'Debug VR.lnk') {     # v1.0-1.2 had three icons; the app replaces them
            $p = Join-Path $folder $old
            if ((Test-Path $p) -and (Test-OurShortcut $p)) { Remove-Item $p -ErrorAction SilentlyContinue }
        }
        foreach ($sc in @(@{ N = 'Start VR'; A = ' -Fix none'; P = 'Start-VR.ps1'; D = 'Start the VR setup, and find and fix problems' })) {
            $path = Join-Path $folder "$($sc.N).lnk"
            if ((Test-Path $path) -and -not (Test-OurShortcut $path)) {
                Info "A different '$($sc.N)' shortcut already exists in $folder - left it alone."
                continue
            }
            $lnk = $script:Shell.CreateShortcut($path)
            $exe = Join-Path $InstallDir "$($sc.N).exe"
            if ($exes -and (Test-Path $exe)) { $lnk.TargetPath = $exe; $lnk.Arguments = '' }
            else {
                $lnk.TargetPath = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
                $lnk.Arguments  = "-NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $InstallDir $sc.P)`"$($sc.A)"
            }
            $lnk.WorkingDirectory = $InstallDir
            $lnk.Description      = $sc.D
            if ($exes -and (Test-Path $appIcon)) { $lnk.IconLocation = "$appIcon,0" } elseif ($icon) { $lnk.IconLocation = "$icon,0" }
            $lnk.Save()
            $made += $path
        }
    }

    # Settings > Apps: "Start VR" with an Uninstall button
    $uninst = Join-Path $InstallDir 'Start VR.exe'
    if ($exes -and (Test-Path $uninst)) {
        try {
            $key = Get-UninstallKey
            if (-not (Test-Path $key)) { New-Item -Path $key | Out-Null }
            $vals = @{ DisplayName = 'Start VR'; DisplayVersion = $StartVRVersion; Publisher = 'Start VR'; InstallLocation = $InstallDir;
                       UninstallString = "`"$uninst`" /uninstall"; Comments = 'One-click SteamVR launcher for VIVE Focus Vision + Index controllers' }
            $vals.DisplayIcon = "$uninst,0"
            foreach ($k in $vals.Keys) { Set-ItemProperty -Path $key -Name $k -Value $vals[$k] }
            Set-ItemProperty -Path $key -Name NoModify -Value 1 -Type DWord
            Set-ItemProperty -Path $key -Name NoRepair -Value 1 -Type DWord
        } catch { Info "Could not add Start VR to Settings > Apps: $($_.Exception.Message)" }
    }
    Ok "Installed to $InstallDir"
    if ($made.Count) { Ok ('Shortcuts created: ' + ($made -join ', ')) }
}

function Uninstall-StartVR {
    # The Start VR app that asked for this (Settings > Apps) closes itself first, so its file can be removed.
    if ($WaitForPid) { try { [void](Get-Process -Id $WaitForPid -ErrorAction Stop).WaitForExit(60000) } catch { } }
    Stop-Watchdog
    # Any other open Start VR window of THIS install (identified by full path): polite close, then stop.
    $app = Join-Path $InstallDir 'Start VR.exe'
    Stop-Processes @(Get-Process -Name 'Start VR' -ErrorAction SilentlyContinue | Where-Object { (Get-ProcPath $_) -ieq $app })
    $st = Get-State

    # OpenXR runtime: put back the original, but only if it is still what we set.
    if ($st.PSObject.Properties['StartVRSetOpenXRRuntime']) {
        $orig = [string]$st.OriginalOpenXRRuntime
        $cur  = Get-OpenXRRuntime
        if ((ConvertTo-NormPath $cur) -ne (ConvertTo-NormPath $st.StartVRSetOpenXRRuntime)) {
            Info 'OpenXR runtime was changed by something else since - left as is.'
        } elseif ($orig -and (Test-Path $orig)) {
            if (Set-OpenXRRuntime $orig) { Fixed "OpenXR runtime restored to $orig" }
            else { Bad 'Could not restore the OpenXR runtime (admin prompt declined?).' }
        } else {
            Info 'OpenXR runtime left on SteamVR (the previous one no longer exists).'
        }
    }

    # USB selective suspend: put back the original, but only if it is still what we set.
    if ($st.PSObject.Properties['OriginalUsbSuspendAC']) {
        $cur = Get-UsbSuspend
        if ($cur -and $cur.AC -eq 0 -and $cur.DC -eq 0) {
            if (Set-UsbSuspend ([int]$st.OriginalUsbSuspendAC) ([int]$st.OriginalUsbSuspendDC)) { Fixed 'USB selective suspend restored to its original setting' }
            else { Bad 'Could not restore USB selective suspend.' }
        } else { Info 'USB selective suspend was changed by something else since - left as is.' }
    }

    foreach ($folder in Get-ShortcutFolders) {
        foreach ($n in 'Start VR.lnk', 'Restart VR.lnk', 'Debug VR.lnk') {
            $path = Join-Path $folder $n
            if ((Test-Path $path) -and (Test-OurShortcut $path)) { Remove-Item $path; Fixed "Removed shortcut $path" }
        }
    }
    # Apps & features entry - only if it points at this install
    $key = Get-UninstallKey
    if ((Test-Path $key) -and ((Get-ItemProperty $key -ErrorAction SilentlyContinue).InstallLocation -ieq $InstallDir)) { Remove-Item $key -Recurse; Fixed 'Removed Start VR from Settings > Apps' }

    foreach ($f in @($script:KitFiles) + @($script:OldKitFiles) + @($script:LauncherNames | ForEach-Object { "$_.exe" })) {
        $p = Join-Path $InstallDir $f
        if (Test-Path $p) { Remove-Item $p -ErrorAction SilentlyContinue }   # the running "Start VR.exe /uninstall" deletes itself afterwards
    }
    Get-ChildItem $InstallDir -Filter '*.exe.old-*' -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    foreach ($p in (Join-Path $InstallDir 'launcher\app.ico'), $script:IssueFile) { if (Test-Path $p) { Remove-Item $p -ErrorAction SilentlyContinue } }
    foreach ($d in 'debug', 'launcher') {
        $dir = Join-Path $InstallDir $d
        if ((Test-Path $dir) -and -not (Get-ChildItem $dir -Force)) { Remove-Item $dir -ErrorAction SilentlyContinue }   # only if empty
    }
    if (Test-Path $script:StateFile) { Remove-Item $script:StateFile -ErrorAction SilentlyContinue }
    $left = Test-Path (Join-Path $InstallDir 'Start-VR.ps1')
    if ($left) { Bad 'Some Start VR files could not be removed (in use?). Close Start VR and uninstall again.' } else { Ok 'Start VR removed.' }
    Info "Kept (your data): calibration backups, SteamVR settings backups, debug reports, update backups and logs in $InstallDir"
    Info 'Kept: SteamVR settings as they are now. The untouched original is Steam\config\steamvr.vrsettings.startvr-original'
    if ($ShowDone) {
        try {
            Add-Type -AssemblyName System.Windows.Forms
            $msg = if ($left) { 'Start VR could not be removed completely. Close Start VR, then try again from Settings > Apps.' } else { "Start VR was removed.`n`nYour calibration backups, tracking reports and logs were kept." }
            [void][Windows.Forms.MessageBox]::Show($msg, 'Uninstall Start VR', 'OK', $(if ($left) { 'Warning' } else { 'Information' }))
        } catch { }
    }
}
# ==================================================================
# Main
# ==================================================================
if ($LoadOnly) { return }
if ($Watch) { Invoke-Watchdog; exit 0 }

Write-Host ''
if ($Uninstall) {
    Write-Host 'Uninstalling Start VR' -ForegroundColor Cyan
    Write-Host ''
    Uninstall-StartVR
    exit 0
}

if (-not $CheckOnly -and -not $Install) { Start-Logging 'start-vr' }
Write-Host "Start VR v$StartVRVersion" -ForegroundColor DarkGray
if     ($Install)   { Write-Host 'Installing Start VR on this PC' -ForegroundColor Cyan }
elseif ($CheckOnly) { Write-Host 'VR setup check (no changes will be made)' -ForegroundColor Cyan }
elseif ($FixOnly)   { Write-Host 'Fixing: ' ($script:FixSet -join ', ') -ForegroundColor Cyan }
elseif ($Restart)   { Write-Host 'Restarting VR from a clean state...' -ForegroundColor Cyan }
else                { Write-Host 'Starting VR...' -ForegroundColor Cyan }
Write-Host ''
Write-Log 'INFO' ("===== {0} v{1} =====" -f $(if ($Restart) { 'Restart VR' } else { 'Start VR' }), $StartVRVersion)

# ---- automatic signed update (installed copy only, SteamVR closed, default mode only) ----
$fromInstall = $false
try { $fromInstall = (Resolve-Path $PSScriptRoot).Path.TrimEnd('\') -ieq (Resolve-Path $InstallDir -ErrorAction Stop).Path.TrimEnd('\') } catch { }
if ($AutoUpdate -and $fromInstall -and -not $NoUpdate -and -not $CheckOnly -and -not $Install -and -not $Restart -and -not $FixOnly -and -not (Get-VRServer) -and
    (Test-Path (Join-Path $PSScriptRoot 'Update-StartVR.ps1'))) {
    $u = Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSScriptRoot\Update-StartVR.ps1`" -Auto -InstallDir `"$InstallDir`"" -WindowStyle Hidden -PassThru
    if (-not $u.WaitForExit(120000)) { try { $u.Kill() } catch { }; Write-Log 'WARN' 'Update check timed out' }
    elseif ($u.ExitCode -eq 10) {
        Ok 'Start VR was updated - starting the new version.'
        $fx = if ($script:FixSet.Count) { $script:FixSet -join ',' } else { 'none' }
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $InstallDir 'Start-VR.ps1') -NoUpdate -InstallDir $InstallDir -HubWaitSeconds $HubWaitSeconds -Fix $fx
        exit $LASTEXITCODE
    }
}

$S = Resolve-Setup
if (-not $S) { exit 1 }
if ($Install) {
    Install-StartVR $S
    Write-Host ''
    Write-Host "Checking this PC's setup (no changes):" -ForegroundColor Cyan
    $CheckOnly = $true
}

if (-not $CheckOnly -and -not $Install) { Clear-LiveIssues }   # a new start / fix: old reports are stale

if ($FixOnly) {
    if (Test-Fix 'vivehub') {
        if (-not $S.Hub) { Bad 'VIVE Hub is not installed.' }
        elseif (Test-AppRunning $S.Hub) { Ok 'VIVE Hub is running' }
        else { Start-App $S.Hub; Fixed 'Started VIVE Hub' }
    }
    if (Test-Fix 'apps') {
        if (Get-VRServer) { Start-Companions $S } else { Info 'SteamVR is not running - the apps start with it (press Start VR).' }
    }
    if ((Test-Fix 'steamvr') -or (Test-Fix 'calibration') -or (Test-Fix 'openxr') -or (Test-Fix 'usb')) {
        Protect-Calibration $S
        Repair-SteamVRSettings $S
        Repair-OpenXR $S
        Repair-UsbSuspend
    }
    Write-Host ''
    if ($script:Unresolved -gt 0) { Write-Host "$($script:Unresolved) problem(s) could not be fixed (see [!!] above)." -ForegroundColor Red; exit 1 }
    exit 0
}

if ($Restart -and -not $CheckOnly) {
    Info 'Closing SteamVR, Space Calibrator and companion apps (VIVE Hub keeps running)...'
    Stop-Watchdog
    Stop-VR $S
}

$vrRunning = Get-VRServer
if ($vrRunning -and -not $CheckOnly) {
    Write-Host ''
    Write-Host 'SteamVR is already running.' -ForegroundColor Yellow
    if ($WatchdogEnabled) { Start-Watchdog; Write-Host 'Problem watching is on for this session.' }
    Write-Host 'If something is not working, use "Restart VR".'
    exit 0
}
if ($vrRunning) { Info 'SteamVR is running right now; some results may change when it closes.' }

Protect-Calibration $S
Repair-SteamVRSettings $S
Repair-OpenXR $S
Repair-UsbSuspend

Write-Host ''
if ($CheckOnly) {
    if ($script:NeedsFix -gt 0) { Write-Host "$($script:NeedsFix) thing(s) can be fixed: press Fix in the Start VR app (or run Start-VR.ps1 -Fix all)." -ForegroundColor Yellow }
    if ($script:Unresolved -gt 0) { Write-Host "$($script:Unresolved) problem(s) need attention (see [!!] above)." -ForegroundColor Red; exit 1 }
    if ($script:NeedsFix -eq 0) { Write-Host 'All good.' -ForegroundColor Cyan }
    exit 0
}

Start-HubAndSteamVR $S

if ($WatchdogEnabled) {
    Start-Watchdog
    Ok 'Watching for problems: Space Calibrator and apps start when SteamVR is ready; anything that goes wrong shows up in the Start VR app.'
} else {
    if (Wait-VRServer $SteamVRStartTimeoutSeconds) { Start-Sleep -Seconds $CompanionStartDelaySeconds; Start-Companions $S }
    else { Bad "SteamVR did not start within $SteamVRStartTimeoutSeconds s." }
}

if ($script:Unresolved -gt 0) {
    Write-Host "$($script:Unresolved) problem(s) could not be fixed automatically (see [!!] above)." -ForegroundColor Red
    exit 1
}
exit 0
