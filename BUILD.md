# Building Battery monitor

Step by step, from a fresh machine, for Windows and for macOS. To change the code, read [DEVELOPMENT.md](DEVELOPMENT.md)
next.

## Get the source

```
git clone https://github.com/jolavillette/battery-monitor.git
cd battery-monitor
```

The build scripts take the version from this git checkout: `<yyyyMMdd>-<number of commits>-g<commit>`, with `-dirty`
when a packaged file has changes not committed yet. A copy without git gives `<yyyyMMdd>-dev`.

## Windows

The Windows app is one PowerShell script, `battery-monitor.ps1`: there is nothing to compile. You can run it straight
from the source, or build the installable zip.

### Run it from the source

On the Windows laptop (Windows 7 to 11, Windows PowerShell 2.0 to 5.1, both built in), in the source folder:

```
powershell -NoProfile -ExecutionPolicy Bypass -File battery-monitor.ps1
```

- The window opens and the icon appears in the notification area.
- `-Lang en` or `-Lang fr` forces the language; by default it follows Windows.
- `-Once` prints one reading in the console and quits: a quick check that the battery reports its voltage and power.
- The app keeps its data in `%LOCALAPPDATA%\BatteryMonitor`, the same folder as an installed copy. Quit the installed
  copy first: only one runs at a time.

### Build the zip

`make-package.sh` needs bash, Python 3 and git. It runs on Linux, on macOS, or on Windows in WSL or Git Bash (with
Python 3 on the path as `python3`).

```
./make-package.sh
```

It prints the zip it wrote: `dist/BatteryMonitor-win-<version>.zip`. The script turns the line ends to CRLF, adds the
UTF-8 byte order mark where Windows PowerShell 5.1 and Notepad need it to read accents, and writes the version into the
app and into `VERSION.txt`.

### Install the zip

On the Windows laptop: unzip it, then double-click `install.cmd`.

- It installs for the current user, with no administrator rights, into `%LOCALAPPDATA%\Programs\BatteryMonitor`.
- It adds shortcuts in the Start menu and on the desktop, and asks whether to start the monitor at each logon (window
  hidden in the notification area).
- Running it again updates the program. Calibrations and logs (`%LOCALAPPDATA%\BatteryMonitor`) are never touched.
- `uninstall.ps1` removes the program and the shortcuts; it asks before removing the calibrations and logs too.

## macOS

### Prerequisites

A Mac with macOS 10.15 or later and the Xcode command line tools:

```
xcode-select --install
```

That gives `swiftc`, `lipo`, `codesign`, `iconutil` and `hdiutil`. Xcode itself is not needed.

### Build and run a test binary

```
swiftc -O mac/BatteryMonitor.swift -o bm
./bm
```

- The build takes about 20 s. Warnings are normal; only "error" lines matter.
- `./bm` starts the monitor in the menu bar, from the terminal; Ctrl-C or its Quit menu stops it.
- `./bm --once` prints one reading and quits; `./bm --lang en` or `--lang fr` forces the language.
- It uses the same data folder as the installed app, `~/Library/Application Support/BatteryMonitor`. To try something
  without touching your data, give it a folder of its own: `BM_DIR=/tmp/bm-test ./bm`.

### Build the app and the dmg

```
./make-app.sh
```

It prints the disk image it wrote: `dist/BatteryMonitor-mac-<version>.dmg`, in about 45 s. Inside:

1. `swiftc` builds the program twice, for Apple silicon (macOS 11 and later) and for Intel (macOS 10.15 and later), and
   `lipo` joins them into one universal binary.
2. The app bundle gets its icon, drawn by the program itself (`--icons`), and its English and French names.
3. `codesign --sign -` gives it an ad hoc signature: Apple silicon runs nothing unsigned.
4. `hdiutil` makes a compressed, read-only disk image with the app, a link to Applications, the user guides and
   `VERSION.txt`.

`BM_VERSION=<version> ./make-app.sh` sets the version, for a build from a copy without git.

### Install the app

Open the dmg, drag "Battery monitor" onto Applications, then open it from Applications.

- An app you built yourself opens directly.
- A downloaded dmg is marked as coming from the Internet. The app is not signed with an Apple Developer ID, so macOS
  blocks it the first time. On macOS 15 and later: click "Done", then System Settings > Privacy & Security > "Open
  Anyway". On macOS 14 and earlier: right click the app > Open.
- The app asks whether to open at each login.

## Check a build

- Windows: `powershell -NoProfile -ExecutionPolicy Bypass -File battery-monitor.ps1 -Once` prints the voltage, the
  power and the battery's figures.
- macOS: `./bm --once` prints the same.
- The version appears at the bottom right of the main window (`v<number of commits>`) and in full as the last row of
  the details.
- Replays of recorded or synthetic days, with their expected results: [DEVELOPMENT.md](DEVELOPMENT.md), section 6.

## Troubleshooting

- **"running scripts is disabled on this system"** (Windows): keep `-ExecutionPolicy Bypass` in the command, or start
  the app through `start.vbs` as the shortcuts do.
- **"no battery" / "read error"**: the laptop's battery does not report its voltage or its discharge power. `-Once`
  (Windows) or `--dump` (macOS) shows what it does report.
- **`make-package.sh`: "python3: command not found"** on Git Bash: install Python 3 from python.org and tick "Add to
  PATH", or use WSL.
- **`make-app.sh`: "xcrun: error: invalid active developer path"**: the command line tools are missing; run
  `xcode-select --install`.
- **macOS keeps saying it cannot open the app** after "Open Anyway": remove the download mark with
  `xattr -dr com.apple.quarantine /Applications/BatteryMonitor.app` (the Finder shows it as "Battery monitor").
