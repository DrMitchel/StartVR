<#
    Debug-VR.ps1 - live tracking diagnostics ("Debug VR").

    Shows every tracked device (headset, controllers, trackers, base stations)
    live in a browser page and works out WHY tracking glitches:
      - headset (VIVE Focus Vision inside-out) tracking slipping
      - Space Calibrator alignment shifting
      - whole playspace moved (OVR Advanced Settings / re-center)
      - one lighthouse device glitching (reflections, occlusion, IR)
      - wireless / dongle dropouts (pose freezes)
      - base stations losing everything at once
    plus a read-only software check, guided tests and a saved report.

    READ-ONLY. It never starts or changes SteamVR, never changes settings, and
    only writes its own reports to %LOCALAPPDATA%\StartVR\debug-reports.
    The live page is served on 127.0.0.1 only (not reachable from the network).

    Usage:
      Debug-VR.ps1                 SteamVR must already be running (use Start VR)
      Debug-VR.ps1 -Simulate       fake devices with injected faults (demo / testing)
      Debug-VR.ps1 -NoBrowser -DurationSeconds 60    headless run, then save report
    Used by the Start VR app (no window):
      Debug-VR.ps1 -Prepare <file>          software check only; writes line 1 = SteamVR folder,
                                            line 2 = software check JSON, then exits
      Debug-VR.ps1 -SummarizeReport <json>  writes the .txt summary next to a saved report
#>
[CmdletBinding()]
param(
    [switch]$Simulate,
    [switch]$NoBrowser,
    [int]$DurationSeconds = 0,          # 0 = until you press Q
    [int]$Port = 48765,
    [switch]$Detailed,                  # print every check in this window (helpers)
    [string]$Prepare = '',
    [string]$SummarizeReport = '',
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'StartVR')
)

$ErrorActionPreference = 'Stop'

