# Mystral architecture

How Mystral works today. The dated documents in `docs/superpowers/` are the design specs and plans written before each feature; where they differ from this file, this file and the code are right.

## Overview

Mystral is one binary that runs as two processes.

| Process | Runs as | Started by | Does |
|---|---|---|---|
| **App** (`Mystral.app`) | the user | the user, or login items | UI, fan curves, power readings, alerts, updates |
| **Helper** (same binary with `--smc-helper`) | root | launchd (`com.fexxdev.Mystral.helper`) | reads sensors and fans from the SMC, writes fan speeds |

Writing fan speeds to the SMC needs root. Everything else runs as the user. The two processes talk over a Unix-domain socket. Nothing they exchange is written to disk.

```mermaid
flowchart LR
    subgraph User["User session"]
        App["Mystral.app"]
        IOR["IOReport<br/>CPU/GPU energy"]
    end
    subgraph Root["root · launchd daemon"]
        Helper["SMC helper"]
    end
    SMC[("Apple SMC")]
    App -- "commands, read requests" --> Helper
    Helper -- "readings" --> App
    Helper <--> SMC
    App --> IOR
    App -. "PSTR (read-only)" .-> SMC
```

Source layout:

| Path | Contents |
|---|---|
| `Mystral/main.swift` | Entry point: helper mode or the app |
| `Mystral/App` | `AppDelegate` (startup, helper install, window), `MystralApp` |
| `Mystral/MenuBar` | Status item, display modes, live dropdown |
| `Mystral/Views` | Dashboard, Sensors, Fans, Profiles, curve editor, Settings |
| `Mystral/Services` | Everything below the UI (see the sections that follow) |
| `Mystral/Models` | `Profile`, `CurvePoint`, `Fan`, `Sensor` |
| `Mystral/Presets` | The four built-in profiles (JSON) |
| `Mystral/Localizable.xcstrings` | Every UI string, in English, Italian and Simplified Chinese |

## Startup

`AppDelegate.applicationDidFinishLaunching`:

1. Takes an activity assertion so App Nap does not slow the timers.
2. Creates `ProfileManager` (presets from the bundle, custom profiles from disk).
3. Creates `SMCProxyService`, then checks the helper (`ensureHelperInstalled`). If the daemon is missing or out of date it installs it, which asks for an administrator password.
4. Creates `FanController`, applies saved settings, then `ProfileAutoSwitcher`, `AlertManager`, `MenuBarManager` and `UpdateChecker`.
5. Starts the polling loop.

With `--open-settings` the main window opens on Settings (used after a language change).

## The helper

Installed by the app as a launchd daemon:

- Binary: `/Library/PrivilegedHelperTools/com.fexxdev.Mystral.helper`, a root-owned copy of the app's executable.
- Plist: `/Library/LaunchDaemons/com.fexxdev.Mystral.helper.plist`, `KeepAlive`, with the user's uid, the app version and the build number in its environment.
- The app considers the helper current only when the plist matches the running app: executable path, uid, version and **build number** (`CFBundleVersion`). A new build number therefore reinstalls the helper, and nothing else does.
- The app bundle in `/Applications` is made root-owned, so no other program running as the user can replace the binary the helper is copied from.

The helper does nothing on its own. It reads the SMC when the app asks for readings, applies the commands it receives, and with no app connected it runs no timer at all.

It hands the fans back to macOS when:

- the connection that controls them closes, because the app quit or crashed;
- no message arrived for 8 seconds (`heartbeatTimeout`, checked every 2), because the app hangs. It drops the connection too;
- three SMC reads in a row failed, meaning no temperature or no fan could be read at all. It drops the connection too;
- the Mac is about to sleep, so fans do not stay pinned at the last speed. Fan commands are ignored from then until the system or the app (`wake`) says that the Mac is awake, or the app's next tick would force the fans again. After wake it drops all connections;
- it starts or stops itself.

An app that is still there reconnects at its next tick. It takes a new connection to mean that it lost the fans, and sets forced mode again.

The helper handles one message per connection at a time, so a client that sends many cannot hold up the others, the timeout check or the sleep notification.

### The socket

`/var/run/com.fexxdev.Mystral.helper.sock` (`SMCIPC`), created by the helper with mode `0600` and owned by the user. Only root can create files in `/var/run`, so no user process can put its own socket there. The helper accepts connections from that user's uid only, and the app talks only to a process running as root.

A message is a 4-byte big-endian length and that many bytes of JSON. The helper closes a connection that sends more than 4 KB or a command that fails validation. Commands (`SMCHelperMode.Command`):

