START VR
VIVE Focus Vision (DisplayPort) + Index controllers + Space Calibrator + SteamVR
================================================================================

Works on any PC with this setup. Nothing to edit: Steam, SteamVR, VIVE Hub,
Space Calibrator and VRCFaceTracking are found automatically.
Everything is in ONE app: "Start VR".


INSTALL (once per PC)
---------------------
1. Double-click "StartVR.exe" (from the GitHub release page, or the copy you
   were sent). A small "Getting Start VR ready..." window shows for a
   moment, then the Start VR app opens.
   If Windows says "Windows protected your PC": More info > Run anyway.
   If an antivirus says "virus detected" / "Trojan ...!ml": that is a false alarm
   (Start VR is new and not signed, so it gets guessed at). Ask your helper - they
   can restore it in Windows Security > Virus & threat protection > Protection
   history, ONLY for a file that came from them or from the DrMitchel/StartVR
   GitHub page. Every PC gets exactly the same Start VR app, so once Microsoft has
   checked it, the warning goes away for everyone.
   - Installs to %LOCALAPPDATA%\StartVR (no admin needed)
   - Adds ONE icon, "Start VR", to the Desktop and Start Menu
   - Adds "Start VR" to Settings > Apps (that's also where you uninstall it)
   Double-clicking StartVR.exe again later just opens the app.
2. Calibrate Space Calibrator once (see TRACKING below). From then on the
   calibration is backed up all the time.


DAILY USE
---------
Base stations on, headset on (DisplayPort into the GRAPHICS CARD), Index
controllers on, then open  START VR  and press the big green button.

The app:
- Checks everything that tends to break (SteamVR Safe Mode, disabled
  drivers, multi-driver mode, OpenXR runtime, USB power saving, a lost
  Space Calibrator calibration).
- NOTHING IS CHANGED WITHOUT ASKING. Each problem is shown in plain words
  with a "Fix" button, plus "Fix all and start VR". You can also start
  anyway without fixing.
- Starts VIVE Hub, waits for the headset, starts SteamVR, then Space
  Calibrator and face tracking.

While you play, Start VR keeps watching, but never interrupts the game:
- If something goes wrong (Space Calibrator or face tracking closed,
  VIVE Hub closed, the headset/a controller/a tracker lost, a battery low)
  a small notification appears and the Start VR button on the taskbar
  flashes. Open it when you are ready: the problem has a "Fix" button.
- If SteamVR itself CRASHES (the game has stopped anyway), Start VR comes
  to the front with "SteamVR crashed" and a "Fix it" button that brings
  everything back, calibration included.
- The calibration is backed up every 5 minutes.
- It stops watching when you close SteamVR normally.

"Restart VR" (on the main screen) closes SteamVR, Space Calibrator and the
companion apps and starts them again from a clean state. VIVE Hub is never
closed (it may be updating the headset).


SOMETHING'S WRONG?  (the blue button)
-------------------------------------
Checks everything in one go and lists it in plain words:
  - Your equipment: headset, hands, trackers (should be 3), base stations,
    batteries - each "OK" or what's wrong + what to do.
  - Programs and settings: VIVE Hub, Space Calibrator, its driver, the
    calibration, face tracking, OVR apps, USB dongles.
Anything that can be fixed has a "Fix" button.

"Watch my tracking live" opens the tracking check inside the app:
  - one big message: "Tracking looks good", or what is wrong + ONE thing to try
  - each device with a coloured dot (good / jumpy / lost / charge me)
  - a picture of where everything is, seen from above
  - "It just glitched!" (or the M key): press it the moment you SEE a glitch
    in the headset. If nothing was detected at that moment, the game
    stuttered; the tracking itself was fine.
  - "Check for reflections": put everything down, step away, 30 seconds,
    then a plain answer.
  - "Finish" saves the results in %LOCALAPPDATA%\StartVR\debug-reports
    ("Open the results folder") - send the newest file to whoever is helping.

What it can tell apart:

  Headset tracking        Only the headset jumped. The Focus Vision's own
                          cameras lost their place (lighting, bare walls,
                          mirrors/windows, dirty cameras). Everything you see
                          moves, so your hands SEEM to dart even though the
                          controllers are fine.
  Space Calibrator shift  All lighthouse devices moved together relative to
                          the headset: the headset<->base station alignment
                          changed (headset drift, or continuous calibration
                          correcting it). Fix: tracker on the headset +
                          continuous calibration (TRACKING, level 3).
  Playspace moved         Headset AND everything else moved together:
                          OVR Advanced Settings (Space Drag / Space Turn /
                          offsets / gravity, often on a button binding) or a
                          re-center.
  Reflection / occlusion  One controller/tracker jumped alone: reflections
                          (mirrors, windows, glossy floor, TV), or it was
                          blocked from the base stations.
  Wireless dropout        The device froze: dongle / radio problem. Dongles
                          on USB extension cables, in view, spread apart.
  Base stations lost      Several devices lost tracking at once: base
                          station power, position, channel or sunlight.

The tracking check only reads tracking data: it never changes any setting,
never starts SteamVR, and nothing is reachable from outside this PC.


FOR HELPERS (the "For helpers..." link on the main screen)
---------------------------------------------------------
- Full setup check (technical): every detail, changes nothing.
- Tracking check live / Demo (fake devices + faults, no VR needed) /
  Tracking details in the browser (every number, event log, Walk test,
  Headset IR test).
- Check for updates, open the reports / logs folders, uninstall, version.


UPDATES
-------
Start VR checks for an update every time you start VR (only while SteamVR
is closed) and installs it by itself; "For helpers... > Check for updates"
does the same by hand.
- Only updates signed by the kit's publisher are accepted (checked with the
  key in update-key.xml) and the download must match the signed checksum;
  anything else is refused.
