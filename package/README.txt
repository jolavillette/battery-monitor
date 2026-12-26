Battery monitor
===============

What it does
------------
It shows the battery's voltage, current and power, the energy left (Wh), the share of the usable capacity and the
time left, all the time. It tells when the battery will cut the power, and an alarm warns a few minutes before. It
is made for laptops whose Windows percentage cannot be trusted (a worn battery that cuts at 15 %, for example).

To do so it learns the battery: a calibration ("Calibrate..." button) records a full charge, then a full discharge
until the cut. Every new calibration adds to the earlier ones and sharpens the estimate. Before the first
calibration the figures come from the Windows gauge.

Compatibility
-------------
Windows 7, 8.1, 10 and 11, 32-bit, 64-bit or ARM (it runs on Windows PowerShell, which comes with Windows: 2.0 on
Windows 7, 5.1 on Windows 10 and 11). Nothing else to install. Tested on Windows 10 22H2, and with the PowerShell 2.0
engine of Windows 7 on the same laptop. For Macs, a separate package (BatteryMonitor-mac). No Linux version.
The laptop's battery must report its voltage and power (nearly all do). On a laptop with two batteries only the
first one is read. Texts in English and French.

Install
-------
1. Unzip the file (right click > Extract all).
2. Double-click install.cmd. If Windows shows "Windows protected your PC", click "More info" then "Run anyway".
3. Answer the question about starting at logon.
No administrator rights needed. The program goes to %LOCALAPPDATA%\Programs\BatteryMonitor, with a shortcut in the
Start menu and on the desktop. Running install.cmd of a newer version updates it and keeps everything learned.
Or let the monitor do it: Details > Settings... > "Check for updates every day (GitHub)", then "Install them
automatically" if you like. Both are off at first; each download is checked against the release's SHA256SUMS.

Use
---
Minimising the window puts it in the taskbar; a click on the battery icon next to the clock (notification area) hides
the window or brings it back. The close box quits the monitor. The window shows a battery, with a lightning bolt while
on mains, voltage, current and power, energy left and time left, then when it ends: "Full in 1 h 20, at 15:30" while
charging, "Empty in 2 h 10, at 17:05" on battery. On mains Windows gives only the battery's charge, not what the
laptop draws: with the battery full or held at the chosen level, the window shows its voltage and "battery at rest".
"Details" unfolds the rest: calibration, "Settings..." (language, alarm, start at logon, updates) and "Curves..." (a
day's voltage and power; discharge and charge voltage, charge power and charge current by the energy in the battery,
with a short explanation under each chart).
Battery saver (Lenovo IdeaPad and Legion laptops): on mains, the monitor can stop charging at 60, 70 or 80 %; the laptop
runs on mains and the battery wears more slowly (60 % is best, 80 % a good compromise that leaves more time on battery).
It offers it once the battery has stayed full for 2 hours on mains; the setting is in Settings..., and "Charge to 100 %
this time" under Details before going on battery. It uses the same driver as Lenovo Vantage. At 70 and 80 % the monitor
itself stops the charge: while it is closed, the battery stays where it is. Other laptops do not have this setting.
Calibration: allow a few hours. Just follow its window; it can be stopped at any time by closing it. At the end,
let the laptop charge to full without unplugging it: that charge learns the charge efficiency and
the charge duration, hence the time to full shown later while charging. A recharge started under 10 % and run to the
end (or to the battery saver's level) teaches it too, with no new calibration; unplugged before, it teaches the part
charged so far. While nothing is learned, "Details" says so: without a calibration, no time to full and no time left
on mains.
Every discharge on battery teaches too, even short or interrupted (a cancelled calibration included): the battery's
internal resistance and, once calibrated, the energy it really gives between two voltages. Once these discharges cover
30 % of the capacity in all, the usable capacity follows the battery's wear, and "Details" says from how many
discharges. A discharge at a high power, or right after a charge, teaches the resistance only. A new calibration is
then only needed to measure the battery's end again.
A charge run to full teaches too. It shows how far the fast charge goes: the charger keeps its current until the
battery's voltage reaches its limit, then the current falls to the end. The higher the internal resistance, the sooner
that comes: at 70 to 85 % for a battery in good shape. Once the charge efficiency is learned, it also checks the wear,
apart from the discharges: the energy put in, times the efficiency, against what was missing at the plug-in according
to the voltage. That check needs a charge started at 60 % or less, plugged in after at least 8 minutes on battery (30
right after a charge), at a moderate power. "Details" then says from how many discharges and charges the capacity is
corrected.
"Details" also gives the battery's health, from these measurements: the charge efficiency (90 % or more in good shape,
it drops with wear), how far the fast charge goes, the internal resistance, and what the battery says of itself when
it does (capacity when new; cycles, if Windows gives them). Each figure is graded beside its good range; the verdict
(good, tired, worn) follows the worst of them. It is a hint: without the capacity of the battery when new, no exact
percentage is possible. The trend of these figures shows after a month of measurements.
A charge stopped at the battery saver's level does not reach full: "Charge to 100 % this time" lets it teach.
If the first charge never ends, "Start now" starts the calibration without waiting for a full battery. The window
then says what it changes: capacity worked out from the Windows percentage, levels above the starting point not told
apart, charge efficiency not learned. A later full calibration corrects all this.

Uninstall
---------
Uninstalling gives normal charging back if the battery saver was on.
Start menu > "Battery monitor - uninstall". The calibrations stay in %LOCALAPPDATA%\BatteryMonitor unless you ask
to delete them.
