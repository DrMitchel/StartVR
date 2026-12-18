# Start VR - handover for Claude sessions

Read this before changing anything. `README.txt` is the end-user guide;
this file is for whoever (human or Claude) edits the kit.

## What this is
A one-click, self-healing launcher (Windows PowerShell 5.1 + small .exe launchers, no .bat files)
for this exact VR setup:

- **HTC VIVE Focus Vision** in **DisplayPort mode**, bridged to SteamVR by
  **VIVE Hub** (VIVE Hub provides the SteamVR headset driver).
- **Valve Index controllers + base stations** (SteamVR `lighthouse` driver).
- **OpenVR Space Calibrator** (Steam version = hyblocker's fork, Steam app
  id 3368750, folder `steamapps\common\01spacecalibrator`) to align the
  headset's inside-out tracking with lighthouse tracking.
- Optional companion apps, e.g. **VRCFaceTracking**.

The user's goal: an Index-like "just works" experience on **any PC with this
setup**, with no re-setup and no recalibration after crashes or restarts.

## Files
| File | Purpose |
|---|---|
| `Start-VR.ps1` | Everything. Modes: default (repair + launch + watchdog), `-Restart`, `-CheckOnly`, `-Install`, `-Uninstall`, `-Watch` (internal). |
| `launcher/Launcher.cs` | Source of the icons' .exe files. `-Install` compiles it **on each PC** (`Build-Launchers`, CodeDom, so no downloaded .exe and no SmartScreen warning) and copies it as `Start VR.exe`, `Restart VR.exe`, `Check VR Setup.exe`, `Debug VR.exe`, `Update Start VR.exe`, `Uninstall Start VR.exe` (`$script:LauncherNames`). The exe's own file name picks the script + switch; extra args are passed on. If the build fails the shortcuts point at powershell.exe directly. |
| `tools/Setup.cs` | `StartVR-Setup.exe` (built by the publisher with the release zip embedded as resource `kit.zip`): extracts to %TEMP%, runs `Start-VR.ps1 -Install -NoUpdate` hidden, shows one MessageBox (problems = the `[!!]` lines), saves `logs\setup-*.log`. `/quiet /installdir /shortcutdir` for tests. |
| `Debug-VR.ps1` | Read-only live tracking diagnostics (see "Debug VR" below). `-Simulate`, `-NoBrowser`, `-DurationSeconds`, `-Port`. |
| `debug/TrackingProbe.cs` | C# (compiled at runtime by `Add-Type`): OpenVR binding, sampler, glitch analyzer, simulator, 127.0.0.1 web server. **Must stay C# 5** (PS 5.1 compiler). |
| `debug/debug-view.html` | The live page (self-contained, no CDN; polls `/state`). |
| `Update-StartVR.ps1` | Signed self-update (`-CheckOnly`, `-Rollback`, `-Auto` = used by Start VR, exit 10 = updated). |
| `update-source.txt` | First non-# line = where updates come from (URL base or folder/UNC). |
| `update-key.xml` | Publisher's RSA **public** key. No key = updates refused. |
| `tools/Publish-Update.ps1` | Publisher only: `-InitKey`, `-SetSource`, `-Output` (build + sign), `-GitHubRepo`. Not installed. |
| `README.txt` | End-user guide (install, daily use, Debug VR, updates, tracking advice, safety, uninstall). |
| `tests/Test-StartVR.ps1` | Safe self-tests. Run after **every** change. |
| `CHANGELOG.md` | Bump `$StartVRVersion` in `Start-VR.ps1` and add an entry for every change. |
| `CLAUDE.md` | This file. |

