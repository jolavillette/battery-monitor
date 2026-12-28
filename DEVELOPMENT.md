# Battery monitor: developer guide

How the battery monitor is built, how it works and how to test it. The same ideas with figures, for non-developers:
[docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md). The user texts are `package/README.txt` and
`mac/README-mac.txt` (French: `package/LISEZMOI.txt`, `mac/LISEZMOI-mac.txt`).

## 1. Two apps, one design

| | Windows | macOS |
|---|---|---|
| Source | `battery-monitor.ps1`, one file | `mac/BatteryMonitor.swift`, one file |
| Language | Windows PowerShell 2.0 to 5.1, WinForms; the chart is a small C# class compiled with Add-Type | Swift, AppKit, IOKit |
| Runs on | Windows 7 to 11, no admin rights | macOS 10.15 or later, Intel and Apple silicon |
| Battery read from | WMI (root\wmi BatteryStatus, BatteryFullChargedCapacity, ...) | IOKit AppleSmartBattery |
| Data folder | `%LOCALAPPDATA%\BatteryMonitor` | `~/Library/Application Support/BatteryMonitor` (env `BM_DIR` overrides) |
| Package | `dist/BatteryMonitor-win-<version>.zip` (`install.cmd`) | `dist/BatteryMonitor-mac-<version>.dmg` |

Both apps keep the same data files and the same texts (English and French, following the system language).

**Conventions.**
- Comments and docs are in English; the user texts exist in English and French, wrapped at 118 columns.
- `battery-monitor.ps1` has a BOM and CRLF line ends and must stay PowerShell 2.0 compatible (Windows 7): no
  `PSScriptRoot`, no `ConvertTo-Json` (the app has its own `ToJson` and `FromJson`), no `-in`, no class syntax.
- Version string: `<yyyyMMdd>-<commit count>-g<short hash>` of the repository, `-dirty` when a packaged file differs
  from the commit. The sources say `dev`; the build scripts replace it. The app shows `v<count>` in the main window and
  the whole string in the details.

## 2. Files

```
battery-monitor.ps1        Windows app (its header lists the test options)
start.vbs                  starts the app without a console window (shortcuts point to it; -Tray for logon)
battery.ico, make-icon.py  Windows icon
package/                   install.cmd -> install.ps1 (per user, %LOCALAPPDATA%\Programs\BatteryMonitor, shortcuts),
                           uninstall.ps1, LISEZMOI.txt / README.txt
make-package.sh            builds dist/BatteryMonitor-win-<version>.zip
mac/BatteryMonitor.swift   Mac app (its header lists the test options and environment variables)
make-app.sh                builds dist/BatteryMonitor-mac-<version>.dmg, on a Mac
mac/LISEZMOI-mac.txt, mac/README-mac.txt   Mac user texts
tests/                     log generators, replay harnesses, fixtures (section 6)
```

## 3. Build

Step by step, with the prerequisites and the checks: [BUILD.md](BUILD.md). In short:

- **Windows package**, on any system with bash and Python 3: `./make-package.sh`. It converts line ends to CRLF, adds
  the BOM where PowerShell 5.1 and Notepad need it, and puts the version into the script. The app can also run straight
  from the source: `powershell -NoProfile -ExecutionPolicy Bypass -File battery-monitor.ps1` (`-Once` prints one
  reading in the console).
- **Mac package**, on a Mac with the Xcode command line tools: `./make-app.sh`. Universal binary, bundle, ad hoc
  signature (Gatekeeper asks once without a Developer ID), dmg in `dist/`.
- **Mac test binary**: `swiftc -O mac/BatteryMonitor.swift -o bm`, then `./bm --once`, or `BM_DIR=<test folder> ./bm`
  to keep away from the real data.
- **Release**: tag `v<commit count>` on the commit the packages were built from, with three files: both packages and
  `SHA256SUMS` (`cd dist && sha256sum BatteryMonitor-win-<v>.zip BatteryMonitor-mac-<v>.dmg > SHA256SUMS`). The apps'
  update check needs all three (section 5.8).

## 4. Data files (in the data folder)

