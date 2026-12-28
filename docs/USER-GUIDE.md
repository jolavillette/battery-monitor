# User guide

How to read Battery monitor and get the most out of it. The screenshots come from the Mac version with test data; the
Windows version shows the same figures in the same places. The plain-text guides inside each package say the same in
short: `README.txt` (English), `LISEZMOI.txt` (French).

## 1. Install

- **Windows 7 to 11**: unzip `BatteryMonitor-win-<version>.zip` and double-click `install.cmd`. No administrator rights
  are needed. It adds Start menu and desktop shortcuts, and offers to start the monitor at each logon, hidden in the
  notification area.
- **macOS 10.15 or later**: open `BatteryMonitor-mac-<version>.dmg` and drag the app onto Applications. The first time,
  macOS blocks it because it is not signed with an Apple Developer ID. On macOS 15 and later: "Done", then System
  Settings > Privacy & Security > "Open Anyway". On macOS 14 and earlier: right click the app > Open. The app lives in the
  menu bar.

Building from the source: [BUILD.md](../BUILD.md).

## 2. The main window

![Main window](images/mac-main.png)

- **First line**: the battery's voltage, current and power, as the battery reports them now.
- **Second line**: the energy left (Wh), its share of the usable capacity (%), and the time left at the present power.
  Before the first calibration these come from the system's gauge.
- **The line under them**: when the battery will be empty, or on mains when it will be full ("Full in 1 h 10, at
  18:40"), "Charging", or "Not charging" when the battery is full or held at a level.
- **The battery icon and the background** turn orange, then red, as the end comes near. The same colours show in the
  icon of the notification area (Windows) or of the menu bar (Mac).
- **Details** unfolds the rest.

When the time left falls under the alarm margin, a window asks to plug the charger in, with "Remind me in 5 min".

## 3. The details

![Details](images/mac-details.png)

- **Advice**: when to plug the charger in, from the alarm margin.
- **Capacity**: the usable capacity in use, what corrected it since the calibration, the calibration's date and the
  voltage at which the battery ran out.
- **Health**: each figure is judged good, fair or worn, with the range of a battery in good shape under it:
  - capacity, against the battery's capacity when new;
  - charge efficiency: the energy the battery gives back for the energy put in;
  - fast charge up to: where the charge current starts to fall for good (a battery in good shape holds it to 70-85 %);
  - internal resistance and cycles, followed over time; the trend appears after a month of measurements.
- **Buttons**: Calibrate... (section 4), Curves... (section 5) and Settings... (below).
- On Lenovo IdeaPad and Legion laptops with the battery saver on, "Charge to 100 % this time" before going on battery.

**Settings...** opens a small window:

![Settings](images/mac-settings.png)

- **Language**: automatic (the system's), English or French. The app starts again in the new language.
- **The alarm** and its margin, and a sound when the battery is full.
- **Opening at logon**, in the menu bar (Mac) or the notification area (Windows).
- On Lenovo IdeaPad and Legion laptops, **the battery saver**: stop charging at 60, 70 or 80 % on mains.
- On Windows, **Power settings...**: what a calibration changes for its duration.
- **The updates** (section 6), and the full version number at the bottom.

## 4. Calibrate

![Calibration window](images/mac-calibration.png)

The calibration measures how much energy your battery really holds and the voltage at which it runs out. Do it once,
then again after some months or after a battery change.

1. Click Calibrate..., then "Start the calibration".
2. The window waits until the battery is full (or "Start now" to skip that wait: the run then counts for the curve, not
   for the capacity).
3. Unplug and use the machine normally until the battery is empty: the laptop switches off (Windows) or goes to sleep by
   itself (Mac). Keep the calibration window open, behind the others if you like; the app keeps the machine from
   sleeping while it is idle.
4. Plug the charger in and start the machine again: the window shows the result, and the charge that follows teaches the
   charge efficiency and the charge curves.

Closing the window stops the calibration; nothing is saved. Each calibration adds to the earlier ones, recent ones
weighing more. On a Mac, a discharge from full down to macOS's low-battery sleep counts as a calibration by itself.

**After that, the app keeps learning on its own:** every discharge corrects the capacity as the battery wears, a
discharge that starts from a full battery refines the shape of the voltage curve, and every recharge refines the charge
curves and the time to full. [How it works](HOW-IT-WORKS.md) explains it with figures.

## 5. The curves

Details > Curves... opens a window with one chart at a time, chosen in the list at the top. A few lines under each
chart say how to read it.

### The battery

![Battery chart](images/mac-battery-chart.png)

Horizontally, the energy in the battery, from 0 at the cut-off to full.

- **Vertically on the left**: the voltage during a discharge (black), the curve the app reads the energy left from, and
  the voltage during a charge (red). The gap between the two comes from the internal resistance: energy lost as heat.
- **Vertically on the right, dashed**: the charge power, current times voltage.
- **Vertically on the far right, dotted**: the charge current, flat while the charger gives all it can (fast charge),
  falling as the battery fills.

Each curve is the mean of what the app measured on your battery.

The **vertical line** marks the battery now, with its energy and voltage. The dots on it are the values measured at this
moment: the voltage, and during a charge the power and the current too. They need not fall on the curves: a dot above or
below shows how far this moment is from the mean.

### A day

![Day chart](images/windows-day-chart.png)

The day as the app measured it (here on Windows): the voltage on the left, the power drawn from the battery and the
charge power on the right. There is no line while the machine slept or was off: nothing is known meanwhile.

## 6. Updates

At the bottom of Settings...:

- **Check for updates every day (GitHub)**: once a day the app asks this project's GitHub page for its newest release,
  and says under the buttons whether a newer version is out.
- **Install them automatically**: a newer version found is then downloaded and installed by itself, and the app starts
  again (hidden if it was hidden).
- **Check now** asks at once; **Install vN** appears when a newer version is out.

Both boxes are off at first: until you tick one or click Check now, the app makes no network request at all. Each
download is checked against the release's `SHA256SUMS` before anything is replaced, the calibrations and the learning
are kept, and nothing installs during a calibration. A version built from the source ("dev") is never replaced. On a
Mac the app must sit in a folder you can write to (Applications, on an administrator account); otherwise the button is
"Download vN" and opens the release page.

## 7. Questions

- **The app and the system's percentage disagree.** Expected on a worn battery: that is the point of the app. The
  system's gauge often drifts; the app reads the voltage and power itself, against your calibration.
- **The level jumps right after unplugging.** It should not any more: for 8 minutes after an unplug (30 after a charge)
  the app counts down from the level it knew on mains while the voltage settles.
- **Where are my data?** Windows: `%LOCALAPPDATA%\BatteryMonitor`. Mac: `~/Library/Application Support/BatteryMonitor`.
  The calibrations, the learning and one log file per day (`logs/battery-yyyyMMdd.csv`) stay there. Updating or
  reinstalling the app never touches them.
- **Uninstall.** Windows: `uninstall.ps1` in the program folder; it asks before removing the data. Mac: in Settings...,
  untick "Open at login", quit the monitor, move the app to the Bin; remove the data folder if you will not reinstall.
