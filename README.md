# Battery monitor

A battery monitor for Windows and macOS laptops whose battery gauge cannot be trusted. A worn battery's percentage
drifts: the laptop shuts down at "20 %", or sits at "100 %" for an hour. Battery monitor reads the battery's voltage and
power itself, and from a calibration of your battery it shows:

- the energy left (Wh and % of the usable capacity) and the time left before the battery cuts;
- an alarm before the end;
- on mains, the time to full;
- a health report: capacity, charge efficiency, how far the fast charge goes, internal resistance, cycles;
- curves: each day's voltage and power, and the battery's voltage, charge power and charge current by the energy stored.

English and French, following the system language. Nothing to install besides the app, no administrator rights.

<p align="center"><img src="docs/images/mac-main.png" alt="Main window" width="420"></p>
<p align="center"><img src="docs/images/mac-battery-chart.png" alt="Battery chart: voltage, power and current by the energy stored" width="720"></p>

## Download

Get the newest package from the [Releases](../../releases):

- **Windows 7 to 11**: `BatteryMonitor-win-<version>.zip`. Unzip it and run `install.cmd`.
- **macOS 10.15 or later**, Intel or Apple silicon: `BatteryMonitor-mac-<version>.dmg`. Open it and drag the app onto
  Applications. The app is not signed by a registered Apple developer, so macOS blocks it the first time: on macOS 15
  and later, click "Done", then System Settings > Privacy & Security > "Open Anyway"; on macOS 14 and earlier, right
  click the app > Open.

Each package holds the full instructions: `README.txt` (English) and `LISEZMOI.txt` (French).

**Updates**: Details > Settings... > "Check for updates every day (GitHub)" asks this repository for a newer release
once a day, and "Install them automatically" then installs it: the download is checked against the release's
`SHA256SUMS`, the app starts again, the calibrations are kept. Both are off at first: until you tick one or click "Check
now", the app makes no network request.

## How it works

1. **Calibrate once**: Details > Calibrate..., then follow the window. The app waits for a full battery and records
   one discharge down to the battery's end, which takes a few hours. Until then the figures come from the system
   gauge.
2. **It keeps learning afterwards**, without another calibration:
   - every discharge corrects the capacity as the battery wears;
   - a discharge that starts from a full battery refines the shape of the voltage curve;
   - every recharge refines the charge curves and the time to full.

   On a Mac, a discharge from full down to macOS's low-battery sleep counts as a calibration by itself.
3. Calibrate again after some months, or after a battery change: each calibration adds to the earlier ones, recent ones
   weighing more.

Lenovo IdeaPad and Legion laptops: the app can also stop charging at 60, 70 or 80 % on mains (battery saver).

## Build

- Windows: nothing to compile. Run it from the source with
  `powershell -NoProfile -ExecutionPolicy Bypass -File battery-monitor.ps1`, or build the zip with `./make-package.sh`
  (bash, Python 3 and git).
- macOS, with the Xcode command line tools: `./make-app.sh` builds the dmg; `swiftc -O mac/BatteryMonitor.swift -o bm`
  builds a test binary.

Step by step, with what to install first and how to check the result: [BUILD.md](BUILD.md).

## Documentation

| Document | For |
|---|---|
| [docs/USER-GUIDE.md](docs/USER-GUIDE.md) | everyone: the windows, the figures, the calibration, the curves, with screenshots |
| [docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md) | the curious: how a voltage becomes an energy left, and what the app learns, with figures |
| [package/README.txt](package/README.txt), [package/LISEZMOI.txt](package/LISEZMOI.txt) | Windows users: install, calibrate, read the figures (English, French) |
| [mac/README-mac.txt](mac/README-mac.txt), [mac/LISEZMOI-mac.txt](mac/LISEZMOI-mac.txt) | Mac users: the same (English, French) |
| [BUILD.md](BUILD.md) | building and installing from the source, on Windows and macOS |
| [DEVELOPMENT.md](DEVELOPMENT.md) | changing the code: files, data, how the estimate, the calibration and the learning work, tests |

## License

GPL-3.0: see [LICENSE](LICENSE).