| File | Content |
|---|---|
| `logs/battery-yyyyMMdd.csv` | `time,voltage_V,discharge_W,charge_W,ac`, one line per sample (every 15 s). Lines written by early Windows versions have decimal commas (8 fields). |
| `calibration.json` | The calibration in use: combination of the history (section 5.3). Curve `[[V, Wh left], ...]`, `energy_Wh`, `mean_W`, `cutoff_V`, `r_ohm`, `full_V`, `charge_eff`, `charge_W`, `charge_A`, `charge_V`, `runs`. |
| `calibration-history.json` | One entry per recorded discharge (same fields), per battery id. |
| `calibration-run-yyyyMMdd-HHmm.csv` | Each calibration's samples (`time,voltage_V,discharge_W,rem_Wh,pct`). `-not-cut.csv`: a run that did not reach the battery's end. |
| `calibration-run.csv`, `calibration-state.json` | A calibration under way. |
| `discharge-learning.json` | "Segs": what each stay on battery or charge to full taught (k, w, r, x, p). |
| `charge-state.json` | The energy count on mains and a charge learning under way, saved every tick (restored if under 10 min old). |
| `update/latest.json`, `update/install.json` | The last update check (newest release, its files, or the error) and the last install (step, version, error). |
| `settings.json` | User settings (`lang`: `en`, `fr` or empty for the system's; `updCheck`, `updInstall` and `updLast` for the updates), and one-time migration flags: `autoCalScan`, `chargeScan`, `curvesAtPower`, `currentScan`, `chargeMean`, `chargeVScan`, `chargeVRepair`, `topRunScan`. A new migration gets a new flag. |
| `errors.log` | Errors the app caught. |
| `power-backup.json` (Windows) | Power settings saved before a calibration changed them. |

## 5. How it works

### 5.1 Tick and estimate

- Every 15 s (`SampleSec`) `Tick` reads the battery, appends a log line, learns, estimates and redraws.
- On the Mac, `tick()` is not re-entrant (`inTick`). `Process.waitUntilExit` (used to read pmset's log) runs the main
  run loop, and a timer or power notification used to start a second tick inside the first.
- **Estimate.** The voltage read under load is moved to the calibration's mean power: `veq = V + r_ohm × (P −
  mean_W) / V`, using the median of the last 12 samples. `energyLeft(curve, veq)` interpolates the curve. Time left is
  the energy over the power; near the end the voltage slope is used too.
- **After an unplug**, the voltage has not settled yet. During `settleMin` (8 min, or 30 min after a charge), the
  level counts down from the level known on mains (`countWh`).
- **On mains**, the app counts the energy put in (`acWh`). The time to full comes from the charge power profile
  (`chargeTime`); the Mac falls back on macOS's time.

### 5.2 Calibration (one full discharge)

- **Steps.** Windows: `charge`, then `power` (it saves and changes the critical-battery and sleep settings), then
  `ready`, then `recording`. Mac: `charge`, then `ready`, then `recording`.
  - The run must reach the battery's end. On Windows, that means the power cut: at the next start, the boot time is
    after the last sample, and `FinishCalibration` runs. On the Mac, macOS puts it to sleep at about 1 % ("Low Power
    Sleep").
  - "Commencer maintenant" (start now) skips waiting for full: the run is partial (`partial`, `start_pct`). A partial
    run counts for the curve, but for the capacity only when no full run exists.
- **`buildCurve` / `BuildCurve`.**
  - Each sample's voltage is moved to the run's mean power, with the resistance the run measured from its load steps.
    Without that, a heavy load put low voltages early and the curve had flat steps.
  - The curve is the median energy left per 0.05 V bin, made decreasing.
- **Finish.**
  - If the calibration in use finds more than 20 % left at the end, the run is not a calibration and is kept as
    `-not-cut`.
  - Otherwise the run joins the history, the discharge k's are dropped and `calibration.json` is recombined.
- **Mac auto-calibration.** A stay on battery counts as a calibration when it:
  - started full (first voltages at least `full_V` − 0.15);
  - ran awake, with no gap over 120 s, for at least 60 active minutes and a 0.8 V drop;
  - ended with a "Low Power Sleep" in `pmset -g log`, within 1 min before to 10 min after its last sample.
  
  `autoCalibrate` checks the run file again after reading pmset, and `dedupeHistory` (at each start) merges identical
  history entries. Windows has no auto-calibration: a crash there looks like the battery's cut.

### 5.3 Combining the calibrations (`combineRuns` / `CombineRuns`)

- **Weights** halve every 60 days before the latest run.
- **Discharge curve.** Each run's curve is moved to the common mean power with the pooled resistance. At each voltage,
  the energy left is averaged as a share of each run's own capacity, then scaled to the weighted capacity, and made
  decreasing.
- **Top runs** (`top`, `e_ref`, `start`): discharges that started full and stopped before the end (section 5.4). They
  count at half weight for the curve's shape above their lowest voltage, as a share of `e_ref`, and never for the
  capacity, the cut-off, the date or the number of calibrations shown.
- **Charge curves** (power, current, voltage): at each of the 40 steps, the weighted mean of the history entries that
  measured it (`meanProfile`). A step seen only at the charger's limit stays −1; a step never seen is −2.

### 5.4 Learning between calibrations

- **Discharges** (`learnDischarges`, `learnStay`).
  - Every stay on battery of at least 40 samples is used. Its first minutes are skipped (8, or 30 after a charge), and
    so is the curve's flat top. Only power between 0.4 and 2.5 times the mean is used.
  - The stay measures k = energy measured ÷ energy the curve predicts, weighted by the share of the capacity it covered
    (at least 15 %). It also measures the resistance from its load steps.
- **`applySegs`.** The calibration in use is the combined one times K, the weighted mean of the k's since the
  calibration (weights halve every 60 days). K applies once the k's cover 30 % of the capacity, and is clamped to
  0.7–1.15. The resistance is pooled with the calibration's.
- **Charges to full** (`learnCharges`). They teach x, the share where the current starts to fall for good (a good
  battery: 70–85 %), and a second k from the energy put in times the efficiency.
- **Top runs** (`learnTopRuns` / `LearnTopRuns`, at each replug and once over the last 30 days of logs, settings
  `topRunScan`). A stay that started full (first voltages at least `full_V` − 0.15) gives the top of the curve without
  a full calibration: energy left = the capacity in use (with K, so the wear already learned is not counted twice) less
  what the stay gave since full. Only its first
  stretch without a gap over 120 s, at least a quarter of the capacity, not a calibration run. The newest 10 per battery
  are kept; history users that mean "a calibration" skip them (`top != true`).
- **Charge learning** (`learn`, `learnCharge`).
  - It starts after a calibration, or at any plug-in that leaves at least 10 % of the capacity to fill, from the level
    the calibration gave on battery (`x0`). The efficiency is learned only from charges that started under 10 %.
  - At the end of the charge it learns the charge efficiency, the full voltage and three 40-step profiles along the
    share of the usable capacity:
    - `charge_W`: power, −1 where the charger limits it, made non-increasing (used for the time to full);
    - `charge_A`: current, median per step over the whole charge;
    - `charge_V`: voltage, median per step. The mean over charges is the voltage at their mean current (V is linear
      in I).
  - Within one history entry, each new charge moves every step it measured a third of the way to its own value (a
    running mean, `mergeProfile`, `mergeCurrent`), from the profiles saved at the start of the learning (`base`,
    `baseA`, `baseV`), so a learning finished in several calls counts once.
  - `learnCurrents` fills `charge_A` and `charge_V` once from the logs, for the recharge after each run file.
- **Migrations** (one-time, flagged in `settings.json`):
  - `rebuildCurves`: old curves rebuilt from their run files;
  - `learnCurrents`, then its repair (`chargeVRepair`): a full charge whose energy does not match the discharge before
    it (efficiency outside 0.5-0.98) began unseen, the machine off, and its current and voltage profiles are dropped;
  - the `chargeMean` recombination;
  - `dedupeHistory` runs at each start.

### 5.5 Health

`healthText` grades each figure good / fair / worn and gives the good range under it:
- capacity ÷ design capacity: good from 80 %, fair from 65 %;
- charge efficiency: good from 90 %, fair from 80 %;
- fast charge up to x: good from 70 %, fair from 40 %, the median of the last 3;
- resistance, cycles, and the trend once the first calibration is 30 days old.

### 5.6 Windows only

- **Lenovo battery saver** (IdeaPad, Legion). Charging stops at 60, 70 or 80 % through Lenovo's energy driver
  (`ConsRead`, `ConsSet`). The settings are `conserve` and `consLevel`.
- **Power settings.** A calibration sets the critical-battery action, the low-battery action and idle sleep and
  hibernation to none, and restores them afterwards (`power-backup.json`).
- **Minimise.** The window minimises to the taskbar; a click on the tray icon hides or shows it.

### 5.7 Curves window (Details > Curves...)

- **The days.** Time horizontally; voltage on the left scale; discharge and charge power on the right scale. The line
  is broken where two samples are more than 2 minutes apart (machine asleep or off).
- **"Batterie : tension, puissance et courant selon l'énergie stockée"**, only means:
  - energy in the battery horizontally (Wh, 0 at the cut);
  - on the left scale, the discharge voltage (black) and the charge voltage (red);
  - on the right scale, the charge power in dashes: `charge_A` times `charge_V`, step by step, so that the three charge
    curves come from the same charges (`charge_W`, the time to full's profile, keeps only the steps the battery sets,
    made non-increasing, over other charges: it is not drawn);
  - on a third scale, the charge current in dots.
- **The battery now** (`ShowNow` / `showNow`, on the battery chart, at each sample): a vertical line at the energy left
  (`acWh`) and a dot at each value measured: the voltage, and in charge the power and the current. The dots are the
  measurements, not points of the curves; the scales stretch to hold them.
- **Explanation.** A few lines under each chart (texts `cur_x_day`, `cur_x_bat`) say how to read it.
- **The chart classes.** `ChartView` (Swift) and `MiniChart` (C#) support three value axes, dash patterns, NaN breaks
  and series without a legend entry.

### 5.8 Updates

- **Source.** The releases of this repository: tag `v<commit count>`, assets `BatteryMonitor-win-<version>.zip`,
  `BatteryMonitor-mac-<version>.dmg` and `SHA256SUMS`. The apps read
  `https://api.github.com/repos/jolavillette/battery-monitor/releases/latest`; a release without its platform's package
  or `SHA256SUMS`, or whose tag is not the package's commit count, shows as a failed check.
- **Settings.** `updCheck` asks once a day (`updLast`: the last time), `updInstall` then installs a newer version by
  itself (only with `updCheck`). Both are off by default, so the app makes no network request until the user ticks one
  or clicks "Check now". A development build (`dev`, or `-dirty`) is never replaced; nothing installs during a
  calibration; an automatic install that failed is not tried again for that version ("Install vN" still is). A check
  made before the app started that names a release below the running version (the app was installed since, by hand or by
  an installer) shows as not checked, and is made again at once when `updCheck` is on.
- **Windows.** The network work runs in a child PowerShell (`-Update check|install`), so the window never waits on it.
  The window reads `update\latest.json` and `update\install.json` at each sample, and once a child ended. The install
  child runs from a copy, `update\updater.ps1` (`install.ps1` stops every process of the installed script): it
  downloads the zip and `SHA256SUMS`, checks the SHA-256, unpacks, checks the version inside, then sets the event
  `Local\BatteryMonitorQuit` and the window closes as by Quit. The child then runs the package's `install.ps1 -Quiet`,
  with `-Startup` when the logon shortcut existed, and starts `start.vbs` again (`-Tray` if the window was hidden): the
  new version, or the old one if the installer failed. GitHub needs TLS 1.2: Windows 7 has it only with its .NET update.
- **Mac.** In the app: URLSession, then off the main thread `hdiutil attach` of the checked dmg, `ditto` of the app to
  `.BatteryMonitor-new.app` next to the running one, `codesign --verify --strict` and the version in its Info.plist.
  The bundles swap names (the old one becomes `.BatteryMonitor-old.app`); a `/bin/sh` waits for the app's process to
  end, runs `open -a` on the new one (`-g`, `--args --tray` if the window was hidden) and removes the old bundle. An app
  that cannot replace itself (its folder is not writable, or it does not run from a `.app`) shows "Download vN"
  instead, which opens the release page.

### 5.9 Settings window (Details > Settings...)

- **Contents.** Language, alarm and margin, full charge sound, opening at logon, the battery saver (Lenovo, Windows),
  Power settings... (Windows), the updates and the full version. Details keeps the figures, Calibrate..., Curves...,
  Settings... and "Charge to 100 % this time". The window hides on close; it is laid out again at each opening
  (`SetLayout` / `setLayout`), since its rows depend on the machine and on the update state.
- **Language.** `lang` in `settings.json` (`en`, `fr`, or empty for the system's) is read before the system language;
  `-Lang` on Windows still wins. A change saves it and restarts the app: Windows starts a hidden PowerShell that waits
  for the window's process to end, then runs `start.vbs`; the Mac runs a `/bin/sh` that waits for the app's process to
  end, then `open -a` on the bundle.
- **Start at logon (Windows).** The box shows whether a shortcut is in the Startup folder (`Battery monitor.lnk` or
  `Moniteur de batterie.lnk`, the name `install.ps1` gives it); ticking it writes the shortcut, `wscript start.vbs
  -Tray`, unticking removes both names.

## 6. Tests

### Synthetic logs

- `tests/gen-discharge-logs.py <calibration.json> <outdir>` writes the discharge cases E, F, G, H, I, J and L (see its
  header).
- `tests/gen-charge-logs.py` writes the charge cases A (7 % to full), B (stopped at 80 %), C (unplugged at 60 %) and D
  (62 % to full) into A/ to D/.

### Windows replay

- `python3 tests/mk-replay-win.py battery-monitor.ps1 <out>` makes a copy of the app that replays a day of its own log
  through `Tick`, at the log's times, and prints what it shows and learns (see its header).
- `tests/run-replay-win.sh <host> <data> <log> [<from>] [ps2] [cons=80]` runs it over ssh on a Windows laptop, in
  `%USERPROFILE%\bm-rp` (a `pristine` data folder with a calibration of battery id TEST, `src\` with the logs); `ps2`
  uses the PowerShell 2.0 engine, `cons=80` fakes a Lenovo battery saver.
- `python3 tests/mk-shot-win.py battery-monitor.ps1 <out>` makes a copy that draws the curves window into a PNG.

### Mac replay

- `BM_DIR=<folder> BM_FAKE="12.6,0,1,100" ./bm --replay <log> --lang fr` replays a day of the app's log. `BM_SLEEPS`
  replaces pmset's Low Power Sleep dates. `tests/mac/t-health.sh` runs the J, L and E cases and a scan of a copy of the
  real data (see its header).
- `BM_DIR=<copy of the data> ./bm --shot <dir> --lang fr` draws every window into PNG files. macOS has no `timeout`
  command: `perl -e "alarm 90; exec @ARGV" ./bm ...`.

### Expected results

| Case | Result |
|---|---|
| J | discharge k 0.898; charge k 0.899, x 0.76 |
| L | discharge k 0.900; charge k 0.893, x 0.08 |
| E | k 0.906, 38.39 Wh |
| Charge case A (with a history entry) | efficiency 0.85; `charge_A`: −2 −2, then about 2.5 A flat to step 29, falling to 0.25 A |
| Charge case D (with a history entry) | profiles from step 24, the same values as A's there; no efficiency |

Never run a test on the real data folder: copy it first.

## 7. Traps met

- **PowerShell `return ,$list`.** Functions return lists that way; `LoadHistory | Where-Object` then filters the list as
  one object: assign first (`$h = LoadHistory; $h | Where-Object ...`).
- **`$matches`** set inside a `Where-Object` script block does not reach the loop body: match again inside the loop.
- **`Generic.List[double]` into `AddCurve`** threw "argument types do not match": use `Collections.ArrayList` or arrays.
- **`Process.waitUntilExit` on the Mac** runs the main run loop: re-entrant ticks once recorded one discharge three
  times; `tick()` guards against it (`inTick`).
- **`learnCharges` and `learnCharge`** are two different things: charges to full (x and k) and the learning under way
  (profiles and efficiency).
- **On mains** the battery gets what is left of the charger's power after the machine's own draw: charge curves differ
  from one charge to the next for that reason, and with the battery's temperature.