- The current version is backed up first and put back automatically if the
  update fails. Your StartVR.local.ps1, calibration, logs and reports are
  never touched. (Update-StartVR.ps1 -Rollback goes back by hand.)
- No internet / no update source: Start VR just carries on as normal.

SAFETY - what Start VR will and won't do
-----------------------------------------
- Never fixes or changes anything unless you press Fix / Fix all (or
  Restart VR / Start VR, which only start and stop the VR programs).
- Never deletes your files. It only ever removes its own old logs/backups
  and, on uninstall, its own scripts and shortcut.
- Never closes VIVE Hub, games, or any program it can't positively identify
  by its full path. Apps get a polite close first (so they can save) and are
  only forced after 5 seconds.
- SteamVR settings are only changed while SteamVR is closed: written to a
  temp file, verified, then swapped in. A corrupt or unreadable settings
  file is left alone. The untouched original is kept for good
  (steamvr.vrsettings.startvr-original) plus the last 10 versions in
  %LOCALAPPDATA%\StartVR\settings-backups.
- It doesn't override choices that look deliberate: an unknown forced
  driver is left alone, and if several VIVE drivers exist it won't pick one.
- Calibration backups can only ever restore the Space Calibrator registry
  key; any other content is refused.
- A normal SteamVR close is never treated as a crash.
- "Something's wrong?" and the tracking check change nothing at all.


UNINSTALL
---------
Settings > Apps > Start VR > Uninstall (or "For helpers... > Uninstall").
- Removes the shortcut, scripts and the app.
- Puts the OpenXR runtime and USB power setting back to what they were,
  but only if nothing else has changed them since.
- Keeps your calibration backups, settings backups, debug reports and logs, and leaves the
  current SteamVR settings as they are (the original is next to them).


TRACKING: STOP SPACE CALIBRATOR SLIPPING
----------------------------------------
Why it slips: the headset tracks with its own cameras, the controllers with
base stations. Space Calibrator glues the two together. Whenever the
headset's idea of the room shifts (lost tracking, recenter, dark room,
crash), the glue is off and the controllers drift away from your hands.

Level 1 - what Start VR already does
  * After a crash, SteamVR's Safe Mode blocks Space Calibrator's driver, so
    the saved calibration isn't applied - this is the usual "we have to redo
    tracking after every crash". Start VR spots that before every start and
    after a crash, and "Fix" undoes it.
  * The calibration (stored in the registry) is backed up (last 20 copies in
    %LOCALAPPDATA%\StartVR\calibration-backups); if it is lost, "Fix" puts
    the last good one back.
    To go back to an older one: close SteamVR, double-click that .reg file.

