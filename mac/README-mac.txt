Battery monitor for Mac
=======================

What it does
------------
It shows the battery's voltage, current and power, the energy left (Wh), the share of the usable capacity and the
time left, all the time. It tells when the battery will be empty, and an alarm warns a few minutes before. With the
battery empty macOS puts the Mac to sleep on its own: the alarm leaves time to plug the charger in or save your work.

To do so it learns the battery: a calibration ("Calibrate..." button) records a full charge, then a full discharge
until that sleep. Every new calibration adds to the earlier ones and sharpens the estimate. Before the first
calibration the figures come from the macOS gauge.

Compatibility
-------------
macOS 10.15 (Catalina) or later, Intel or Apple silicon Macs. Nothing else to install. Tested on macOS 15 (Apple
silicon MacBook Air). Texts in English and French, following the macOS language.

Install
-------
1. Double-click the dmg file: a window opens with "Battery monitor" and the Applications folder.
2. Drag "Battery monitor" onto Applications, then eject the "BatteryMonitor" disk (in the Finder's sidebar).
3. Open it. The app is not signed by a developer registered with Apple, so macOS blocks it the first time:
   - macOS 15 and later: macOS says it cannot open it. Click "Done", then go to System Settings > Privacy & Security,
     scroll down to the message about "Battery monitor" and click "Open Anyway" (your password is asked).
   - macOS 14 and earlier: right click (or Control-click) the app > Open, then "Open" in the dialog.
   After that it opens normally.
4. Answer the question about opening it at each login.
No administrator rights needed.
Update: tick Details > Settings... > "Check for updates every day (GitHub)", then "Install them automatically" if you
like (both are off at first; each download is checked against the release's SHA256SUMS). By hand: quit the monitor
(right click its icon in the menu bar > Quit), then replace the app in Applications with the new one. The calibrations
are kept.

Use
---
The monitor lives in the menu bar, at the top of the screen: a battery icon filled to the level, green, orange or red
on battery, blue while charging. A click on the icon shows or hides the window; a right click opens the menu (Show,
Quit). The window's red button puts it away in the menu bar without stopping the monitor; the yellow one (Cmd-M)
minimises it into the Dock, and a click on the menu bar icon brings it back too. The window shows a battery, with a
lightning bolt while on mains, voltage, current and power, energy left and time left, then when it ends: "Full in
1 h 20, at 15:30" while charging, "Empty in 2 h 10, at 17:05" on battery. The voltage is always the battery's. On
mains, while charging, the current and power are the charge's; with the battery full or at rest the window shows what
the Mac draws, and "Details" what the charger gives and how it splits between the Mac and the battery (Apple silicon
Macs; Intel Macs show "battery at rest"). "Details" unfolds the rest: calibration, "Settings..." (language, alarm, full
charge sound, opening at login, updates) and "Curves..." (a day's voltage and power; discharge and charge voltage,
charge power and charge current by the energy in the battery, with a short explanation under each chart).
Calibration: allow a few hours. Just follow its window; it can be stopped at any time by closing it. While it runs the
monitor keeps the Mac from going to sleep when idle; do not close the lid. At the end macOS puts the Mac to sleep,
battery empty: plug the charger in and wake the Mac, the monitor finishes the calibration by itself. A discharge
started full and run without a sleep until macOS puts the Mac to sleep, battery empty, counts as a calibration too,
without the window: a note on the menu bar icon says so. Then let the Mac charge to full without unplugging it: that
charge learns the charge efficiency and the charge duration, hence the time to full shown later while charging. A
recharge started under 10 % and run to the end teaches it too, with no new calibration; unplugged before, it teaches
the part charged so far. Until then the time to full is macOS's own, marked "(macOS)", and "Details" says what is
missing (without a calibration, no time left on mains).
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
it does (capacity when new, cycles). Each figure is graded beside its good range; the verdict (good, tired, worn)
follows the worst of them. It is a hint: without the capacity of the battery when new, no exact percentage is
possible. The trend of these figures shows after a month of measurements.
If the Mac holds its battery at 80 % (optimised battery charging, charge limit), the charge step does not end: use the
full charge option of the macOS battery menu, or "Start now" (a partial calibration; the window says what it changes).

Uninstall
---------
In Details > Settings..., untick "Open at login", quit the monitor, then move the app to the Trash. The calibrations and
logs stay in the Library/Application Support/BatteryMonitor folder of your account; delete it if you do not reinstall.
