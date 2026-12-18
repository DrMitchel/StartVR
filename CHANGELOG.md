# Changelog

Bump `$StartVRVersion` in `Start-VR.ps1` with every change.

## 1.2.0 - 2026-12-18
- **No more .bat files.** New PCs get one file, `StartVR-Setup.exe` (built with every
  release, the kit embedded): double-click, one "Start VR is installed" message.
- The Start VR / Restart VR / Debug VR icons now open small .exe launchers that are
  compiled on each PC from `launcher\Launcher.cs` (no downloaded .exe, no SmartScreen
  warning). Also: Check VR Setup.exe, Update Start VR.exe, Uninstall Start VR.exe.
- Start VR appears in Settings > Apps and uninstalls from there.
- Updating from 1.1.0 removes the old .bat files and rebuilds the icons.
- Self-tests: 104 checks.

## 1.1.0 - 2026-12-18
- **Debug VR** (`Debug-VR.ps1`, `Debug VR.bat`, `debug\`): read-only live
  tracking view in the browser (top + side view, trails, per-device status,
  jitter, jumps, tracking losses, freezes, battery) that classifies every
  glitch: headset (inside-out) slip, Space Calibrator shift, playspace moved,
  single-device reflection/occlusion, wireless dropout, base stations lost.
  "Glitch NOW" marker, guided Still / Walk / Headset-IR tests, ranked findings
  with advice, read-only software check (VIVE Hub, Space Calibrator +
  calibration, SteamVR safe mode / drivers, OVR Advanced Settings, OVR
  Toolkit, VRCFaceTracking, USB suspend, lighthouse dongles), saved .txt +
  .json report. `-Simulate` for a demo with injected faults.
  Simple, calm default view (plain-language status + one tip, device chips,
  picture, 3 big buttons, step-by-step reflections check, Finish); all
  technical detail under "Show details (for helpers)".
  Reads poses via SteamVR's own openvr_api.dll as a Background app
  (IVRSystem_026), never starts SteamVR; server bound to 127.0.0.1.
- **Signed self-update** (`Update-StartVR.ps1`, `Update Start VR.bat`,
  `update-source.txt`, `update-key.xml`): Start VR checks for an update at
  each start (SteamVR closed, installed copy only), verifies the RSA
  signature + SHA-256, checks the zip contents, backs up, installs, rolls
  back on failure. `-CheckOnly`, `-Rollback`. `$AutoUpdate`, `$UpdateSource`.
- **Publisher tool** `tools\Publish-Update.ps1`: key generation (private key
  outside the kit), update source, runs tests, builds + signs the release,
  optional GitHub release.
- Installer copies files in sub-folders; adds a Debug VR shortcut.
- `-LoadOnly` / `-NoUpdate` internal switches.
- Tests: 93 checks (probe, glitch classification, local server, updater
  end-to-end incl. tamper, wrong key, path escape and rollback).
## 1.0.0 - 2026-11-15
First packaged release.
- One-click Start VR: repairs SteamVR (Safe Mode, blocked/disabled drivers,
  activateMultipleDrivers, stray forcedDriver), OpenXR runtime and USB
  selective suspend, then starts VIVE Hub -> SteamVR.
- Background watchdog: starts Space Calibrator + companion apps, restarts
  them if they crash, recovers SteamVR crashes automatically (capped),
  restarts VIVE Hub without touching SteamVR, stops on a normal quit.
- Space Calibrator calibration backup/restore (HKCU\Software\OpenVR-SpaceCalibrator).
- Restart VR, Check VR Setup, Install (Desktop + Start Menu shortcuts), Uninstall
  (reverts system changes it made, keeps user data).
- Auto-detects everything, so it works on any PC; per-PC overrides via StartVR.local.ps1.
- Safety hardening: never closes VIVE Hub, closes processes only by full
  path, atomic + verified settings writes with a permanent original backup,
  respects deliberate settings, validated calibration restores.
- tests/Test-StartVR.ps1 safe self-test suite; CLAUDE.md handover.