| `action` | `index` | `value` |
|---|---|---|
| `read` | 0 | none. The only command with a reply |
| `heartbeat` | 0 | none |
| `wake` | 0 | none (the Mac is awake: fan commands count again) |
| `setFanSpeed` | fan 0–7 | percent 0–100 |
| `setFanMode` | fan 0–7 | 0 automatic, 1 forced |
| `setForcedMode` | fan count 1–8 | 0 or 1 |
| `restart` | 0 | none (the helper exits; launchd restarts it) |

The reply (`SMCHelperMode.SMCData`) has `sensors` (`key`, `temperature`) and `fans` (`id`, `name`, `currentRPM`, `targetRPM`, `minRPM`, `maxRPM`, `mode`), about 10 KB on an M3 Pro. It is empty when the SMC could not be read.

The app treats the helper as unresponsive when its last readings are more than 10 seconds old, with grace periods after launch and after wake. It then shows a banner, retries the install up to three times, and tries again every 12 hours.

Up to 1.1.10 the two processes exchanged files in `~/Library/Application Support/Mystral/ipc`: a new file per command, and the readings rewritten every 2 seconds. The app alone wrote 2.6 GB per day, enough for macOS to file a disk-writes report. `testPollingWritesNothingToDisk` keeps that from coming back. The app deletes the old directory once the new helper runs.

## The polling loop

Every polling interval (2, 5 or 10 seconds) `FanController.poll()` asks the helper for readings and then runs `tick()` on them:

1. `PowerMonitor.sample` reads power.
2. Takes the sensors and fans just received and carries each sensor's history forward.
3. Re-asserts forced mode when needed: once after start, wake or a new helper connection, again while a fan does not report forced mode (every 3.5 seconds at most, up to 15 times), and every fifth tick while "Aggressively re-assert manual control" is on.
4. Resolves the driving temperature, smooths it (EMA, default α 0.3), interpolates the active profile's curve, applies the minimum fan speed, and writes a new speed only when it differs from the last written one by more than the deadband (default 3%).
5. Evaluates alerts.

Because the helper times out after 8 seconds, polling intervals above 3 seconds also run a separate heartbeat every 3 seconds (`FanController.heartbeatPeriod`).

Manual override from the Fans view replaces the curve's output for that fan. Quitting the app sends the un-force command, so fans return to macOS control.

### Fan control

`SMCService` writes the `Ftst` key to unlock manual mode, sets each fan's mode key (`F<n>Md`) to forced and writes target speeds (`F<n>Tg`). **Settings → Chip Detection → Fan control** shows Working only while a fan actually reports forced mode.

Fan control is verified on an M3 Pro MacBook Pro (macOS 27). It is not verified on other chips.

After the fans were on automatic, the SMC of an M3 Pro refuses `F<n>Md` writes for a while after the `Ftst` unlock: about 5 seconds when the fans were turning, about 14 when they had stopped (measured). The helper waits 1.5 seconds per attempt. A command that was sent is therefore no proof of control. `FanController` looks at the mode the fans report and tries again.

### The driving temperature

A held reading is not a new measurement. `SensorRegistry.drivingReading` says whether the hottest CPU point is held (`cpuHotSpotIsHeld`: a current held cluster reading is hotter than every live one and than `TCMz`); while it is, `FanController.curveInput` keeps the curve's previous input instead of passing the same sample through the smoothing filter again. With the default smoothing one sample weighs 30%; repeated on five ticks it weighed 83%, which turned a one-tick spike before an idle stretch into ten seconds of rising fans. The pause lasts at most the 4 seconds a held reading stays current, then the curve follows the live readings and the filter brings it down without a step. CPU summary keys named by a profile (`TCMz`, `TCMb`) are held under the same condition, because they fall with the cluster; sensors outside the CPU never are.

A profile either names a sensor key or uses the default. The default is the hottest point of the CPU (`SensorRegistry.defaultDrivingTemperature`): the highest of the `TCMz` key and the CPU cluster sensors. Where `TCMz` exists (M1–M4) the two normally agree; M5 and M6 publish no `TCMz`. `TCMz` alone is not steady on M4 Pro/Max: it is the maximum over the keys live at that instant, so it drops by 15–20 °C for a tick when the performance cores switch off.

## Sensors

Apple documents no SMC temperature key, and a key can mean different things on different chips. `SensorRegistry.classify(_:chip:)` gives each key a name and a category from prefix rules and a short table of keys that mean the same everywhere.

