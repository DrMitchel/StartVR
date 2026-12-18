<#
    Test-StartVR.ps1 - safe self-tests for Start-VR.ps1

    SAFE TO RUN ON ANY PC, including a dev machine with no VR hardware:
      - never launches SteamVR, VIVE Hub or any VR app
      - never writes the real SteamVR settings, the real Space Calibrator
        registry key, the OpenXR runtime, the power plan, or the Desktop
      - works only in a temp folder and a throwaway registry key
        (HKCU\Software\StartVR-SelfTest*), all removed at the end

    Run:   powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-StartVR.ps1
    Exit code = number of failed tests (0 = all passed).
#>
param(
    [string]$Script = (Join-Path (Split-Path $PSScriptRoot) 'Start-VR.ps1')
)

$ErrorActionPreference = 'Stop'
$script:pass = 0; $script:fail = 0; $script:skipped = 0
function Check([string]$name, $cond) {
    if ($cond) { $script:pass++; Write-Host "  PASS  $name" -ForegroundColor Green }
    else       { $script:fail++; Write-Host "  FAIL  $name" -ForegroundColor Red }
}
function Skip([string]$name, [string]$why) { $script:skipped++; Write-Host "  SKIP  $name ($why)" -ForegroundColor DarkYellow }
function Section([string]$t) { Write-Host ''; Write-Host "== $t ==" -ForegroundColor Cyan }