`$script:KitFiles` in `Start-VR.ps1` lists what `-Install` copies to
`%LOCALAPPDATA%\StartVR` and what `-Uninstall` removes. If you add a
runtime file, add it there (sub-folder paths like `debug\x` work). `tests/`,
`tools/`, `CLAUDE.md` and `CHANGELOG.md` are dev files and are deliberately not installed.
**No .exe files in the kit or the update zip** (the updater only accepts text files, and
older updaters in the field would refuse them): launchers are built on each PC.
`-Install` also removes our old v1.0/1.1 `.bat` files (`$script:OldKitFiles`, exact names only)
and registers `HKCU\...\Uninstall\StartVR` (Settings > Apps); a non-default `-InstallDir`
(tests) gets its own `StartVR-<hash>` key so tests never touch the real entry.
`Debug-VR.ps1` and `Update-StartVR.ps1` reuse Start-VR.ps1's functions by dot-sourcing it
with `-LoadOnly` (returns before main). Careful: dot-sourcing re-binds Start-VR.ps1's
parameters in the caller's scope (Update-StartVR saves/restores its own `-CheckOnly`).

## How it works (default mode)
1. `Resolve-Setup` auto-detects Steam (registry), every Steam library
   (`libraryfolders.vdf`), SteamVR, VIVE Hub, Space Calibrator (driver via
   SteamVR `drivers\` + `%LOCALAPPDATA%\openvr\openvrpaths.vrpath`
   `external_drivers`; app via `Find-App`), and companion apps.
   `Find-App` searches Start Menu .lnk -> Store/MSIX (`Get-AppxPackage`) ->
   Program Files -> Steam libraries.
2. `Protect-Calibration`: Space Calibrator stores its profile in
   **`HKCU\Software\OpenVR-SpaceCalibrator`** (found from strings in its
   exe: "Saving profile to registry"). Backed up with `reg export` to
   `%LOCALAPPDATA%\StartVR\calibration-backups`; restored with `reg import`
   only if the key is missing/empty.
3. `Repair-SteamVRSettings` edits `Steam\config\steamvr.vrsettings`.
   Root cause of "tracking must be redone after every crash": after a crash
   SteamVR enters Safe Mode and sets `blocked_by_safe_mode` on add-on
   drivers, including Space Calibrator's, so the saved calibration isn't applied.
4. `Repair-OpenXR` (HKLM, elevated only when needed), `Repair-UsbSuspend` (powercfg).
5. `Start-HubAndSteamVR`: start VIVE Hub if needed, wait `$HubWaitSeconds`,
   then `steam://rungameid/250820` (SteamVR).
6. `Start-Watchdog` spawns a hidden `powershell -File Start-VR.ps1 -Watch`
   (single instance via mutex `Local\StartVR-Watchdog`). `Invoke-Watchdog`
   starts companions once `vrserver` is up, restarts crashed companions,
   restarts VIVE Hub if it disappears (without touching SteamVR), backs up
   the calibration every 5 minutes, and on a SteamVR **crash** runs
   stop -> repair -> restore calibration -> relaunch. It exits when
   SteamVR closes normally.

## Debug VR (tracking diagnostics)
- **Keep the default UI simple.** The person using it gets overwhelmed easily
  (user's request). The page opens on a simple view: one plain-language status
  (top finding via the `key` field -> `FRIENDLY` texts in debug-view.html), device
  chips (good / jumpy / lost / charge me), a top-down picture, and three big
  buttons (It just glitched! / Check for reflections wizard / Finish -> `/finish`
  stops Debug-VR). Everything technical lives under "Show details (for helpers)".
  The console only prints real problems unless `-Detailed`. New features go in
  the details view unless they are as simple as the existing buttons.
- `Debug-VR.ps1`: read-only software check, then loads `debug/TrackingProbe.cs`,
  starts `StartVRDebug.Probe`, opens `http://127.0.0.1:48765/`, prints a status
  line every 5 s, auto-saves the report every 60 s, and on Q writes
  `%LOCALAPPDATA%\StartVR\debug-reports\debug-report-<time>.json` + a `.txt` summary
  (last 30 kept). Refuses live mode if `vrserver` isn't running.
- **OpenVR binding**: no Valve headers/DLLs are shipped. It `LoadLibrary`s
  SteamVR's own `bin\win64\openvr_api.dll`, calls `VR_InitInternal2(&err,
  VRApplication_Background=3)` (Background = never starts SteamVR; error 121 if
  it isn't running) and `VR_GetGenericInterface("FnTable:IVRSystem_026")`.
  Function-table slots (0-based, from Valve's openvr.h for SteamVR 2.18.4):
  GetDeviceToAbsoluteTrackingPose 12, GetTrackedDeviceActivityLevel 16,
  GetControllerRoleForTrackedDeviceIndex 19, GetTrackedDeviceClass 20,
  IsTrackedDeviceConnected 21, Get{Bool,Float,Int32}TrackedDeviceProperty 22-24,
  GetStringTrackedDeviceProperty 28. `TrackedDevicePose_t` = 80 bytes (3x4 matrix,
  velocity, angular velocity, eTrackingResult @72, bPoseIsValid @76,
  bDeviceIsConnected @77). Universe = Standing (what the user sees, i.e. after
  Space Calibrator's offsets). A sanity check (device classes 0..5, printable
  tracking-system name) aborts if the layout looks wrong. If Valve bumps
  IVRSystem past 026 the old version keeps being served; if 026 is ever
  dropped, init fails with "InterfaceNotFound" - update the slots from openvr.h.
- **Analyzer** (`StartVRDebug.Analyzer`, ~250 Hz): per device, a *jump* is the
  position deviating > 2.5 cm from the velocity prediction (base stations:
  any move > 1 cm); *spike* = speed above a physical limit; *lost* =
  connected but not Running_OK; *freeze* = identical pose bytes for > 0.3 s
  (radio). Jumps within 80 ms are grouped and classified: headset + all
  lighthouse devices with the same delta = `playspace`; >= 80% of lighthouse
  devices (or a base station) with the same delta = `calibration`; headset
  alone = `headset`; one lighthouse device = `optical`. Several lighthouse
  devices lost together = `all_lost`, otherwise `occlusion`. Jitter = RMS of
  position over 0.75 s while still. Thresholds are fields on `Analyzer`.
- Guided tests (`/test?name=still|walk|ir:<sec>`) accumulate per-device stats
  and produce a verdict. `/mark` = user saw a glitch (links events within 2 s).
- `Simulator` = 8 fake devices with random injected faults of every kind;
  used by `-Simulate` and the tests.
- HTTP endpoints: `/`, `/state`, `/software`, `/report`, `/save`, `/finish`, `/mark`,
  `/reset`, `/test`, `/stoptest`. TcpListener on `IPAddress.Loopback` only.

## Updates (publisher -> every PC)
- Release = `latest.json` + `StartVR-vX.Y.Z.zip` at the update source, plus `StartVR-Setup.exe`
  (for new PCs only; updates never use it).
  `latest.json`: product, version, file, sha256, size, notes, published,
  signature = base64 RSA-SHA256 (PKCS#1 v1.5) over the lower-cased text
  `"StartVR-update\n<version>\n<file>\n<sha256>"` (same function in both scripts).
- Client (`Update-StartVR.ps1`): reads source (URL via Invoke-WebRequest TLS1.2,
  or folder), verifies signature with `update-key.xml`, newer version only,
  refuses while SteamVR runs, downloads, checks SHA-256, unpacks with entry
  checks (only `StartVR/...`, no `..`, allowed extensions, <5 MB each), checks the
  inner `$StartVRVersion` matches and every .ps1 parses, backs up current kit
  files to `update-backups\v<ver>_<time>` (3 kept), runs the NEW
  `Start-VR.ps1 -Install -NoUpdate`, verifies the installed Start-VR.ps1 hash,
  restores the backup on any failure. Log: `logs\update-<date>.log`.
- `Start-VR.ps1` default mode runs `Update-StartVR.ps1 -Auto` (hidden, 2 min
  max) only when running from the install folder, SteamVR closed, `$AutoUpdate`;
  exit 10 -> re-runs the new installed Start-VR.ps1 with `-NoUpdate`.
- Publisher flow: `tools\Publish-Update.ps1 -InitKey` (once; private key in
  `Documents\StartVR-publisher\startvr-update-private.xml`, NEVER in the kit or
  a repo), `-SetSource <url|folder>` (once), then every release: bump version +
  CHANGELOG, `-Output <dir> [-GitHubRepo owner/repo] -Notes "..."` (runs the
  tests, checks ASCII/CRLF, checks the kit's public key matches). For GitHub
  the source is `https://github.com/OWNER/REPO/releases/latest/download`.
- Losing the private key = PCs can't be updated until they get a zip with the
  new `update-key.xml` (`-InitKey -ForceNewKey`).
## SAFETY RULES - do not weaken these
The user explicitly asked that the kit never be destructive. Every change must keep:
1. **Never delete user data.** It only removes its own files: old logs/backups matching its own
   name patterns, and its own scripts/shortcuts on uninstall.
2. **Never close VIVE Hub** (it may be flashing headset firmware). `Stop-VR` must not include it.
3. **Only close processes identified by full path** (`Get-AppProcesses`,
   `Get-SteamVRProcesses`), never by name alone. Polite `CloseMainWindow` first, kill after 5 s.
4. **steamvr.vrsettings**: write only while SteamVR is closed; keep
   `.startvr-original` forever plus 10 rolling backups; write to temp,
   verify round-trip, then `[IO.File]::Replace`; leave unreadable/corrupt files untouched.
5. **Touch only the listed keys** (see the header of `Start-VR.ps1`), and
   don't override deliberate-looking choices: an unknown `forcedDriver` is left
   alone, and nothing is re-enabled when there are several VIVE drivers.
6. **Record originals** (`original-settings.json`) before system-level
   changes; `-Uninstall` reverts them only if the current value is still the one we set.
7. **Calibration restores** may only contain the Space Calibrator key (`Test-CalibrationFile`).
8. **Cap automatic actions** (3 SteamVR restarts / 15 min, 2 per companion per session).
9. **`-CheckOnly` must change nothing** (no files, no logs, no registry).
10. **The watchdog must never treat a normal SteamVR quit as a crash.**
11. **Debug VR is read-only**: Background OpenVR app only (never Scene/Overlay, never starts
    SteamVR, never calls setters), server on 127.0.0.1 only, writes only its reports.
12. **Never install an unsigned or unverified update**, never weaken the zip entry checks, never
    update while SteamVR runs, always back up first and roll back on failure, never touch
    StartVR.local.ps1. Never put the private key in the kit, a zip or a repository.

## Testing
```
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-StartVR.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File Start-VR.ps1 -CheckOnly
```
- The self-tests (104 checks) are safe on any PC. Debug/updater tests use the simulator, a temp
  copy of the kit, temp keys and a temp folder as update source. They use a temp folder, a copy of the
  SteamVR settings and throwaway `HKCU\Software\StartVR-SelfTest*` keys,
  and never launch VR software. Install/uninstall tests are skipped if
  Steam/SteamVR aren't installed. Exit code = number of failures.
- `-CheckOnly` is read-only and safe anywhere.
- **Do NOT run the default mode, `-Restart`, `-Install` (without
  `-InstallDir`/`-ShortcutDir` pointing at temp folders) or `-Uninstall` on
  a dev machine.** Default mode launches SteamVR and changes the power plan
  and OpenXR runtime; install writes to the real Desktop.
- To test internal functions, load them without running main the way the
  test script does: parse the AST, dot-source the `FunctionDefinitionAst`s, set the
  script-scope variables they need, and stub `Get-VRServer`.

## PowerShell 5.1 gotchas (all hit during development)
- **Keep .ps1/.cs files pure ASCII.** PS 5.1 reads BOM-less files as ANSI, so em dashes etc. break parsing.
- Keep all text files CRLF (the publisher checks).
- Passing `$null` to a .NET `string` parameter sends `""`. Use `[NullString]::Value` (bug found in `[IO.File]::Replace`).
- `Get-Content -Raw` reads BOM-less UTF-8 as ANSI. Use `[IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)`.
- Write UTF-8 *without* BOM: `New-Object Text.UTF8Encoding $false`.
- `New-Item -Force` on an **existing registry key wipes it**. Always `if (-not (Test-Path k))` first.
- `Start-Process -ArgumentList @(...)` does not quote elements with spaces. Pass one pre-quoted string, or use `-EncodedCommand` (as `Invoke-Elevated` does).
- Native stderr redirection under `$ErrorActionPreference='Stop'` can throw. Native tools run via `cmd.exe /c "... >nul 2>&1"` and check `$LASTEXITCODE`.
- `ConvertFrom-Json` returns PSCustomObject; use `Add-Member -Force` / `.PSObject.Properties.Remove()`.
  `ConvertTo-Json` silently truncates beyond `-Depth` (writes type names). The script checks for that.
- `$HOME` is read-only; don't use it as a variable name.

## Unverified assumptions (no VR hardware on the dev machine)
Verify these on the real VR PC and update this list:
- **VIVE Hub**: exe name/location unknown. It's found by the name pattern
  `VIVE\s*Hub` (Start Menu first). If detection fails, set `$ViveHubExe` in
  `StartVR.local.ps1`.
- **VIVE Hub's SteamVR driver name** in steamvr.vrsettings is unknown and
  assumed to match `vive|htc|wave`. Check with `-CheckOnly` (it prints "SteamVR driver entries").
- **Crash detection**: assumes a crashed `vrserver` exits with a negative
  (NTSTATUS) code, leaves a dump matching `vr(server|compositor|...)` in
  `Steam\dumps`, or leaves `vrmonitor` running, and that a normal quit
  exits 0/1 with vrmonitor closing. Every exit is logged in
  `%LOCALAPPDATA%\StartVR\logs\watchdog-*.log`; tune from real logs.
- **Space Calibrator profile format** inside the registry key is unknown (probably JSON).
  The "auto-start continuous calibration" tip is a best-effort regex.
- VRCFaceTracking detection (Store/MSIX vs installer) is untested.
- `HubWaitSeconds` (15) and `CompanionStartDelaySeconds` (10) are guesses.
- **Debug VR live mode has only been tested against the simulator** (no headset on the dev PC).
  First real run: check device names/classes look right, that the headset is class 1, and
  tune `JumpCm` / `FreezeSec` if normal motion produces events. Lighthouse dongle count uses
  USB `VID_28DE&PID_2101` (Watchman); HTC tracker dongles may differ.
- OVR Advanced Settings' own settings are not read (file location/format unknown).

## Tracking advice given to the user (don't contradict without reason)
- Space Calibrator slip comes from the headset's own tracking origin moving.
  The real fix is a **VIVE Tracker 3.0 / Tundra Tracker mounted on the
  headset** plus Space Calibrator **Continuous Calibration** with auto-start.
- Turn off hand tracking and keep the VIVE controllers off; avoid recentering
  and redoing the room setup; keep lighting constant.

## Ideas not done yet
- Debug VR: record + replay sessions, per-room heatmap export, read Space Calibrator's
  continuous-calibration state, VR overlay version of the page.
- Detect "headset connected" properly (e.g. parse `Steam\logs\vrserver.txt`)
  instead of fixed waits.
- Base-station power management over PC Bluetooth.
- Optional start at Windows login.
- Sign StartVR-Setup.exe with a code-signing certificate (removes the SmartScreen warning).