- `HardwareInfo.chip` describes the Mac: family (1–6 for M1–M6, nil otherwise), tier (base, Pro, Max, Ultra) and the names of the CPU core levels the kernel reports.
- Categories: CPU, CPU Summary, GPU, SoC, Memory, SSD, Battery, Airflow, Board, VRM, Other.
- No key is named after one core. Each cluster publishes groups of probes, aggregates and maxima.
- A key no rule knows keeps its key as name, and the SMC export marks it `UNMAPPED`.

Main rules:

| Keys | Meaning |
|---|---|
| `Tp…` | CPU clusters. On M1 `Tp09`/`Tp0T` are the efficiency cluster and `TpD…` is power delivery |
| `Te…` | Efficiency cluster (CPU die on M1) |
| `Tm…` | Memory; on M5 Pro/Max the performance cluster |
| `Tg…` | GPU |
| `Tf…`, `Th…`, `Ts…` (not ending in `P`), `TUD…`, `Ta0x` on M5/M6 | SoC: warm with CPU or GPU load |
| `Ts…P`, `TS…P`, `TH…` | SSD |
| `TB…T`, `TG…` | Battery |
| `TD…`, `TT…`, `TI…`, `TW…` | Board |
| `TPD…`, `TRD…`, `TV` + digit | Power delivery and voltage probes |
| `TVD…`, `TVA…`, `TVM…`, `TVS…` | Values the SMC models rather than measures |

A reading is used only if the key's SMC type is `flt` or `sp78` and the value is between 10 and 130 °C. The CPU average and maximum cover every CPU cluster sensor except readings of exactly 40.0 °C, which M4 Pro/Max report for their parked key bank.

How the rules were checked, and what is not checked, is in the comment on `classify` and in `THIRD-PARTY-NOTICES.md`: load tests on an M3 Pro, and the load recordings published by iSMC for M1 Ultra, M3, M3 Pro/Max, M4, M4 Pro/Max, M5, M5 Pro/Max and M6. There is no recording for the A18 Pro.

Histories: `SensorHistoryStore` keeps one value per tick per sensor, repeating the last value for up to five missed ticks, so all series stay aligned in time. `SensorRegistry.alignedHistory` combines them aligned on the newest sample.

### CPU keys that switch off

An M4 Pro publishes two banks of 51 performance-cluster keys. Under heavy load both are live; under light load one is, and they take turns; when the cores idle both are off for a second or two. A bank that is off reads exactly 40.0 °C or a few degrees around zero. Without care the CPU goes from 61 sensors to 10 and back between ticks.