$Script = (Resolve-Path $Script).Path
$root = Join-Path $env:TEMP ('StartVR-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $root | Out-Null
$testKeys = 'HKCU:\Software\StartVR-SelfTest', 'HKCU:\Software\StartVR-SelfTest-OTHER'
$dummyProcs = @()
$Utf8NoBom = New-Object Text.UTF8Encoding $false

try {
    # ------------------------------------------------------------------
    Section 'Static checks'
    $tokens = $null; $errs = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Script, [ref]$tokens, [ref]$errs)
    Check 'Start-VR.ps1 parses without errors' ($errs.Count -eq 0)
    $errs | ForEach-Object { Write-Host "        $_" -ForegroundColor Red }
    $kitDir = Split-Path $Script
    $nonAscii = @(Get-ChildItem $kitDir -Recurse -File -Include *.ps1, *.bat |
                  Where-Object { [regex]::IsMatch([IO.File]::ReadAllText($_.FullName), '[^\x00-\x7F]') })
    Check 'All .ps1/.bat files are pure ASCII (PowerShell 5.1 reads BOM-less files as ANSI)' ($nonAscii.Count -eq 0)
    $nonAscii | ForEach-Object { Write-Host "        non-ASCII: $($_.FullName)" -ForegroundColor Red }
    $lfBats = @(Get-ChildItem $kitDir -Recurse -File -Filter *.bat |
                Where-Object { [IO.File]::ReadAllText($_.FullName) -match "[^`r]`n" })
    Check 'All .bat files use CRLF line endings' ($lfBats.Count -eq 0)
    $nonAsciiText = @(Get-ChildItem $kitDir -Recurse -File -Include *.cs, *.html, *.txt, *.md, *.xml |
                      Where-Object { [regex]::IsMatch([IO.File]::ReadAllText($_.FullName), '[^\x00-\x7F]') })
    Check 'All other kit text files are pure ASCII (the publisher refuses anything else)' ($nonAsciiText.Count -eq 0)
    $nonAsciiText | ForEach-Object { Write-Host "        non-ASCII: $($_.FullName)" -ForegroundColor Red }
    foreach ($ps in Get-ChildItem $kitDir -Recurse -Filter *.ps1) {
        $e2 = $null; $t2 = $null; [void][System.Management.Automation.Language.Parser]::ParseFile($ps.FullName, [ref]$t2, [ref]$e2)
        Check "$($ps.Name) parses without errors" ($e2.Count -eq 0)
    }
    $kit = 'Start-VR.ps1', 'README.txt', 'Debug-VR.ps1', 'debug\TrackingProbe.cs', 'debug\debug-view.html', 'Update-StartVR.ps1',
           'update-source.txt', 'launcher\StartVRApp.cs', 'tools\Publish-Update.ps1', 'tools\Setup.cs', 'tools\app.ico'
    $missing = @($kit | Where-Object { -not (Test-Path (Join-Path $kitDir $_)) })
    Check 'All kit files present' ($missing.Count -eq 0)
    $missing | ForEach-Object { Write-Host "        missing: $_" -ForegroundColor Red }
    if (-not (Test-Path (Join-Path $kitDir 'update-key.xml'))) { Write-Host '        note: no update-key.xml yet (publisher has not run Publish-Update.ps1 -InitKey) - updates disabled' -ForegroundColor DarkYellow }

    # ------------------------------------------------------------------
    # Load the script's functions and selected settings WITHOUT running its main code.
    $fns = $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false) | ForEach-Object { $_.Extent.Text }
    . ([scriptblock]::Create($fns -join "`n`n"))
    $wanted = 'ViveDriverPattern', 'AlwaysOnDriverPattern', 'OtherHeadsetDriverPattern', 'VrProcessNames', 'Skip', 'KitFiles', 'LauncherNames', 'OldKitFiles'
    $assigns = $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.AssignmentStatementAst] }, $false) |
               Where-Object { $_.Left.Extent.Text -match ('^\$(script:)?(' + ($wanted -join '|') + ')$') -and $_.Parent -eq $ast.EndBlock }
    foreach ($a in $assigns) { . ([scriptblock]::Create($a.Extent.Text)) }
    function Get-VRServer { return $null }   # test stub: behave as if SteamVR is closed
    $script:Unresolved = 0; $script:LogFile = $null; $script:Utf8NoBom = $Utf8NoBom
    $script:Shell = New-Object -ComObject WScript.Shell
    $InstallDir = Join-Path $root 'install'; $SettingsBackupsToKeep = 10; $CalibrationBackupsToKeep = 3; $CheckOnly = $false
    $script:FixSet = @('all'); $script:NeedsFix = 0; $script:IssueFile = Join-Path $InstallDir 'live-issues.json'   # repairs below = "Fix all" pressed
    $script:StateFile = Join-Path $InstallDir 'original-settings.json'
    Check 'Loaded driver patterns from the script' ($ViveDriverPattern -and $AlwaysOnDriverPattern -and $OtherHeadsetDriverPattern)

    # ------------------------------------------------------------------
    Section 'SteamVR settings repair (on copies only)'
    New-Item -ItemType Directory (Join-Path $root 'steam\config') -Force | Out-Null
    $cfg = Join-Path $root 'steam\config\steamvr.vrsettings'
    $S = @{ Steam = (Join-Path $root 'steam'); SteamVR = (Join-Path $root 'steamvr') }

    $realSteam = Get-SteamPath
    $real = if ($realSteam) { Join-Path $realSteam 'config\steamvr.vrsettings' } else { $null }
    if ($real -and (Test-Path $real)) {
        $baseText = [IO.File]::ReadAllText($real, [Text.Encoding]::UTF8)
        $realTime = (Get-Item $real).LastWriteTime
        Write-Host "        using a COPY of this PC's real settings (read-only)" -ForegroundColor DarkGray
    } else {
        $baseText = '{"steamvr":{"mirrorViewGeometry":"0 0 1080 600","supersampleScale":1.25,"name":"T\u00e9st"},"driver_lighthouse":{"PowerManagedBaseStations2":"LHB-1"},"collisionBounds":{"CollisionBoundsColorGammaA":[1,2,3]},"trackers":{"/devices/htc/vive_tracker":"TrackerRole_Waist"}}'
        $realTime = $null
        Write-Host '        no Steam here - using synthetic settings' -ForegroundColor DarkGray
    }
    $base = $baseText | ConvertFrom-Json
    if (-not $base.steamvr) { $base | Add-Member steamvr ([pscustomobject]@{}) }
    if (-not $base.driver_lighthouse) { $base | Add-Member driver_lighthouse ([pscustomobject]@{}) }

    # broken state
    $j = $base | ConvertTo-Json -Depth 64 | ConvertFrom-Json
    $j.steamvr | Add-Member enableSafeMode $true -Force
    $j.steamvr | Add-Member forcedDriver 'oculus' -Force
    $j.driver_lighthouse | Add-Member enable $false -Force
    $j | Add-Member driver_01spacecalibrator ([pscustomobject]@{ blocked_by_safe_mode = $true }) -Force
    $j | Add-Member driver_vivehub ([pscustomobject]@{ enable = $false }) -Force
    [IO.File]::WriteAllText($cfg, ($j | ConvertTo-Json -Depth 64), $Utf8NoBom)
    $before = [IO.File]::ReadAllText($cfg) | ConvertFrom-Json
    Repair-SteamVRSettings $S *> $null
    $a = [IO.File]::ReadAllText($cfg) | ConvertFrom-Json
    Check 'Safe Mode turned off'                      ($a.steamvr.enableSafeMode -eq $false)
    Check 'forcedDriver for another headset removed'  (-not $a.steamvr.PSObject.Properties['forcedDriver'])
    Check 'activateMultipleDrivers turned on'         ($a.steamvr.activateMultipleDrivers -eq $true)
    Check 'lighthouse driver re-enabled'              ($a.driver_lighthouse.enable -eq $true)
    Check 'Safe-Mode-blocked driver unblocked'        ($a.driver_01spacecalibrator.blocked_by_safe_mode -eq $false)
    Check 'single VIVE driver re-enabled'             ($a.driver_vivehub.enable -eq $true)
    $strip = {
        param($o)
        $c = $o | ConvertTo-Json -Depth 64 | ConvertFrom-Json
        foreach ($n in 'enableSafeMode', 'forcedDriver', 'activateMultipleDrivers') { $c.steamvr.PSObject.Properties.Remove($n) }
        $c.driver_lighthouse.PSObject.Properties.Remove('enable')
        $c.driver_01spacecalibrator.PSObject.Properties.Remove('blocked_by_safe_mode')
        $c.driver_vivehub.PSObject.Properties.Remove('enable')
        $c | ConvertTo-Json -Depth 64 -Compress
    }
    Check 'every other setting is byte-for-byte identical' ((& $strip $before) -eq (& $strip $a))
    Check 'untouched original kept (.startvr-original)'    (Test-Path "$cfg.startvr-original")
    Check 'rolling backup written'                          (@(Get-ChildItem (Join-Path $InstallDir 'settings-backups')).Count -ge 1)
    Check 'no temp file left behind'                        (-not (Test-Path "$cfg.startvr-tmp"))

    # deliberate choices
    $j2 = [IO.File]::ReadAllText($cfg) | ConvertFrom-Json
    $j2.steamvr | Add-Member forcedDriver 'somecustomdriver' -Force
    $j2.driver_vivehub.enable = $false
    $j2 | Add-Member driver_vive_business_streaming ([pscustomobject]@{ enable = $false }) -Force
    [IO.File]::WriteAllText($cfg, ($j2 | ConvertTo-Json -Depth 64), $Utf8NoBom)
    Repair-SteamVRSettings $S *> $null
    $b = [IO.File]::ReadAllText($cfg) | ConvertFrom-Json
    Check 'unknown forcedDriver left alone'               ($b.steamvr.forcedDriver -eq 'somecustomdriver')
    Check 'with two VIVE drivers, neither is switched on' ((-not $b.driver_vivehub.enable) -and (-not $b.driver_vive_business_streaming.enable))

    # original never overwritten
    $h1 = (Get-FileHash "$cfg.startvr-original").Hash
    $j3 = [IO.File]::ReadAllText($cfg) | ConvertFrom-Json; $j3.steamvr | Add-Member enableSafeMode $true -Force
    [IO.File]::WriteAllText($cfg, ($j3 | ConvertTo-Json -Depth 64), $Utf8NoBom)
    Repair-SteamVRSettings $S *> $null
    Check 'original backup never overwritten' ($h1 -eq (Get-FileHash "$cfg.startvr-original").Hash)

    # corrupt file
    [IO.File]::WriteAllText($cfg, '{ "steamvr": { broken', $Utf8NoBom); $h = (Get-FileHash $cfg).Hash
    Repair-SteamVRSettings $S *> $null
    Check 'corrupt settings file left untouched' ($h -eq (Get-FileHash $cfg).Hash)

    # check mode
    Copy-Item "$cfg.startvr-original" $cfg -Force; $h = (Get-FileHash $cfg).Hash
    $CheckOnly = $true; Repair-SteamVRSettings $S *> $null; $CheckOnly = $false
    Check 'check mode writes nothing' ($h -eq (Get-FileHash $cfg).Hash)

    # nothing is fixed unless asked (user's rule): no fix id -> only reported as NEEDS FIX
    $script:FixSet = @(); $script:NeedsFix = 0
    $said = Repair-SteamVRSettings $S 6>&1 | Out-String
    Check 'without a Fix request nothing is changed' ($h -eq (Get-FileHash $cfg).Hash)
    Check '...and the problem is reported with its fix id' ($said -match '\[NEEDS FIX\].*\(fix: steamvr\)' -and $script:NeedsFix -gt 0)
    $script:FixSet = @('usb'); $script:NeedsFix = 0
    Repair-SteamVRSettings $S *> $null
    Check 'a different fix id does not touch SteamVR settings' ($h -eq (Get-FileHash $cfg).Hash)
    $script:FixSet = @('all')

    if ($realTime) { Check "this PC's real SteamVR settings were not modified" ($realTime -eq (Get-Item $real).LastWriteTime) }

    # ------------------------------------------------------------------
    Section 'Process safety'
    New-Item -ItemType Directory (Join-Path $root 'a'), (Join-Path $root 'b') -Force | Out-Null
    $exeA = Join-Path $root 'a\startvrdummy.exe'; $exeB = Join-Path $root 'b\startvrdummy.exe'
    Copy-Item "$env:SystemRoot\System32\PING.EXE" $exeA; Copy-Item "$env:SystemRoot\System32\PING.EXE" $exeB
    $pa = Start-Process $exeA -ArgumentList '-n 120 127.0.0.1' -WindowStyle Hidden -PassThru
    $pb = Start-Process $exeB -ArgumentList '-n 120 127.0.0.1' -WindowStyle Hidden -PassThru
    $dummyProcs += $pa, $pb
    Start-Sleep -Seconds 1
    $app = New-AppResult 'Dummy A' $exeA 'exe' 'startvrdummy'
    Check 'app detected as running by full path' (Test-AppRunning $app)
    Stop-App $app; Start-Sleep -Seconds 1
    Check 'the targeted app was stopped' ($pa.HasExited)
    Check 'a different program with the SAME exe name was NOT stopped' (-not $pb.HasExited)
    $vrS = @{ SteamVR = (Join-Path $root 'not-steamvr') }
    Check 'SteamVR process filter ignores processes outside the SteamVR folder' (@(Get-SteamVRProcesses $vrS).Count -eq 0)
    Check 'VIVE Hub is never in the list of things Stop-VR closes' (-not ((Get-Command Stop-VR).Definition -match 'Hub'))

    # ------------------------------------------------------------------
    Section 'Problems during play are reported, not fixed'
    $wd = (Get-Command Invoke-Watchdog).Definition
    Check 'the watchdog never repairs, restores or restarts anything by itself' (-not ($wd -match 'Repair-SteamVRSettings|Restore-Calibration|Start-App |Start-HubAndSteamVR|Stop-VR'))
    function Show-AppQuietly { }       # test stub: don't start an app
    New-Item -ItemType Directory $InstallDir -Force | Out-Null
    Set-LiveIssue 'crash' 'SteamVR crashed' 'Press Fix.' 'restart' -Urgent
    Set-LiveIssue 'vivehub' 'VIVE Hub closed' 'Press Fix.' 'vivehub'
    Set-LiveIssue 'vivehub' 'VIVE Hub closed' 'Press Fix.' 'vivehub'
    $li = @(Get-LiveIssues)
    Check 'issues are written for the app (same issue only once)' ($li.Count -eq 2 -and @($li | Where-Object { $_.id -eq 'crash' -and $_.urgent -and $_.fix -eq 'restart' }).Count -eq 1)
    Remove-LiveIssue 'vivehub'
    Check 'a solved issue disappears' (@(Get-LiveIssues).Count -eq 1)
    Clear-LiveIssues
    Check 'issues are cleared when VR closes normally' (@(Get-LiveIssues).Count -eq 0)

    # ------------------------------------------------------------------
    Section 'Calibration backup / restore (throwaway registry key)'
    $script:CalKey = 'HKCU:\Software\StartVR-SelfTest'; $script:CalKeyReg = 'HKCU\Software\StartVR-SelfTest'
    $script:CalDir = Join-Path $root 'cal'
    foreach ($k in $testKeys) { if (Test-Path $k) { Remove-Item $k -Recurse } }
    Check 'missing key reported as missing' ((Get-CalibrationState) -eq 'missing')
    New-Item $script:CalKey -Force | Out-Null; Set-ItemProperty $script:CalKey -Name profile -Value '{"x":1}'
    Check 'backup saved'                      (Backup-Calibration)
    Check 'unchanged calibration not re-saved' (-not (Backup-Calibration))
    Set-ItemProperty $script:CalKey -Name profile -Value ''
    Check 'emptied key reported as empty'     ((Get-CalibrationState) -eq 'empty')
    $r = Restore-Calibration
    Check 'restored after being emptied'      ($r -and (Get-ItemProperty $script:CalKey).profile -eq '{"x":1}')
    Remove-Item $script:CalKey -Recurse
    $r = Restore-Calibration
    Check 'restored after key deleted'        ($r -and (Get-CalibrationState) -eq 'ok')
    $evil = Join-Path $script:CalDir 'calibration-2099-01-01_00-00-00.reg'
    "Windows Registry Editor Version 5.00`r`n`r`n[HKEY_CURRENT_USER\Software\StartVR-SelfTest-OTHER]`r`n`"x`"=`"y`"`r`n" | Set-Content $evil -Encoding Unicode
    Remove-Item $script:CalKey -Recurse
    $r = Restore-Calibration
    Check 'backup targeting another key is refused' (-not (Test-Path 'HKCU:\Software\StartVR-SelfTest-OTHER'))
    Check '...and the valid backup is used instead' ($r -and $r.Name -ne (Split-Path $evil -Leaf))
    Remove-Item $evil
    1..4 | ForEach-Object { Start-Sleep -Seconds 1; Set-ItemProperty $script:CalKey -Name profile -Value "{`"x`":$(10 + $_)}"; [void](Backup-Calibration) }
    Check "only the newest $CalibrationBackupsToKeep backups are kept" (@(Get-CalibrationBackups).Count -eq $CalibrationBackupsToKeep)

    # ------------------------------------------------------------------
    Section 'Check mode / install / uninstall (temp folders only)'
    $chkDir = Join-Path $root 'checkmode'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Script -CheckOnly -InstallDir $chkDir *> $null
    Check 'check mode creates no files' (-not (Test-Path $chkDir))

    $steamOk = $false
    if ($realSteam) { foreach ($l in Get-SteamLibraries $realSteam) { if (Test-Path (Join-Path $l 'steamapps\common\SteamVR\steamxr_win64.json')) { $steamOk = $true } } }
    if (-not $steamOk) {
        Skip 'install / uninstall' 'Steam + SteamVR not installed on this PC'
    } else {
        $inst = Join-Path $root 'StartVR'; $sc = Join-Path $root 'shortcuts'
        New-Item -ItemType Directory $sc -Force | Out-Null
        $l = $script:Shell.CreateShortcut((Join-Path $sc 'Start VR.lnk')); $l.TargetPath = "$env:SystemRoot\notepad.exe"; $l.Save()
        $l = $script:Shell.CreateShortcut((Join-Path $sc 'Debug VR.lnk')); $l.TargetPath = "$env:SystemRoot\notepad.exe"; $l.Save()      # someone else's
        $l = $script:Shell.CreateShortcut((Join-Path $sc 'Restart VR.lnk')); $l.TargetPath = (Join-Path $inst 'Restart VR.exe'); $l.Save() # ours from v1.2
        $stray = Join-Path $kitDir 'zz-stray-test-file.bat'
        Set-Content $stray 'echo stray'
        try { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Script -Install -InstallDir $inst -ShortcutDir $sc *> $null }
        finally { Remove-Item $stray -ErrorAction SilentlyContinue }
        Check 'installer copied the kit'                ((Test-Path (Join-Path $inst 'Start-VR.ps1')) -and (Test-Path (Join-Path $inst 'launcher\StartVRApp.cs')) -and (Test-Path (Join-Path $inst 'debug\debug-view.html')))
        Check 'installer built the Start VR app on this PC (the only .exe)' ((Test-Path (Join-Path $inst 'Start VR.exe')) -and @(Get-ChildItem $inst -Filter '*.exe').Count -eq 1)
        $appKey = Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall' | Where-Object { (Get-ItemProperty $_.PSPath).InstallLocation -eq $inst }
        Check 'test install got its OWN Settings > Apps entry (not the real "StartVR" one)' ($appKey -and $appKey.PSChildName -like 'StartVR-*' -and (Get-ItemProperty $appKey.PSPath).UninstallString -like '*Start VR.exe" /uninstall')
        Check 'installer did NOT copy unrelated files'  (-not (Test-Path (Join-Path $inst 'zz-stray-test-file.bat')))
        Check 'existing foreign shortcut left alone'    ($script:Shell.CreateShortcut((Join-Path $sc 'Start VR.lnk')).TargetPath -like '*notepad.exe')
        Check 'one icon only: our old Restart VR icon removed, someone else''s Debug VR icon kept' (-not (Test-Path (Join-Path $sc 'Restart VR.lnk')) -and
            $script:Shell.CreateShortcut((Join-Path $sc 'Debug VR.lnk')).TargetPath -like '*notepad.exe')

        # the app itself: visits every page (demo tracking, troubleshooter, reflections check, a reported crash)
        $shots = Join-Path $root 'app-autotest'
        $ap = Start-Process (Join-Path $inst 'Start VR.exe') -ArgumentList "/autotest `"$shots`"" -PassThru
        if (-not $ap.WaitForExit(180000)) { try { $ap.Kill() } catch { } }
        $res = @{}; if (Test-Path (Join-Path $shots 'results.txt')) { Get-Content (Join-Path $shots 'results.txt') | ForEach-Object { $k, $v = $_ -split '=', 2; $res[$k] = $v } }
        Check 'app opens and shows the home page' ($res['finished'] -eq 'yes' -and $res['home_status'] -and -not $res['error'])
        Check 'app troubleshooter runs the checks' ($res['trouble'] -eq 'done')
        Check 'app shows the live tracking view inside the window (demo devices)' ([int]$res['devices'] -ge 6)
        Check 'app reflections check gives a plain answer' ([string]$res['wizard'] -match 'still|moved|shifted')
        Check 'app Finish saves a tracking report + summary' ($res['report'] -and (Test-Path $res['report']))
        Check 'app shows a problem from the watchdog as a card with a Fix button' ([int]$res['issue_cards'] -ge 1 -and $res['issue_title'] -eq 'SteamVR crashed')
        Check 'app screenshots saved' (@(Get-ChildItem $shots -Filter '*.png' -ErrorAction SilentlyContinue).Count -ge 6)

        # Only a fake OpenXR record that can never match the real value (no USB record:
        # uninstall would really change the power plan if the current value were 0/0).
        '{"OriginalOpenXRRuntime":"C:\\nope.json","StartVRSetOpenXRRuntime":"C:\\fake\\steamxr_win64.json"}' |
            Set-Content (Join-Path $inst 'original-settings.json')
        New-Item -ItemType Directory (Join-Path $inst 'calibration-backups') -Force | Out-Null
        Set-Content (Join-Path $inst 'calibration-backups\keepme.txt') 'x'
        $xrBefore = (Get-ItemProperty 'HKLM:\SOFTWARE\Khronos\OpenXR\1' -ErrorAction SilentlyContinue).ActiveRuntime
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Script -Uninstall -InstallDir $inst -ShortcutDir $sc *> $null
        Check 'uninstall removed the scripts'            (-not (Test-Path (Join-Path $inst 'Start-VR.ps1')))
        Check 'uninstall removed the .exe launchers'     (@(Get-ChildItem $inst -Filter '*.exe' -ErrorAction SilentlyContinue).Count -eq 0)
        Check 'uninstall removed its Settings > Apps entry' (-not (Test-Path $appKey.PSPath))
        Check 'uninstall kept user data (backups)'       (Test-Path (Join-Path $inst 'calibration-backups\keepme.txt'))
        Check 'uninstall removed only OUR shortcuts'     ((Test-Path (Join-Path $sc 'Start VR.lnk')) -and (Test-Path (Join-Path $sc 'Debug VR.lnk')))
        Check 'uninstall left an OpenXR runtime it did not set alone' ($xrBefore -eq (Get-ItemProperty 'HKLM:\SOFTWARE\Khronos\OpenXR\1' -ErrorAction SilentlyContinue).ActiveRuntime)
    }

    # ------------------------------------------------------------------
    Section 'Debug VR: tracking probe'
    $vrWasRunning = [bool](Get-Process vrserver -ErrorAction SilentlyContinue)
    if (-not ('StartVRDebug.Probe' -as [type])) { Add-Type -Path (Join-Path $kitDir 'debug\TrackingProbe.cs') }
    Check 'TrackingProbe.cs compiles (C# 5 / .NET Framework)' ('StartVRDebug.Probe' -as [type])

    # Glitch classification on synthetic data (deterministic, no VR needed)
    $A = New-Object StartVRDebug.Analyzer
    $mk = [StartVRDebug.Simulator]
    foreach ($d in @($mk::Make(0, 1, 'HMD', '', 'vive_hub', 'Focus', 1), $mk::Make(1, 2, 'Left', 'left', 'lighthouse', 'Knuckles', 1),
                     $mk::Make(2, 2, 'Right', 'right', 'lighthouse', 'Knuckles', 1), $mk::Make(3, 3, 'Waist', '', 'lighthouse', 'Tracker', 1),
                     $mk::Make(6, 4, 'BS', '', 'lighthouse', 'Base', -1))) { [void]$A.SetDevice($d) }
    $basePos = @{ 0 = @(0, 1.6, 0); 1 = @(-0.3, 1.1, -0.2); 2 = @(0.3, 1.1, -0.2); 3 = @(0, 1.0, 0); 6 = @(-2, 2.2, -2) }
    $off = @{}; foreach ($i in $basePos.Keys) { $off[$i] = @(0.0, 0.0, 0.0) }
    $frozen = @{}; $lostDev = @{}
    $zero = [double[]]@(0, 0, 0); $quat = [double[]]@(0, 0, 0, 1)
    function Invoke-Synthetic([double]$from, [double]$to) {
        for ($t = $from; $t -lt $to; $t += 0.004) {
            foreach ($i in $basePos.Keys) {
                $n = 0.0001 * [math]::Sin($t * 977 + $i * 3)        # 0.1 mm noise
                $p = [double[]]@(($basePos[$i][0] + $off[$i][0] + $n), ($basePos[$i][1] + $off[$i][1] - $n), ($basePos[$i][2] + $off[$i][2] + $n))
                $h = if ($frozen[$i]) { [long]999 } else { [long]($t * 1000000) * 10 + $i }
                $ok = -not $lostDev[$i]
                $A.Feed($i, $t, $p, $quat, $zero, $zero, $(if ($ok) { 200 } else { 201 }), $ok, $true, $h)
            }
            $A.Flush($t)
        }
    }
    function Move-Dev([int[]]$ids, [double]$dx, [double]$dy, [double]$dz) { foreach ($i in $ids) { $off[$i] = @(($off[$i][0] + $dx), ($off[$i][1] + $dy), ($off[$i][2] + $dz)) } }
    Invoke-Synthetic 0 1.0
    Check 'steady devices: no events' ($A.Events.Count -eq 0)
    Check 'stationary jitter measured (< 0.5 mm)' ($A.Devices[1].JitterAvgMm -ge 0 -and $A.Devices[1].JitterAvgMm -lt 0.5)
    Move-Dev @(1) 0.10 0 0;            Invoke-Synthetic 1.0 2.0
    Move-Dev @(1, 2, 3, 6) 0 0 0.05;   Invoke-Synthetic 2.0 3.0
    Move-Dev @(0) 0.05 0 0;            Invoke-Synthetic 3.0 4.0
    Move-Dev @(0, 1, 2, 3, 6) 0.08 0 0; Invoke-Synthetic 4.0 5.0
    $frozen[3] = $true;  Invoke-Synthetic 5.0 5.5; $frozen[3] = $false
    $lostDev[2] = $true; Invoke-Synthetic 5.5 5.8; $lostDev[2] = $false
    Invoke-Synthetic 5.8 6.5
    $cc = $A.CauseCounts
    function Get-Cause([string]$k) { $n = 0; if ($cc.TryGetValue($k, [ref]$n)) { return $n } else { return 0 } }
    Check 'one device jumping alone -> reflection / occlusion (optical)' ((Get-Cause 'optical') -eq 1)
    Check 'all lighthouse devices shifting together -> Space Calibrator'   ((Get-Cause 'calibration') -eq 1)
    Check 'headset jumping alone -> headset tracking'                       ((Get-Cause 'headset') -eq 1)
    Check 'everything moving together -> playspace moved'                   ((Get-Cause 'playspace') -eq 1)
    Check 'pose stops updating -> wireless dropout'                         ((Get-Cause 'radio') -eq 1)
    Check 'one device losing tracking -> short tracking loss'               ((Get-Cause 'occlusion') -eq 1 -and (Get-Cause 'all_lost') -eq 0)
    $mark = $A.Mark(6.0)
    Check '"Glitch NOW" mark links nearby events' ($mark.Detail -like 'Within 2 s:*')
    $stateObj = $null; try { $stateObj = $A.StateJson(100, $true) | ConvertFrom-Json } catch { }
    Check 'state JSON is valid' ($stateObj -and @($stateObj.devices).Count -eq 5 -and @($stateObj.diagnosis).Count -ge 4)

    # Live mode without SteamVR must fail cleanly and must NOT start SteamVR
    $realSteamVR = $null
    if ($realSteam) { foreach ($l in Get-SteamLibraries $realSteam) { $c = Join-Path $l 'steamapps\common\SteamVR\bin\win64\openvr_api.dll'; if (Test-Path $c) { $realSteamVR = $c } } }
    $html = Join-Path $kitDir 'debug\debug-view.html'
    if (-not $realSteamVR) { Skip 'live probe without SteamVR' 'SteamVR not installed' }
    elseif ($vrWasRunning) { Skip 'live probe without SteamVR' 'SteamVR is running right now' }
    else {
        $pl = New-Object StartVRDebug.Probe
        $e = $pl.Start('live', $realSteamVR, $html, 48900, '{}', '')
        Check 'live probe reports "SteamVR is not running" instead of crashing' ($e -match 'not running')
        Start-Sleep -Seconds 3
        Check '...and did not start SteamVR' (-not (Get-Process vrserver -ErrorAction SilentlyContinue))
    }

    # Simulator + local web server
    $ps = New-Object StartVRDebug.Probe
    $rep = Join-Path $root 'debug-reports'
    $e = $ps.Start('simulate', '', $html, 48920, '{"items":[{"name":"x","level":"ok","status":"y","note":""}]}', $rep)
    Check 'simulated probe starts' ($e -eq '')
    if ($e -eq '') {
        Start-Sleep -Seconds 6
        $base = "http://127.0.0.1:$($ps.Port)"
        $page = (Invoke-WebRequest "$base/" -UseBasicParsing).Content
        Check 'server serves the live page' ($page -match 'Debug VR - live tracking view')
        $st = (Invoke-WebRequest "$base/state" -UseBasicParsing).Content | ConvertFrom-Json
        Check 'server returns live state for all simulated devices' (@($st.state.devices).Count -eq 8 -and $st.rate -gt 100)
        Check 'simulated faults are detected' (@($st.state.events).Count -gt 0)
        [void](Invoke-WebRequest "$base/test?name=still:5" -UseBasicParsing); Start-Sleep -Seconds 6
        $st = (Invoke-WebRequest "$base/state" -UseBasicParsing).Content | ConvertFrom-Json
        Check 'guided test runs and produces a verdict per device' (@($st.state.tests).Count -eq 1 -and @($st.state.tests[0].devices).Count -eq 6)
        $saved = ((Invoke-WebRequest "$base/save" -UseBasicParsing).Content | ConvertFrom-Json).path
        Check 'report saved to the reports folder' ($saved -and (Test-Path $saved) -and $saved.StartsWith($rep))
        Check 'server only listens on 127.0.0.1' (@(Get-NetTCPConnection -LocalPort $ps.Port -State Listen -ErrorAction SilentlyContinue | Where-Object { $_.LocalAddress -ne '127.0.0.1' }).Count -eq 0)
        Check 'simple view: page has the plain-language status and the 3 big buttons' ($page -match 'id="sTitle"' -and $page -match 'It just glitched!' -and $page -match 'Check for reflections' -and $page -match '>Finish<')
        Check 'findings carry a plain-language key for the simple view' (@($st.state.diagnosis | Where-Object { -not $_.key }).Count -eq 0)
        [void](Invoke-WebRequest "$base/finish" -UseBasicParsing)
        Check '"Finish" on the page asks Debug VR to stop' ($ps.QuitRequested)
        $ps.Stop()
    }

    # The launcher, headless
    $dbgDir = Join-Path $root 'dbg'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $kitDir 'Debug-VR.ps1') -Simulate -NoBrowser -DurationSeconds 5 -Port 48940 -InstallDir $dbgDir *> $null
    Check 'Debug-VR.ps1 -Simulate runs and writes a readable summary' ($LASTEXITCODE -eq 0 -and @(Get-ChildItem (Join-Path $dbgDir 'debug-reports') -Filter *.txt -ErrorAction SilentlyContinue).Count -eq 1)
    if (-not $vrWasRunning -and -not (Get-Process vrserver -ErrorAction SilentlyContinue)) {
        $dbg2 = Join-Path $root 'dbg2'
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $kitDir 'Debug-VR.ps1') -NoBrowser -DurationSeconds 5 -Port 48960 -InstallDir $dbg2 *> $null
        Check 'Debug-VR.ps1 without SteamVR exits with an error and writes nothing' ($LASTEXITCODE -eq 1 -and -not (Test-Path $dbg2))
    }

    # ------------------------------------------------------------------
    Section 'Updater (temp copy of the kit, temp keys, local folder source)'
    $pub = Join-Path $root 'pub\StartVR'
    New-Item -ItemType Directory $pub -Force | Out-Null
    Get-ChildItem $kitDir -Force | Where-Object { $_.Name -notin 'update-key.xml', '.git' } | Copy-Item -Destination $pub -Recurse -Force
    $keys = Join-Path $root 'keys'; $srcDir = Join-Path $root 'source'
    $publish = Join-Path $pub 'tools\Publish-Update.ps1'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $publish -InitKey -KeyDir $keys -SetSource $srcDir *> $null
    Check 'publisher creates a key pair (private key outside the kit)' ((Test-Path (Join-Path $keys 'startvr-update-private.xml')) -and (Test-Path (Join-Path $pub 'update-key.xml')))
    Check 'public key in the kit holds no private parts' (-not ([IO.File]::ReadAllText((Join-Path $pub 'update-key.xml')) -match '<D>|<P>|<Q>'))
    $out1 = Join-Path $root 'out1'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $publish -Output $out1 -KeyDir $keys -SkipTests *> $null
    $m1 = Get-ChildItem $out1 -Filter 'latest.json' -ErrorAction SilentlyContinue
    Check 'publisher builds a signed zip + latest.json' ($m1 -and @(Get-ChildItem $out1 -Filter 'StartVR-v*.zip').Count -eq 1)
    $app1 = Get-ChildItem $out1 -Filter 'StartVR-App-v*.exe' | Select-Object -First 1
    $pinText = ''
    if ($app1) {
        Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
        $za = [IO.Compression.ZipFile]::OpenRead((Get-ChildItem $out1 -Filter 'StartVR-v*.zip').FullName)
        try {
            $pe = $za.GetEntry('StartVR/launcher/app-release.txt'); if ($pe) { $rd = New-Object IO.StreamReader($pe.Open()); $pinText = $rd.ReadToEnd(); $rd.Dispose() }
            $exeInZip = @($za.Entries | Where-Object { $_.FullName -match '\.exe$' }).Count
        } finally { $za.Dispose() }
    }
    Check 'publisher builds the app ONCE and pins its SHA-256 inside the signed zip (no .exe in the zip)' ($app1 -and $exeInZip -eq 0 -and
        $pinText -match "(?m)^file=$([regex]::Escape($app1.Name))\s*$" -and $pinText -match "(?m)^sha256=$(Get-FileSha256 $app1.FullName)\s*$")
    Check 'the app has its own icon and version info' ($app1 -and [Diagnostics.FileVersionInfo]::GetVersionInfo($app1.FullName).CompanyName -eq 'Start VR')

    function Set-PubVersion([string]$v) {
        $f = Join-Path $pub 'Start-VR.ps1'
        $t = [IO.File]::ReadAllText($f) -replace "(?m)^\`$StartVRVersion\s*=\s*'[\d.]+'", "`$StartVRVersion = '$v'"
        [IO.File]::WriteAllText($f, $t, $Utf8NoBom)
    }
    function Invoke-Update([string[]]$extra) {
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $inst2 'Update-StartVR.ps1') -InstallDir $inst2 -ShortcutDir $sc2 @extra *>&1
        return @{ Code = $LASTEXITCODE; Text = ($out | Out-String) }
    }
    function Get-InstVersion { [regex]::Match([IO.File]::ReadAllText((Join-Path $inst2 'Start-VR.ps1')), "(?m)^\`$StartVRVersion\s*=\s*'([\d.]+)'").Groups[1].Value }

    if (-not $steamOk) { Skip 'updater end-to-end' 'Steam + SteamVR not installed on this PC (install step needs them)' }
    elseif ($vrWasRunning -or (Get-Process vrserver -ErrorAction SilentlyContinue)) { Skip 'updater end-to-end' 'SteamVR is running right now' }
    else {
        # install the published version from its zip, like a friend's PC would
        $x1 = Join-Path $root 'x1'; $inst2 = Join-Path $root 'inst2'; $sc2 = Join-Path $root 'sc2'
        New-Item -ItemType Directory $sc2 -Force | Out-Null
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory((Get-ChildItem $out1 -Filter 'StartVR-v*.zip').FullName, $x1)
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $x1 'StartVR\Start-VR.ps1') -Install -InstallDir $inst2 -ShortcutDir $sc2 *> $null
        $v0 = Get-InstVersion
        Check 'installed from the published zip (icon, app, update key)' ($v0 -and (Test-Path (Join-Path $sc2 'Start VR.lnk')) -and (Test-Path (Join-Path $inst2 'Start VR.exe')) -and (Test-Path (Join-Path $inst2 'update-key.xml')) -and (Test-Path (Join-Path $inst2 'debug\TrackingProbe.cs')))
        $pin0 = Get-AppPin $inst2
        Check 'zip without the ready-made app next to it: the app is built on the PC instead (fallback)' ($pin0 -and (Get-FileSha256 (Join-Path $inst2 'Start VR.exe')) -ne $pin0.Sha256)
        Set-Content (Join-Path $inst2 'StartVR.local.ps1') '# my local settings'
        Set-Content (Join-Path $inst2 'Start VR.bat') '@echo old v1.1 launcher'
        Copy-Item "$env:SystemRoot\System32\PING.EXE" (Join-Path $inst2 'Debug VR.exe')      # a v1.2 launcher
        Set-Content (Join-Path $inst2 'someone-elses.bat') '@echo not ours'

        $r = Invoke-Update @()
        Check 'no update published yet -> "could not reach" / nothing installed' ($r.Code -ne 10 -and (Get-InstVersion) -eq $v0)

        Set-PubVersion '9.0.1'
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $publish -Output $srcDir -KeyDir $keys -SkipTests -Notes 'test release' *> $null
        $r = Invoke-Update @('-CheckOnly')
        Check 'check-only sees the new version and installs nothing' ($r.Code -eq 0 -and $r.Text -match '9\.0\.1' -and (Get-InstVersion) -eq $v0)
        $r = Invoke-Update @()
        Check 'signed update installs (exit 10)' ($r.Code -eq 10 -and (Get-InstVersion) -eq '9.0.1')
        Check 'update kept StartVR.local.ps1' (([IO.File]::ReadAllText((Join-Path $inst2 'StartVR.local.ps1'))).Trim() -eq '# my local settings')
        Check 'update removed our old .bat launcher but nothing else' (-not (Test-Path (Join-Path $inst2 'Start VR.bat')) -and (Test-Path (Join-Path $inst2 'someone-elses.bat')))
        Check 'update rebuilt the app and removed old launchers' ((Test-Path (Join-Path $inst2 'Start VR.exe')) -and -not (Test-Path (Join-Path $inst2 'Debug VR.exe')))
        $pin1 = Get-AppPin $inst2
        Check 'update installed the ready-made app (exactly the pinned file)' ($pin1 -and $pin1.File -eq 'StartVR-App-v9.0.1.exe' -and (Get-FileSha256 (Join-Path $inst2 'Start VR.exe')) -eq $pin1.Sha256)
        Check 'update backed up the previous version' (@(Get-ChildItem (Join-Path $inst2 'update-backups') -Directory).Count -eq 1)
        Check 'update staging cleaned up' (-not (Test-Path (Join-Path $inst2 'update-staging')))
        $r = Invoke-Update @()
        Check 'second run: up to date' ($r.Code -eq 0 -and $r.Text -match 'Up to date')

        # an app that isn't the ready-made one (e.g. built by an older updater) is replaced when up to date ...
        Copy-Item "$env:SystemRoot\System32\PING.EXE" (Join-Path $inst2 'Start VR.exe') -Force
        $r = Invoke-Update @()
        Check 'up-to-date check puts the ready-made app back' ($r.Code -eq 0 -and (Get-FileSha256 (Join-Path $inst2 'Start VR.exe')) -eq $pin1.Sha256)
        # ... but never with a file that doesn't match the pinned checksum
        $srcApp = Join-Path $srcDir $pin1.File; $goodApp = [IO.File]::ReadAllBytes($srcApp)
        $badApp = [byte[]]$goodApp.Clone(); $badApp[$badApp.Length - 100] = $badApp[$badApp.Length - 100] -bxor 0xFF; [IO.File]::WriteAllBytes($srcApp, $badApp)
        Copy-Item "$env:SystemRoot\System32\PING.EXE" (Join-Path $inst2 'Start VR.exe') -Force
        $r = Invoke-Update @()
        Check 'an app file that does not match the pinned checksum is refused' ((Get-FileSha256 (Join-Path $inst2 'Start VR.exe')) -eq (Get-FileSha256 "$env:SystemRoot\System32\PING.EXE"))
        [IO.File]::WriteAllBytes($srcApp, $goodApp)
        $r = Invoke-Update @()

        # tampering
        $mPath = Join-Path $srcDir 'latest.json'
        $good = [IO.File]::ReadAllText($mPath)
        [IO.File]::WriteAllText($mPath, ($good -replace '"version":\s*"9\.0\.1"', '"version":  "9.0.2"'), $Utf8NoBom)
        $r = Invoke-Update @()
        Check 'manifest with a changed version (bad signature) is refused' ($r.Code -eq 1 -and (Get-InstVersion) -eq '9.0.1')
        [IO.File]::WriteAllText($mPath, $good, $Utf8NoBom)

        Set-PubVersion '9.0.2'
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $publish -Output $srcDir -KeyDir $keys -SkipTests *> $null
        $z = Join-Path $srcDir 'StartVR-v9.0.2.zip'; $bytes = [IO.File]::ReadAllBytes($z); $bytes[$bytes.Length - 30] = $bytes[$bytes.Length - 30] -bxor 0xFF
        [IO.File]::WriteAllBytes($z, $bytes)
        $r = Invoke-Update @()
        Check 'zip that does not match the signed checksum is refused' ($r.Code -eq 1 -and (Get-InstVersion) -eq '9.0.1')

        # correctly signed but malicious zip (path escape) is refused
        $evilZip = Join-Path $srcDir 'StartVR-v9.0.3.zip'
        Add-Type -AssemblyName System.IO.Compression
        $fs = [IO.File]::Create($evilZip); $za = New-Object IO.Compression.ZipArchive($fs, [IO.Compression.ZipArchiveMode]::Create)
        $en = $za.CreateEntry('StartVR/../../evil.ps1'); $w = New-Object IO.StreamWriter($en.Open()); $w.Write('# evil'); $w.Dispose()
        $za.Dispose(); $fs.Dispose()
        $sha = ((Get-FileHash $evilZip -Algorithm SHA256).Hash).ToLowerInvariant()
        $rsa = New-Object Security.Cryptography.RSACryptoServiceProvider; $rsa.PersistKeyInCsp = $false
        $rsa.FromXmlString([IO.File]::ReadAllText((Join-Path $keys 'startvr-update-private.xml')))
        $signed = "StartVR-update`n9.0.3`nStartVR-v9.0.3.zip`n$sha".ToLowerInvariant()
        $sig = [Convert]::ToBase64String($rsa.SignData([Text.Encoding]::UTF8.GetBytes($signed), 'SHA256')); $rsa.Clear()
        [IO.File]::WriteAllText($mPath, (@{ product = 'StartVR'; version = '9.0.3'; file = 'StartVR-v9.0.3.zip'; sha256 = $sha; signature = $sig } | ConvertTo-Json), $Utf8NoBom)
        $r = Invoke-Update @()
        Check 'signed zip trying to write outside its folder is refused' ($r.Code -eq 1 -and -not (Test-Path (Join-Path $root 'evil.ps1')) -and -not (Test-Path (Join-Path $inst2 '..\evil.ps1')) -and (Get-InstVersion) -eq '9.0.1')

        # an update whose install step fails is rolled back automatically
        Set-PubVersion '9.0.4'
        $f = Join-Path $pub 'Start-VR.ps1'
        [IO.File]::WriteAllText($f, ([IO.File]::ReadAllText($f) -replace '(?m)^function Install-StartVR\(\$S\) \{', "function Install-StartVR(`$S) {`r`n    throw 'simulated install failure'"), $Utf8NoBom)
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $publish -Output $srcDir -KeyDir $keys -SkipTests *> $null
        $r = Invoke-Update @()
        Check 'failed install is rolled back to the previous version' ($r.Code -eq 1 -and (Get-InstVersion) -eq '9.0.1' -and $r.Text -match 'put back')

        $r = Invoke-Update @('-Rollback')
        Check 'manual rollback restores the version before the update' ($r.Code -eq 0 -and (Get-InstVersion) -eq $v0)

        # StartVR.exe (built by the publisher with the release zip inside): the one file a PC gets
        $setup = Join-Path $out1 'StartVR.exe'
        Check 'publisher builds StartVR.exe' (Test-Path $setup)
        if (Test-Path $setup) {
            $inst3 = Join-Path $root 'inst3'; $sc3 = Join-Path $root 'sc3'; New-Item -ItemType Directory $sc3 -Force | Out-Null
            $sp = Start-Process $setup -ArgumentList "/quiet /nolaunch /installdir `"$inst3`" /shortcutdir `"$sc3`"" -Wait -PassThru
            Check 'StartVR.exe installs everything (scripts, app, icon, setup log)' ($sp.ExitCode -eq 0 -and (Test-Path (Join-Path $inst3 'Start-VR.ps1')) -and
                (Test-Path (Join-Path $inst3 'Start VR.exe')) -and (Test-Path (Join-Path $sc3 'Start VR.lnk')) -and @(Get-ChildItem (Join-Path $inst3 'logs') -Filter 'setup-*.log').Count -eq 1)
            $pin3 = Get-AppPin $inst3
            Check 'StartVR.exe installs the ready-made app (the same file on every PC)' ($pin3 -and (Get-FileSha256 (Join-Path $inst3 'Start VR.exe')) -eq $pin3.Sha256 -and
                (Get-FileSha256 (Join-Path $inst3 'Start VR.exe')) -eq (Get-FileSha256 $app1.FullName))
            $slog = Get-Content (Get-ChildItem (Join-Path $inst3 'logs') -Filter 'setup-*.log' | Select-Object -First 1).FullName -Raw
            Check 'the install ran through the app (StartVR.exe starts no PowerShell itself)' ($slog -match 'Start VR app installed')
            $sp = Start-Process $setup -ArgumentList "/quiet /nolaunch /installdir `"$inst3`" /shortcutdir `"$sc3`"" -Wait -PassThru
            Check 'running StartVR.exe again just opens the app (no reinstall)' ($sp.ExitCode -eq 0 -and @(Get-ChildItem (Join-Path $inst3 'logs') -Filter 'setup-*.log').Count -eq 1)
            $up = Start-Process (Join-Path $inst3 'Start VR.exe') -ArgumentList "/uninstall /quiet /shortcutdir `"$sc3`"" -Wait -PassThru
            $deadline = (Get-Date).AddSeconds(45)
            while ((Get-Date) -lt $deadline -and ((Test-Path (Join-Path $inst3 'Start-VR.ps1')) -or (Test-Path (Join-Path $inst3 'Start VR.exe')))) { Start-Sleep -Milliseconds 500 }
            Check 'uninstall from Settings > Apps removes everything incl. the app (no self-delete trick)' ($up.ExitCode -eq 0 -and -not (Test-Path (Join-Path $inst3 'Start-VR.ps1')) -and @(Get-ChildItem $inst3 -Filter '*.exe').Count -eq 0 -and @(Get-ChildItem $sc3).Count -eq 0)
            Check 'the app has no self-delete trick any more' (-not ([IO.File]::ReadAllText((Join-Path $kitDir 'launcher\StartVRApp.cs')) -match 'cmd\.exe|ping 127'))
        }

        # a PC with a different trusted key refuses releases signed by another key
        $keys2 = Join-Path $root 'keys2'
        $rsa2 = New-Object Security.Cryptography.RSACryptoServiceProvider 2048; $rsa2.PersistKeyInCsp = $false
        [IO.File]::WriteAllText((Join-Path $inst2 'update-key.xml'), $rsa2.ToXmlString($false)); $rsa2.Clear()
        Set-PubVersion '9.0.5'
        [IO.File]::WriteAllText($f, ([IO.File]::ReadAllText($f) -replace "(?m)^    throw 'simulated install failure'\r?\n", ''), $Utf8NoBom)
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $publish -Output $srcDir -KeyDir $keys -SkipTests *> $null
        $r = Invoke-Update @()
        Check 'release signed with a key the PC does not trust is refused' ($r.Code -eq 1 -and (Get-InstVersion) -eq $v0)
    }
}
catch {
    $script:fail++
    Write-Host "  FAIL  test run aborted: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "        $($_.InvocationInfo.PositionMessage)" -ForegroundColor Red
}
finally {
    foreach ($p in $dummyProcs) { try { if (-not $p.HasExited) { $p.Kill() } } catch { } }
    foreach ($k in $testKeys) { if (Test-Path $k) { Remove-Item $k -Recurse -ErrorAction SilentlyContinue } }
    Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction SilentlyContinue |
        Where-Object { $_.PSChildName -like 'StartVR-*' -and "$((Get-ItemProperty $_.PSPath).InstallLocation)" -like "$root*" } |
        Remove-Item -Recurse -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 500
    Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
$color = if ($script:fail) { 'Red' } else { 'Green' }
Write-Host ("{0} passed, {1} failed, {2} skipped" -f $script:pass, $script:fail, $script:skipped) -ForegroundColor $color
exit $script:fail