# The OpenVR API is 64-bit only: relaunch in 64-bit PowerShell if needed.
if (-not [Environment]::Is64BitProcess -and [Environment]::Is64BitOperatingSystem) {
    $ps64 = Join-Path $env:windir 'sysnative\WindowsPowerShell\v1.0\powershell.exe'
    $a = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Port $Port -DurationSeconds $DurationSeconds -InstallDir `"$InstallDir`""
    if ($Simulate) { $a += ' -Simulate' }
    if ($NoBrowser) { $a += ' -NoBrowser' }
    if ($Detailed) { $a += ' -Detailed' }
    if ($Prepare) { $a += " -Prepare `"$Prepare`"" }
    if ($SummarizeReport) { $a += " -SummarizeReport `"$SummarizeReport`"" }
    $p = Start-Process $ps64 -ArgumentList $a -NoNewWindow -Wait -PassThru
    exit $p.ExitCode
}

# Reuse Start VR's discovery functions (loads functions + settings only, runs nothing).
. (Join-Path $PSScriptRoot 'Start-VR.ps1') -LoadOnly -InstallDir $InstallDir

$ReportDir = Join-Path $InstallDir 'debug-reports'
$ReportsToKeep = 30

# ---------------- read-only software check ----------------
$script:SwItems = New-Object System.Collections.ArrayList
function Add-Sw([string]$name, [string]$level, [string]$status, [string]$note = '') {
    [void]$script:SwItems.Add([ordered]@{ name = $name; level = $level; status = $status; note = $note })
    if ($Detailed -or $level -eq 'bad') {      # keep the window calm: only real problems unless -Detailed
        $color = @{ ok = 'Green'; warn = 'Yellow'; bad = 'Red' }[$level]; if (-not $color) { $color = 'DarkGray' }
        Write-Host ("  {0,-28} {1}" -f $name, $status) -ForegroundColor $color
        if ($note -and $level -ne 'ok') { Write-Host ("  {0,-28} {1}" -f '', $note) -ForegroundColor DarkGray }
    }
}

function Get-AppStatus($app, [string]$label, [string]$runningNote = '', [string]$missingNote = '') {
    if (-not $app) { Add-Sw $label 'info' 'not installed' $missingNote; return }
    $ver = ''
    if ($app.Kind -eq 'exe') { try { $ver = (Get-Item $app.Target).VersionInfo.ProductVersion } catch { } }
    $v = if ($ver) { " (v$ver)" } else { '' }
    if (Test-AppRunning $app) { Add-Sw $label 'ok' "running$v" $runningNote }
    else { Add-Sw $label 'info' "installed, not running$v" $runningNote }
}

function Invoke-SoftwareCheck {
    Write-Host ''
    Write-Host 'Checking your setup...' -ForegroundColor Cyan
    $S = $null
    try { $S = Resolve-Setup 6>$null } catch { }     # 6>$null hides its own [OK] lines
    if (-not $S) { Add-Sw 'Steam / SteamVR' 'bad' 'not found'; return $null }

    $vr = Get-VRServer
    if ($vr) { Add-Sw 'SteamVR' 'ok' 'running' } else { Add-Sw 'SteamVR' 'warn' 'not running' 'Start VR first for live data.' }

    Get-AppStatus $S.Hub 'VIVE Hub' '' 'VIVE Hub provides the headset driver for SteamVR.'
    if ($S.Hub -and -not (Test-AppRunning $S.Hub) -and $vr) { $script:SwItems[-1].level = 'bad'; $script:SwItems[-1].note = 'SteamVR is running without VIVE Hub - the headset will not track.' }

    # Space Calibrator: driver, app, calibration
    if ($S.SpaceCalDriver) { Add-Sw 'Space Calibrator driver' 'ok' 'registered' }
    else { Add-Sw 'Space Calibrator driver' 'bad' 'NOT registered' 'Without the driver the saved calibration is never applied. Open Space Calibrator once with SteamVR running, or reinstall it.' }
    Get-AppStatus $S.SpaceCal 'Space Calibrator' '' 'Needed to line up the Index controllers / trackers with the headset.'
    $cal = Get-CalibrationState
    if ($cal -eq 'ok') {
        $text = ((Get-ItemProperty $script:CalKey).PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' } |
                 ForEach-Object { "$($_.Name)=$($_.Value)" }) -join "`n"
        $note = 'For drift-free tracking: mount a VIVE Tracker on the headset and turn on Continuous Calibration + auto-start.'
        if ($text -match 'autostart_continuous_calibration"?\s*[:=]\s*"?(true|1)\b') { Add-Sw 'Calibration' 'ok' 'saved, continuous calibration auto-starts' }
        elseif ($text -match 'autostart_continuous_calibration"?\s*[:=]\s*"?(false|0)\b') { Add-Sw 'Calibration' 'warn' 'saved, continuous calibration does NOT auto-start' $note }
        else { Add-Sw 'Calibration' 'ok' 'saved' $note }
    } else { Add-Sw 'Calibration' 'bad' $cal 'No saved Space Calibrator calibration - controllers will not line up with the headset.' }

    # steamvr.vrsettings (read only)
    $settingsFile = Join-Path $S.Steam 'config\steamvr.vrsettings'
    if (Test-Path $settingsFile) {
        try {
            $j = [IO.File]::ReadAllText($settingsFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
            $safe = $j.steamvr -and $j.steamvr.enableSafeMode -eq $true
            if ($safe) { Add-Sw 'SteamVR safe mode' 'bad' 'ON' 'Add-ons (incl. Space Calibrator) are disabled. Start VR fixes this when SteamVR is closed.' }
            else { Add-Sw 'SteamVR safe mode' 'ok' 'off' }
            $blocked = @(); $disabled = @(); $drivers = @()
            foreach ($p in $j.PSObject.Properties) {
                if ($p.Name -notlike 'driver_*') { continue }
                $n = $p.Name.Substring(7); $drivers += $n
                if ($p.Value.blocked_by_safe_mode -eq $true) { $blocked += $n }
                if ($p.Value.enable -eq $false) { $disabled += $n }
            }
            if ($blocked.Count) { Add-Sw 'Blocked drivers' 'bad' ($blocked -join ', ') 'Blocked after a crash. Start VR unblocks them when SteamVR is closed.' }
            $badOff = @($disabled | Where-Object { $_ -match $AlwaysOnDriverPattern -or $_ -match $ViveDriverPattern })
            if ($badOff.Count) { Add-Sw 'Disabled drivers' 'bad' ($badOff -join ', ') 'These must be enabled for this setup.' }
            if ($j.steamvr -and $j.steamvr.activateMultipleDrivers -ne $true) { Add-Sw 'Multiple drivers' 'bad' 'off' 'Index controllers cannot work with the VIVE headset. Start VR fixes this.' }
            if ($drivers.Count) { Add-Sw 'Driver settings found' 'info' ($drivers -join ', ') }
        } catch { Add-Sw 'steamvr.vrsettings' 'warn' 'could not be read' $_.Exception.Message }
    }

    # Other apps that can affect tracking
    $ovras = Find-App 'Advanced\s*Settings' $S.Libs 'OVR.?Advanced|AdvancedSettings'
    Get-AppStatus $ovras 'OVR Advanced Settings' 'Space Drag, Space Turn, Offsets and Motion (gravity) MOVE THE PLAYSPACE. If "Playspace moved" events appear, check those pages and your button bindings for them.'
    $ovrt = Find-App 'OVR\s*Toolkit' $S.Libs
    Get-AppStatus $ovrt 'OVR Toolkit' 'Overlay only; does not move tracking. Heavy overlays can lower frame rate, which looks like stutter, not jumps.'
    $vrcft = Find-App 'VRCFaceTracking' $S.Libs
    Get-AppStatus $vrcft 'VRCFaceTracking' 'Face tracking only; does not affect body tracking.'

    # USB power + wireless dongles
    $usb = Get-UsbSuspend
    if ($usb) {
        if ($usb.AC -eq 0 -and $usb.DC -eq 0) { Add-Sw 'USB selective suspend' 'ok' 'off' }
        else { Add-Sw 'USB selective suspend' 'warn' 'ON' 'Can drop dongles / the headset link. Start VR turns it off.' }
    }
    try {
        $dongles = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue |
                     Where-Object { $_.InstanceId -match '^USB\\VID_28DE&PID_2101\\' })
        $notOk = @($dongles | Where-Object { $_.Status -ne 'OK' })
        $lvl = if ($notOk.Count) { 'bad' } elseif ($dongles.Count -lt 5) { 'warn' } else { 'ok' }
        Add-Sw 'Lighthouse wireless dongles' $lvl "$($dongles.Count) found$(if ($notOk.Count) { ", $($notOk.Count) with errors" })" `
            '2 Index controllers + 3 trackers = 5 dongles (unless the trackers use their own HTC dongles). Put dongles on USB extension cables in view of the play area, spread apart, away from the PC and Wi-Fi router.'
    } catch { }

    return $S
}

# ---------------- report helpers ----------------
function Write-ReportSummary([string]$jsonPath) {
    try {
        $r = [IO.File]::ReadAllText($jsonPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    } catch { return $null }
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add("Debug VR report - $($r.started) - $([math]::Round($r.durationSec)) s - mode: $($r.mode) - $([math]::Round($r.sampleRate)) Hz")
    [void]$lines.Add('')
    [void]$lines.Add('FINDINGS (most important first)')
    if (-not $r.state.diagnosis -or @($r.state.diagnosis).Count -eq 0) { [void]$lines.Add('  No problems detected.') }
    foreach ($f in $r.state.diagnosis) {
        [void]$lines.Add("  [$($f.severity.ToUpper())] $($f.title)")
        [void]$lines.Add("      $($f.evidence)")
        [void]$lines.Add("      What to do: $($f.advice)")
    }
    [void]$lines.Add('')
    [void]$lines.Add('DEVICES')
    foreach ($d in $r.state.devices) {
        $jit = if ($d.jitterAvgMm -ge 0) { '{0:0.00} mm' -f $d.jitterAvgMm } else { '-' }
        [void]$lines.Add(("  {0,-34} {1,-11} jitter {2,-9} jumps {3,-3} lost {4,-3} freezes {5,-3} {6}" -f $d.name, $d.system, $jit, $d.jumps, $d.dropouts, $d.freezes, $d.serial))
    }
    if ($r.state.tests -and @($r.state.tests).Count) {
        [void]$lines.Add(''); [void]$lines.Add('GUIDED TESTS')
        foreach ($t in $r.state.tests) {
            [void]$lines.Add("  $($t.name) test:")
            foreach ($d in $t.devices) { [void]$lines.Add("    $($d.name): $($d.verdict)") }
        }
    }
    [void]$lines.Add(''); [void]$lines.Add('SOFTWARE')
    foreach ($i in $r.software.items) { [void]$lines.Add(("  {0,-28} {1}" -f $i.name, $i.status)) }
    [void]$lines.Add(''); [void]$lines.Add("Full data: $jsonPath")
    $txt = [IO.Path]::ChangeExtension($jsonPath, '.txt')
    [IO.File]::WriteAllText($txt, ($lines -join "`r`n"), (New-Object Text.UTF8Encoding $false))
    return $txt
}

function Remove-OldReports {
    if (-not (Test-Path $ReportDir)) { return }
    Get-ChildItem $ReportDir -File | Where-Object { $_.Name -match '^debug-report-\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}\.(json|txt)$' } |
        Sort-Object Name -Descending | Select-Object -Skip ($ReportsToKeep * 2) | Remove-Item -ErrorAction SilentlyContinue
}

# ==================================================================
# ---- helper modes for the Start VR app (read-only check / summary, no window) ----
if ($Prepare) {
    $S = Invoke-SoftwareCheck 6>$null
    $vrPath = if ($S) { [string]$S.SteamVR } else { '' }
    $sw = (@{ items = @($script:SwItems) } | ConvertTo-Json -Depth 5 -Compress)
    [IO.File]::WriteAllText($Prepare, $vrPath + "`r`n" + $sw, (New-Object Text.UTF8Encoding $false))
    exit 0
}
if ($SummarizeReport) {
    $txt = Write-ReportSummary $SummarizeReport
    Remove-OldReports
    if ($txt) { Write-Output $txt; exit 0 } else { exit 1 }
}

Write-Host ''
Write-Host "Debug VR (Start VR v$StartVRVersion)" -ForegroundColor Cyan
if ($Simulate) { Write-Host 'SIMULATION MODE: fake devices with injected faults, for trying out the tool.' -ForegroundColor Yellow }

$S = Invoke-SoftwareCheck
$nBad = @($script:SwItems | Where-Object { $_.level -eq 'bad' }).Count
if ($nBad -eq 0) { Write-Host '  Setup looks fine.' -ForegroundColor Green }
$swJson = (@{ items = @($script:SwItems) } | ConvertTo-Json -Depth 5 -Compress)

$dll = ''
if (-not $Simulate) {
    if (-not $S) { Write-Host ''; Write-Host 'SteamVR is not installed, nothing to debug. (Try -Simulate for a demo.)' -ForegroundColor Red; exit 1 }
    if (-not (Get-VRServer)) {
        Write-Host ''
        Write-Host 'SteamVR is not running. Start VR first (with the headset and controllers on), then run Debug VR again.' -ForegroundColor Yellow
        Write-Host '(To see what the tool looks like without VR, run it with -Simulate.)' -ForegroundColor DarkGray
        exit 1
    }
    $dll = Join-Path $S.SteamVR 'bin\win64\openvr_api.dll'
    if (-not (Test-Path $dll)) { Write-Host "OpenVR library not found: $dll" -ForegroundColor Red; exit 1 }
}

if (-not ('StartVRDebug.Probe' -as [type])) {
    Add-Type -Path (Join-Path $PSScriptRoot 'debug\TrackingProbe.cs')
}

$probe = New-Object StartVRDebug.Probe
$mode = if ($Simulate) { 'simulate' } else { 'live' }
$err = $probe.Start($mode, $dll, (Join-Path $PSScriptRoot 'debug\debug-view.html'), $Port, $swJson, $ReportDir)
if ($err) {
    Write-Host ''
    Write-Host "Could not read tracking data: $err" -ForegroundColor Red
    Write-Host 'Nothing was changed. (Run with -Simulate to check the tool itself works.)' -ForegroundColor DarkGray
    exit 1
}

$url = "http://127.0.0.1:$($probe.Port)/"
Write-Host ''
Write-Host 'The tracking check is open in your web browser.' -ForegroundColor Green
Write-Host "(If it did not open, go to $url )" -ForegroundColor DarkGray
if (-not $NoBrowser) { Start-Process $url }
Write-Host ''
Write-Host 'Leave this window open. When you are done, click "Finish" on the page.' -ForegroundColor Cyan
Write-Host ''

$started = Get-Date; $lastSave = Get-Date; $lastLine = Get-Date
$interactive = $true
try { $null = [Console]::KeyAvailable } catch { $interactive = $false }
try {
    while ($true) {
        Start-Sleep -Milliseconds 250
        if ($probe.Error) { Write-Host "Probe stopped: $($probe.Error)" -ForegroundColor Red; break }
        if ($probe.QuitRequested) { Start-Sleep -Milliseconds 500; break }      # "Finish" on the page
        if ($DurationSeconds -gt 0 -and ((Get-Date) - $started).TotalSeconds -ge $DurationSeconds) { break }
        if ($interactive -and [Console]::KeyAvailable) {
            $k = [Console]::ReadKey($true)
            if ($k.Key -eq 'Q' -or $k.Key -eq 'Escape') { break }
        }
        if (((Get-Date) - $lastSave).TotalSeconds -ge 60) { try { [void]$probe.SaveReport() } catch { }; $lastSave = Get-Date }
        if ($Detailed -and ((Get-Date) - $lastLine).TotalSeconds -ge 5) {
            $lastLine = Get-Date
            $st = $probe.A
            $causes = ($st.CauseCounts.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object { "$($_.Key) $($_.Value)" }) -join ', '
            if (-not $causes) { $causes = 'no problems yet' }
            Write-Host ("  {0:mm\:ss}  {1} devices  {2:0} Hz  |  {3}" -f ((Get-Date) - $started), $st.Devices.Count, $probe.SampleRate, $causes) -ForegroundColor DarkGray
        }
    }
} finally {
    $json = ''
    try { $json = $probe.SaveReport() } catch { Write-Host "Could not save the report: $($_.Exception.Message)" -ForegroundColor Red }
    $probe.Stop()
    if ($json) {
        $txt = Write-ReportSummary $json
        Remove-OldReports
        Write-Host ''
        Write-Host 'Done. The results were saved here (send them to whoever helps you with VR):' -ForegroundColor Green
        if ($txt) { Write-Host "  $txt" }
        Write-Host "  $json" -ForegroundColor DarkGray
        Write-Host 'You can close this window now.' -ForegroundColor Cyan
    }
}
exit 0