`SensorHistoryStore` therefore holds a CPU cluster key that just went off at its last live reading (`Sensor.isHeld`) for about 10 seconds (`cpuHoldTicks`). It only fills a gap: it shows as many keys as were live at once during those 10 seconds, never more, so when the other bank takes over nothing is held. The count comes from live keys only. Counting held keys too made it latch: on an M4 Pro the banks take turns every 2–6 s, faster than a hold expires, so once both had been live the count stayed at both banks (96 instead of 51 for ten minutes in the trace attached to issue #8). The Dashboard draws held sensors dimmed. Stats and smctemp do the same thing without a time limit; macmon and mactop average whatever is valid at that instant.

A held reading counts as current for about 4 seconds only (`cpuFreshDuration`, `Sensor.isStale` afterwards). A current one counts in the CPU maximum and average; a stale one stays listed so the count does not jump, and counts in nothing. Measured on an M4 Pro: gaps under continuous use last one tick and the reading comes back unchanged (50 of 50 gaps in ten minutes, median +0.1 °C), while gaps of three ticks or more are idle stretches. At idle the performance cores wake only for a burst, so the last reading before a gap is usually a peak; treating it as current for the whole hold showed 113.8 °C for ten seconds after a load had ended.

`Tpx…` and `Tex…` (M4) are per-die aggregates, half of them exact copies of a group maximum. They are CPU summary values, not cluster sensors. The Dashboard summary box shows only `TCMz`, `TCMb` and `TCDX`.

`SensorTrace` records one entry per tick for the last 900 ticks: how many CPU cluster keys the helper delivered live and parked, how many are held and how many of those are current, the hottest live key, `TCMz` as read, the live `Tp…` and `Te…` maxima, the hottest held reading, the maximum and average as shown, the reading offered to the curve and whether it was held, the curve's input, the fan target and speed, and CPU and GPU watts. Its header carries the polling interval, smoothing, minimum fan speed and the active curve. That is enough to recompute, from a trace recorded on a Mac we do not own, what no hold and holding everything would have done with the same readings. It lives in memory in `FanController` and is appended to the SMC export (Settings → Diagnostics).

### Core counts

`HardwareInfo.coreCounts` reads `hw.nperflevels`, each level's `hw.perflevelN.name` and `physicalcpu`, `hw.physicalcpu`, and `gpu-core-count` from the `AGXAccelerator` registry entry. Levels differ by chip: Performance + Efficiency up to M4, Super + Efficiency on M5, Super + Performance on M5 Pro/Max, all three on M6.

## Power

`PowerMonitor` samples once per tick, in the app, without root:

- **Total system power**: SMC key `PSTR`. Values above 1,500 W are ignored.
- **CPU and GPU power**: IOReport energy counters (`IOReportPower`), as energy difference over time.
  - On macOS 27 the "Energy Model" CPU counter stops for long stretches, so Mystral subscribes to the AppleCLPC energy counters instead. Their report IDs are per driver and per macOS major; the table in `CLPCEnergyChannels` covers 17 drivers (M1 to M6 and A18 Pro) for macOS 27 and is ported from macmon.
  - On other macOS versions, or with a driver not in the table, it uses the Energy Model channels "CPU Energy" and "GPU Energy" (per-die `DIE_n_…` channels on Ultra chips).
- Windows are timed with a clock that keeps running during sleep, and never shorter than half the polling interval. A reading that is negative, above 500 W, or above 10× the system total + 100 W is dropped. A CPU counter that did not move is "no reading", held for 6 seconds, then shown as unavailable.
- Histories store nil for a tick without a reading.

## Profiles and automation

- A `Profile` has a curve (points of temperature → fan %), an optional driving sensor key, optional per-fan curves and optional triggers.
- Presets are read-only JSON in the bundle. Custom profiles (up to 10) are JSON files in `~/Library/Application Support/Mystral/profiles`.
- `ProfileAutoSwitcher` activates the profile whose trigger matches. Frontmost app beats thermal state, which beats power source.

## Alerts

`AlertManager` sends a notification when the hottest CPU sensor passes the threshold, and when a fan reads under 100 RPM while its target is above 30%. Each alert has a 60-second cooldown.

## Updates

`UpdateChecker` asks the GitHub Releases API for the latest release, at most once a day when automatic checks are on.

A release installs itself only if it has a DMG **and** a `.sig` next to it, and the Ed25519 signature verifies against `UpdateSignature.publicKeyBase64`. The updater then mounts the DMG, checks the bundle identifier, package type, version and code signature, replaces the app with administrator rights, and relaunches through `AppRelauncher`. Without a valid signature it only opens the release page.

## Localization

- `Localizable.xcstrings` is the only string store. XcodeGen adds each language in it to the project.
- `AppLanguage` lets the user override the language. It writes the app's own `AppleLanguages` preference, the same one System Settings uses for per-app languages. macOS applies it at launch, so the app offers to restart.
- Sensor names are English and not translated. Category names are.

## Settings storage

`UserDefaults` domain `com.fexxdev.Mystral`:

| Keys | Meaning |
|---|---|
| `menuBarDisplayMode`, `menuBarTempSource` | Menu bar |
| `pollingInterval` | 2, 5 or 10 seconds |
| `smoothingEnabled`, `smoothingAlpha`, `deadbandPercent`, `minimumFanPercentage`, `aggressiveOverrideEnabled` | Fan behaviour |
| `alertsEnabled`, `alertsHighTempThreshold`, `alertsFanStuckEnabled` | Alerts |
| `autoSwitchEnabled` | Profile triggers |
| `updatesAutoCheckEnabled`, `updatesLastCheckedAt` | Updates |
| `dashboardCpuSensorsExpanded`, `dashboardGpuSensorsExpanded` | Dashboard grids |
| `AppleLanguages` | Language override (not cleared by Reset All Settings) |

"Reset All Settings" clears the keys in `AppSettings.resettableKeys`.

## Files on disk

| Path | What |
|---|---|
| `/Applications/Mystral.app` | The app, root-owned |
| `/Library/PrivilegedHelperTools/com.fexxdev.Mystral.helper` | Helper binary |
| `/Library/LaunchDaemons/com.fexxdev.Mystral.helper.plist` | Helper daemon definition |
| `~/Library/Application Support/Mystral/profiles` | Custom profiles |
| `/var/run/com.fexxdev.Mystral.helper.sock` | App ↔ helper socket |

Logs go to the unified log under subsystem `com.fexxdev.Mystral`.

## Tests and CI

Unit tests in `MystralTests` cover curve interpolation, the sensor rules per chip, power evaluation, the helper protocol and install checks, profiles, updates and signatures, localization and settings. Views are only constructed, not rendered.

CI (`.github/workflows/ci.yml`, Xcode 16.4 on macOS 15) regenerates the project and fails on a diff, lints metadata and scripts, builds Debug and Release, runs the tests and requires 10% line coverage.