Level 2 - settings (once)
  * In Space Calibrator, after a good calibration: turn on
    "Lock relative transform" / relative position lock if offered.
  * Headset: turn OFF hand tracking and keep the VIVE controllers off, so
    they never take over from the Index controllers.
  * Don't redo the headset's room setup and avoid "recenter".
  * Keep lighting constant, avoid bare walls/mirrors/windows in view.
    The headset's cameras need light and visual detail to keep their map.

Level 3 - the real fix: CONTINUOUS CALIBRATION (no more slipping)
  Mount a base-station tracker (VIVE Tracker 3.0 or Tundra Tracker) rigidly
  on the headset. Your Space Calibrator version (Steam) has Continuous
  Calibration: it compares the tracker with the headset all the time and
  corrects drift automatically, during play and after every restart.
    1. Mount the tracker firmly (it must not wobble). Pair it in SteamVR.
    2. In Space Calibrator pick the headset as the reference device and the
       tracker as the target, then start Continuous Calibration.
    3. Turn on auto-start for continuous calibration.
  With this, a crash or restart no longer needs any recalibration at all.


ONE-TIME CLEAN-UP (stops things changing underneath you)
--------------------------------------------------------
- Uninstall unused VR software: Meta/Oculus app, Virtual Desktop, Pico
  Connect, Windows Mixed Reality, old HTC tools (VIVE Business Streaming,
  VIVE Streaming Hub, VIVE Console).
- Turn off automatic updates for the headset firmware and VIVE Hub; update
  both together on purpose, then test once.
- SteamVR on the normal branch (Steam > SteamVR > Properties > Betas > None).
- Index controller dongles on a USB extension/powered hub with a clear view
  of the play area, not behind the PC.
- Base stations: without an Index headset SteamVR can't sleep/wake them;
  leave them on, or add a Bluetooth base-station power tool by name to
  $CompanionAppNames (see SETTINGS).
- PCs with two GPUs: Windows Settings > Display > Graphics: VIVE Hub,
  vrserver.exe, vrcompositor.exe -> High performance.


TROUBLESHOOTING
---------------
- Start with the blue "Something's wrong?" button.
- Logs: %LOCALAPPDATA%\StartVR\logs  (start-vr-*.log, watchdog-*.log, update-*.log, setup-*.log)
- When you press Fix, Start VR changes only:
    Steam\config\steamvr.vrsettings - only these keys: activateMultipleDrivers,
      enableSafeMode, blocked_by_safe_mode, the lighthouse / Space Calibrator /
      VIVE driver "enable" switch, and a forcedDriver that forces another headset
    HKLM\SOFTWARE\Khronos\OpenXR\1 ActiveRuntime (admin prompt, only when needed)
    USB selective suspend in the current power plan
    HKCU\Software\OpenVR-SpaceCalibrator (only when restoring a lost calibration)
- To undo a SteamVR settings change by hand: close SteamVR, copy a file from
  %LOCALAPPDATA%\StartVR\settings-backups (or the .startvr-original) over
  Steam\config\steamvr.vrsettings.


SETTINGS (optional)
-------------------
Defaults work everywhere. For a PC that needs something different, create
StartVR.local.ps1 next to Start-VR.ps1 (in %LOCALAPPDATA%\StartVR), e.g.:
    $ViveHubExe = 'D:\Apps\VIVE Hub\VIVE Hub.exe'
    $CompanionAppNames = @('VRCFaceTracking', 'Some Other App')
    $HubWaitSeconds = 25        # slow PC / headset takes longer
    $AutoUpdate = $false        # never update automatically
See the top of Start-VR.ps1 for all options.


CHANGING THE KIT (people or Claude)
-----------------------------------
Read CLAUDE.md first (how it works, safety rules, known unknowns), then run
the safe self-tests after any change (from the kit folder in PowerShell):
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-StartVR.ps1
To send the change to every PC: bump the version, then publish it with
    tools\Publish-Update.ps1   (see the top of that file and CLAUDE.md).
Each PC installs it by itself the next time Start VR runs.
