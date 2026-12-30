# Changelog

All notable changes to Mystral are documented here.

The format is loosely based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

## [1.1.11] — 2026-12-30

### Fixed
- **Mystral no longer writes to disk while it runs.** The app and its helper exchanged small files every 2 seconds. Each one costs a whole 16 KB page, so the app alone wrote about 2.6 GB per day (macOS filed a disk-writes report after 20 hours), and the helper rewrote its readings all day even with the app closed. They now talk over a local socket, in memory. Measured on an M3 Pro (macOS 27): from 1.5 MB in 50 seconds to 0 bytes, with the window open or closed.
- **The fans follow the curve sooner after launch, wake or a helper restart.** After the fans were on automatic, an M3 Pro refuses manual control for 5 to 14 seconds, and Mystral did not notice: only the periodic re-assert tried again, every 10 seconds at the 2-second polling interval and less often at 5 or 10 seconds. With **Aggressively re-assert manual control** off, nothing tried again. Mystral now checks the mode the fans report and tries again about every 4 seconds, for about a minute.
- If the SMC stops answering, the helper gives the fans back to macOS. Before, it sent empty readings and the fans stayed at their last speed.
- Between the sleep notification and the actual sleep, the app could take the fans again. The helper now ignores fan commands until the Mac is awake.
- Mystral asks for the administrator password once at a time. If the prompt stayed open for more than a minute, it could ask again on top of it.
- While the helper cannot be reached, the log gets one error per outage instead of one every 2 seconds.

### Changed
- **The helper reads the sensors only when the app asks.** At a polling interval of 5 or 10 seconds it no longer reads every 2 seconds, and with the app closed it does nothing. It also skips SMC keys that hold no temperature.
- **The fans go back to macOS as soon as the app quits or crashes**, instead of up to 10 seconds later. If the app hangs it takes 8 to 10 seconds, as before.
- The files in `~/Library/Application Support/Mystral/ipc` are deleted once the new helper runs. Profiles and settings stay as they are.

### What was verified
- **M3 Pro (macOS 27):** upgrade from 1.1.10, fan control, disk writes of the app, and the fans going back to macOS with the app stopped and killed. The helper runs as root, so its writes were measured in a test that runs the same code, not on the installed process. Sleep and wake: the fans went back to macOS before the sleep, stayed there through several background wakes, and followed the curve again 10 seconds after the lid was opened.
- No other Mac was tested. The change does not depend on the chip.

## [1.1.10] — 2026-12-26

### Fixed
- **Curve editor: the control-point table headers now line up with their input fields.** The table stretched across the remaining width with its **Temp (°C)** and **Fan (%)** headers at the far left while the input rows and **Add Point** button were centered. Both now share the same leading alignment and column widths, and the table stays compact next to the chart in both custom and preset profiles ([#9](https://github.com/fexxdev/Mystral/issues/9), thanks @Boxer-egg).

## [1.1.9] — 2026-11-20

Fixes for M4 Pro and M4 Max, found and verified with @huangyixin447 on an M4 Pro (`Mac16,11`, macOS 15.7.7) over three test builds ([#8](https://github.com/fexxdev/Mystral/issues/8)).

### Fixed
- **M4 Pro and M4 Max: the CPU sensor count no longer jumps between ticks.** These chips publish two banks of performance-cluster keys. Under light load only one is live and they take turns; when the cores idle both switch off for a second or two, and a bank that is off reads exactly 40.0 °C or a few degrees around zero. In 1.1.8 the CPU went from 61 sensors to 10 and back, and the average and maximum jumped with it. A key that just switched off now stays listed at its last reading for about 10 seconds, dimmed in the Dashboard grid, and only as many keys are shown as were live at once in that time.
- **The fan curve no longer dips when the cores switch off for a moment.** `TCMz` is the maximum over the keys that are live at that instant, so it fell by 15–20 °C for a tick and came straight back. The default curve temperature is now the highest of `TCMz` and the CPU cluster sensors, and while the hottest point is a reading from a key that just switched off, the curve keeps its previous input instead of following the drop.
- **A reading from a key that switched off does not outlive its load.** It counts as current for about 4 seconds: after that it is out of the CPU maximum and average (Dashboard and menu bar), and the curve follows the live readings again, coming down through the smoothing without a step. An earlier test build held such readings for the full 10 seconds, which kept 113.8 °C on screen for ten seconds after a load had ended and raised the fans by 400–700 RPM after a single spike at idle.
- `Tpx…` and `Tex…` keys (M4) are per-die aggregates, half of them exact copies of a group's maximum. They are listed as CPU summary values and no longer counted in the CPU average or shown in the sensor grid.

### Added
- The SMC export (Settings → Diagnostics) now ends with a **CPU sensor trace**: one line per polling tick for the last 900 ticks (30 minutes at 2 s). Each line has how many CPU keys were live, parked at 40.0 °C or held, the hottest live key, `TCMz`, the live maxima of the `Tp…` and `Te…` keys, the hottest held reading, the CPU maximum and average as shown, the reading offered to the fan curve and whether it was held, what the curve was given, the fan target and speed, and CPU and GPU watts. The header states the polling interval, smoothing, minimum fan speed and the active curve. The export also states the Mystral and macOS versions and marks held sensors. The trace is kept in memory and written only when you export.
- README: a list of the Macs Mystral is verified on (M3 Pro, M4 Pro).

### What was verified
- **M4 Pro:** a 30-minute trace recorded on that Mac with the last test build (same code as this release) passes every check on all 900 ticks: the curve input never changes while paused, no pause lasts more than 4 seconds, the unpaused input is the hottest live reading, the shown maximum uses no stale reading, and the fan target equals the curve. The reporter also ran a 75-second full load stopped abruptly and a 3-minute steady load and posted the readings (a 4-second pause, then a smooth descent; no drop under steady load); the file for those two runs was overwritten, so they rest on the reporter's numbers.
- **M4 Max:** not tested. iSMC's M4 Max recording shows the same two banks of 45 keys.
- **M3 Pro (macOS 27):** nothing is held or paused; behaviour is unchanged.

## [1.1.8] — 2026-11-16

### Added
- Simplified Chinese (zh-Hans) localization across all menus, views, alerts, settings, and sensor categories (thanks @huangyixin447).
- **Language** picker in Settings → General: System, English, Italiano or 简体中文. It sets Mystral's own language (the same setting as System Settings → Language & Region → Applications) and offers to restart, reopening on Settings.

### Fixed

#### Power (macOS 27)
- CPU power no longer spikes to impossible values such as 1,900 W on macOS 27 (#4). On macOS 27 the CPU energy counter Mystral reads stops moving for long stretches and then delivers all the missed energy in one sample. That energy is now averaged over the whole time the counter stood still. A reading that is negative, above 500 W, or far above the Mac's total power is dropped.
- On macOS 27, CPU and GPU power are read from the AppleCLPC energy counters, which keep counting where the old source freezes. This covers the 17 Apple Silicon drivers known for macOS 27 (table ported from [macmon](https://github.com/vladkens/macmon), MIT). Other macOS versions and unknown chips keep the old source.
- While a CPU energy counter stands still, CPU power is shown as unavailable after 6 seconds instead of a false 0 W.
- A power reading is taken over at least half the polling interval, measured on a clock that keeps running during sleep, and the measurement restarts after the Mac wakes from sleep (not when only a display wakes). A total system power reading above 1,500 W is ignored.
- The power chart keeps a missed reading as a gap, so the CPU, GPU and Total lines stay lined up in time.
- Power below 10 W is shown with one decimal (for example CPU 1.4 W, GPU 0.1 W) in the menu bar, the dropdown and the Dashboard. Rounding to whole watts showed real idle readings as 0 W or 1 W.
- CPU and GPU power on Ultra chips add up the per-die counters once, whether or not the chip also publishes a total.

#### Fan control
- With the polling interval set to 10 seconds, the fans ran on macOS automatic control most of the time. The helper gives the fans back when it hears nothing from the app for 8 seconds, and the app only signalled once per polling tick. It now signals every 3 seconds whenever the polling interval is longer than that.
- The default fan-curve temperature is the hottest point of the CPU on every chip. M5 and M6 do not publish the `TCMz` key the default relied on, so their curves followed the average of the CPU sensors and reacted later than on older chips. The curve editor and Dashboard now say "CPU hottest sensor" instead of "CPU Average", which the default never was.
- **Settings → Chip Detection → Fan control** now shows **Working** only while the fans are actually in forced mode under Mystral. It used to show **Working** for any fan with a speed range.
- Removed the firmware-lock warning for M3/M4 Pro and Max MacBook Pros. Its model list used identifiers no Mac has (`MacBookPro20,x`, `MacBookPro21,x`), so it never appeared, and manual fan control does work on an M3 Pro (`Mac15,6`) running macOS 27.

#### Sensors and chips (M1 to M6)
- Sensor names and categories were wrong on most chips. The catalog named keys like `Tp0C` "CPU E-Core 4" on every Mac and filed every `Ts*` key as SSD. Keys are now grouped by what they measure (CPU, GPU, SoC, memory, SSD, battery, airflow, board, power delivery), with rules for each chip generation from M1 to M6 and the A18 Pro. The rules were checked against Stats, macmon, mactop and iSMC, against CPU-only, E-core-only and GPU-only load tests on an M3 Pro, and against the load recordings iSMC publishes for twelve Macs (M1 Ultra, M3, M3 Pro, M3 Max, M4, M4 Pro, M4 Max, M5, M5 Pro, M5 Max, M6): a group counts as CPU or GPU only if it warms under that load, and as SSD, battery or board only if it does not. No key is named after a specific core any more, since no tool can tie these keys to one core.
- Chip-specific fixes that came out of those recordings: on M5 Pro and M5 Max the 40 `Tm` keys are CPU sensors, not memory; on M5 and M6 the `Ta0x` keys follow the CPU and are not airflow; on M1 the `TpD` keys are power-delivery sensors that were counted as CPU; `Ts` keys follow CPU and GPU load on every chip and are SoC sensors, with only `Ts…P` belonging to the SSD.
- **Settings → Chip Detection** shows the real CPU and GPU core counts, with the core types the chip has: for example 11 (5 Performance + 6 Efficiency) on an M3 Pro, Super + Efficiency on M5, Super + Performance on M5 Pro/Max and three types on M6. It used to show the number of SMC temperature sensors, for example 48 CPU and 18 GPU "cores" on an M3 Pro (thanks @huangyixin447 for the approach).
- The CPU average covers every CPU cluster the chip has, and ignores the parked 40.0 °C bank that M4 Pro/Max report. The app names sensors from its own catalog, so new names apply without reinstalling the fan helper.
- Only SMC keys that hold a temperature value are read as sensors. Integer and flag keys starting with "T" could show up as temperatures when their value happened to fall between 10 and 130.
- The temperature charts no longer dip toward 0 °C. Readings outside 10–130 °C, such as unpopulated SMC rails at 1–3 °C, are ignored. A sensor that drops out for a few ticks keeps its history, and sensors with histories of different lengths are now lined up on their newest sample. They used to be lined up on their oldest, which put recent readings at the wrong time on the dashboard chart and in the menu bar mini graph.
- The Dashboard grids and temperature cards say **sensors** instead of **cores**, since each square is an SMC sensor, not a core. The grids are open by default and remember whether you closed them.

#### Languages
- Settings captions, profile trigger labels, preset profile names, the update and export status lines, chart legends and a few counters were shown in English in every language; they now go through the string catalog.
- Italian: restored the parts of several Settings and Profiles explanations that were cut short.

## [1.1.7] — 2026-11-11

### Security
- Automatic updates now require an Ed25519 signature made with the Mystral release key, published as `Mystral-x.x.x.dmg.sig` next to the DMG. Access to the GitHub repository alone can no longer push an update that installs itself. Releases without a valid signature only open the release page.
- The downloaded app must carry exactly the version the signature covers.
- The helper install and the updater make `/Applications/Mystral.app` root-owned, so other programs running as your user cannot replace the binary the root helper is copied from. Updating Mystral therefore asks for your administrator password.
- The app is built with the hardened runtime.
- Administrator commands are escaped for both the shell and AppleScript in one shared place.
- CI runs with a read-only token and a pinned checkout action.

## [1.1.6] — 2026-11-11

### Security
- The root helper no longer has launchd write its stdout/stderr into the user-owned IPC directory. Existing installs are detected as stale and reinstalled once (one administrator prompt), and the old log files are then removed.
- The helper now reads, writes and deletes IPC files only through directory descriptors whose ownership and mode it has checked, with `O_NOFOLLOW`. Swapping the IPC or `commands` directory, or a file in them, for a symlink can no longer redirect root writes or deletions.
- Command files larger than 4 KB are ignored.

### Fixed
- The helper logged two stderr lines for every fan command and never rotated them, which grew the log file without bound. Successful commands are no longer logged; failures and rejections go to the unified log (`log show --predicate 'subsystem == "com.fexxdev.Mystral"'`).

## [1.1.5] — 2026-08-27

### Fixed
- Prevented a crash after wake when thermal or workspace notifications arrive off the main actor.
- Wake callbacks now reapply fan control on the main actor.

### Added
- Regression tests for thermal and screen-wake notifications delivered from a background queue.

## ⚠️ [1.1.4] — 2026-08-11 — MANUAL REINSTALL REQUIRED

> **IMPORTANT: Mystral 1.1.4 must be installed manually.** Download `Mystral-1.1.4.dmg`, replace `Mystral.app` in `/Applications`, and launch it. Do not use the in-app updater for this first installation. This bootstrap step is required for users coming from the affected 1.1.1 build.

### Fixed
- Restored strict update validation for trusted Mystral GitHub release DMGs.
- The updater now checks the bundle identifier, `APPL` package type, newer version, and strict ad-hoc or Developer ID code signatures before replacing the app.
- DMG mounting, signature checks, and app replacement remain asynchronous and have cleanup and timeout handling.

## [1.1.3] — 2026-08-11

### Fixed
- Release apps now declare the required `APPL` bundle type, so the built-in updater accepts their metadata.
- The updater accepts strict ad-hoc signatures from the repository build script and strict Developer ID signatures.
- DMG mounting, signature checks, and app replacement no longer block the main UI. Mounting and cleanup now have timeouts.
- Update downloads and temporary mount points are cleaned up after success or failure.

## [1.1.2] — 2026-08-11

### Added
- Private per-user IPC between the app and the privileged SMC helper.
- Automatic helper recovery after heartbeat loss, SMC errors, sleep, or termination.
- CI checks for project generation, Debug and Release builds, tests, coverage, plist and JSON validity, and shell syntax.

### Fixed
- The helper installer now uses valid macOS tool paths and verifies the live `launchd` job after installation.
- Helper installation now accepts standard user-owned apps copied into `/Applications` and runs a root-owned helper tool.
- The updater accepts only trusted GitHub DMGs with valid metadata and Developer ID signatures.
- Settings and profiles now reset and write transactionally. Sensor and history fallbacks are deterministic.
- The main sidebar and Profiles layout no longer reflow when navigating between sections.
- The sidebar toggle stays in one position and appears only once.

### Improved
- The main sidebar uses a fixed 200-point column. The Profiles sidebar uses a fixed 260-point column.
- The main window enforces a 1200-by-640-point minimum size for the Profiles editor.

## [1.1.1] — 2026-06-09

### Fixed
- Fans no longer keep spinning at the last forced speed while the Mac sleeps. On system sleep the helper hands fan control back to macOS automatic mode; your curve takes over again on wake ([#2](https://github.com/fexxdev/Mystral/issues/2)).

## [1.1.0] — 2026-06-01

### Added
- **Power monitoring**, with no extra permissions. Total system watts come from the SMC (`PSTR`), CPU and GPU watts from the IOReport energy model.
- Menu bar display modes **Icon + Power** and **Power Only**.
- Total, CPU and GPU watts in the live dropdown.
- A Dashboard **Power** section: total watts with a stacked CPU / GPU / Other bar, and a **Power — Last 5 Minutes** chart.

## [1.0.15] — 2026-05-29

### Fixed
- The SMC helper is now installed as a launchd **LaunchDaemon** with `KeepAlive`. macOS no longer reaps it every 20–40 minutes, it survives reboots, and the administrator password is asked only at first install. Manual restarts and helper reloads after an update no longer prompt.

## [1.0.14] — 2026-05-25

### Fixed
- Helper restarts could get stuck because the health check and the restart logic used different staleness thresholds (60 s and 120 s).

### Added
- After three failed restarts, the app retries every 12 hours instead of giving up.
- A **Restart Helper** button in the Dashboard banner.

## [1.0.13] — 2026-05-20

### Fixed
- The SMC helper crashed on macOS Tahoe before reaching Swift code, because the LLVM profiling runtime tried to write to `/`.
- The Sensors empty state used an SF Symbol that doesn't exist.

### Improved
- Dashboard, Sensors and Fans share the same empty-state style.

## [1.0.12] — 2026-05-19

### Added
- **In-app updater**: Settings → Updates downloads the new DMG with a progress bar, installs it and relaunches. It validates the version, rolls back if the install fails, and removes the quarantine attribute.

## [1.0.11] — 2026-05-19

### Fixed
- Unneeded administrator prompts during sleep and wake: the helper is no longer killed while its data file is briefly stale, as long as its process is alive. It also ignores `SIGHUP`.

## [1.0.10] — 2026-05-17

### Fixed
- Chip detection reads the chip name from `machdep.cpu.brand_string` instead of guessing from sensor counts, so every Apple Silicon chip is named correctly.
- CPU core sensors are counted by prefix, so new sensor keys are included.

### Improved
- The SMC export includes the `hw.model` identifier and the chip name.

## [1.0.9] — 2026-05-16

### Fixed
- **Helper killed by macOS power management**: the root SMC helper had no activity assertion, so macOS throttled/suspended its timer during display sleep (~10 min idle). This caused the data file to go stale, triggering a helper restart and repeated admin password prompts. The helper now holds a `latencyCritical` activity assertion and uses a tight timer leeway.
- **Spurious restart after wake**: waking from sleep always left the data file momentarily stale, racing against the staleness check. Added a 15-second grace period after wake in both the proxy service and the fan controller to let the helper resume before declaring it dead.
- **Infinite password prompt loop**: if the user cancelled the admin dialog or the binary was missing, the app would re-prompt every 30 seconds indefinitely. Now capped at 3 attempts before giving up.
- **Helper launch not verified**: the app trusted `NSAppleScript` success without confirming the process started. Now polls for PID file (up to 3s) after launch.
- **Stale SMC caches after wake**: IOKit key info cache was never invalidated after system sleep, risking stale reads. Added `notifyWake()` for both proxy and direct SMC modes.
- **Power source changes missed during dialogs**: `IOPSNotification` run loop source was on `.defaultMode` — now `.commonModes` so profile auto-switching reacts even during modal interactions.

### Improved
- Better observability in the helper: consecutive SMC read errors are counted and logged, with a recovery message when normal operation resumes.

## [1.0.7] — 2026-05-06

### Fixed
- The helper validates every command (fan index, percentage, mode) and rejects out-of-range values.
- Curve points are clamped to 0–120 °C and 0–100 %, empty profile names become "Untitled Profile", and curve interpolation handles overlapping points.
- The app stops queuing fan commands while the helper is down.
- A memory leak in the power-source callback of the auto-switcher.
- Stuck-fan alerts trigger below 100 RPM instead of only at 0.
- **Reset All Settings** now resets every setting.

### Improved
- SMC key info is cached, and redundant helper file reads are skipped.
- The manual fan slider is debounced, and the menu bar follows the configured polling interval.
- Release builds use whole-module optimisation.

## [1.0.6] — 2026-05-06

### Fixed
- **Helper crash on Debug builds**: the root helper's working directory was `/` (read-only on modern macOS), causing LLVM profiling to abort the process with `Failed to write file "default.profraw": Read-only file system`. Helper now sends profiling output to `/dev/null` and does not depend on its working directory.
- **Stale data after helper death**: when the SMC helper process died, the app silently showed frozen temperatures and queued fan commands that were never executed. `SMCProxyService` now detects missing or stale data files (>10 s) and throws `helperNotResponding`.
- **No automatic recovery**: added helper health monitoring with auto-restart after 3 consecutive failures (30 s cooldown). Orphaned command files are purged before restarting.

### Added
- **Helper status banner**: the Dashboard now shows a red warning when the SMC helper is unresponsive, so the user knows fan control is inactive instead of seeing frozen readings.

## [1.0.5] — 2026-05-06

### Added
- The menu bar dropdown shows CPU/GPU temperatures and every fan's RPM, and keeps updating while it is open. Left and right click both open it; **Open Mystral** opens the window.
- Mystral shows a Dock icon only while its window is open.
- Structured logging under the `com.fexxdev.Mystral` subsystem.

### Fixed
- Alert, auto-switch and update settings were not saved.
- Menu bar display mode changes did not apply.
- Timers stopped while the menu bar dropdown was open.
- Outdated helpers are detected by version and replaced.

## [1.0.2] — 2026-04-30

### Added
- **Update checker**: Settings → Updates shows current version, last-check time, and a "Check Now" button. Auto-check runs once per launch (and at most once per 24h) when enabled. New versions trigger a "Download Update" button that opens the GitHub release page.
- **Minimum fan speed** floor in Settings → Fan Behavior. Fans never drop below this %, regardless of curve — useful for keeping fans always spinning in summer.
- **Aggressive override** toggle (default on). Re-asserts forced fan mode and re-writes target speeds every tick to fight SMC firmware reverting your settings.
- **Firmware-lock warning** in Settings for M3/M4 Pro/Max MacBook Pro models where Apple firmware-locks manual fan control on macOS Sequoia+ (no third-party app can bypass this).
- **Sortable sensor columns**: click a column header in the Sensors view to sort by Key, Name, or Temperature.

### Changed
- Settings layout refactored for consistency: shared slider rows, locale-aware number formatting, firmware warning surfaced right below Chip Detection, and "Curve Behavior" renamed to "Fan Behavior".

### Fixed
- CI: unit-test runs no longer time out when the host app is launched under XCTest.

## [1.0.1] — 2026-04-30

### Added
- Menu bar display modes for **Temperature Only** and **RPM Only** (no icon).
- Configurable **temperature source** for the menu bar: CPU average, CPU max, GPU average, GPU max, or hottest sensor.

### Changed
- Menu bar icon now renders as a template image with explicit symbol configuration so it stays sharp on non-Retina external displays.

## [1.0.0] — 2026-04-30

Initial public release.

### Added
- Apple Silicon SMC fan control via Ftst unlock; manual % override, auto curves.
- Per-fan custom curves with fallback to a shared curve.
- Profiles with auto-switching triggers (power source, thermal state, frontmost app).
- 5-minute rolling sensor history chart (CPU max/avg, GPU max).
- Menu bar mini-graph + multiple display modes.
- High-temperature and fan-stuck notifications via `UNUserNotificationCenter`.
- 30-second built-in stress test with fan-response verification.
- EMA smoothing and deadband for curve output.
- SMC diagnostic export for unsupported chips.
- Custom app icon and ad-hoc-signed DMG installer.
