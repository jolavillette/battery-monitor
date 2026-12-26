#!/usr/bin/env python3
# gen-discharge-logs.py <calibration.json> <outdir> - synthetic logs for the learning from every discharge.
# The simulated battery is the calibration's, worn: it holds S times the energy at each voltage (S = 0.90) and its
# internal resistance is R = 0.45 ohm (the calibration says 0.37). The load alternates 3 W and 10 W every 10 min.
#   E/battery-20261215.csv  full, unplugged, discharged to 40 % of its energy, plugged in again (an ordinary stay)
#   F/battery-20261216.csv  the same with a 30 min sleep in the middle (no samples: two stretches)
#   G/battery-20261203.csv  the same stay as E, for a calibration cancelled after it (state written by the test;
#                           in the past: a cancel reads the logs up to now)
#   I/battery-20261219.csv  the same stay as E unplugged while charging at 15 W (30 min to settle)
#   H/calibration-run.csv   (Mac; -win.csv: Windows) a calibration run of the calibration's own battery (S = 1) at the mean power, with a
#                           60 min pause on the charger at 20 Wh left that put 10 Wh back (gauge column rem_Wh)
#   J/battery-20261221.csv  full, unplugged, 4 W down to 35 %, then a charge to full: 2.4 A until 75 % of the battery,
#                           then the current falls (charge efficiency 0.90, as J/calibration.json, the calibration with
#                           charge_eff 0.90); expected: charge k 0.90, slow-down x about 0.78 (of the calibration's capacity)
#   L/battery-20261222.csv  the same from 5 %, the current falling from the start: x about 0.05 (kept: under 20 %)
import datetime as dt, json, os, sys
cal = json.load(open(sys.argv[1])); out = sys.argv[2]
curve = cal["curve"]; E0 = cal["energy_Wh"]; PM = cal["mean_W"]
S, R = 0.90, 0.45

def v_at(e):
    """Voltage at the mean power with e Wh left (the calibration's curve read backwards)."""
    if e >= curve[0][1]: return curve[0][0]
    for a, b in zip(curve, curve[1:]):
        if a[1] >= e >= b[1]:
            return b[0] if a[1] == b[1] else b[0] + (a[0] - b[0]) * (e - b[1]) / (a[1] - b[1])
    return curve[-1][0]

def stay(day, sleep_at=None, pre_pc=0.0):
    t = dt.datetime(2026, 12, day, 9, 0, 0); rows = ["time,voltage_V,discharge_W,charge_W,ac"]
    def w(v, pd, pc, ac):
        nonlocal t; rows.append(f"{t:%H:%M:%S},{v:.3f},{pd:.2f},{pc:.2f},{ac}"); t += dt.timedelta(seconds=15)
    for i in range(8): w(12.72, 0, pre_pc, 1)
    e = S * E0; k = 0; slept = False; meas = 0.0
    while e > 0.40 * S * E0:
        p = 3.0 if (k // 40) % 2 == 0 else 10.0
        vm = v_at(e / S); v = vm - R * (p - PM) / vm
        w(v, p, 0, 0); e -= p * 15 / 3600; meas += p * 15 / 3600; k += 1
        if sleep_at and not slept and e < sleep_at * S * E0:
            t += dt.timedelta(minutes=30); e -= 0.3; slept = True   # asleep: 0.3 Wh, no samples
    for i in range(8): w(12.2, 0, 20.0, 1)
    return rows, meas

for d in "EFGH": os.makedirs(f"{out}/{d}", exist_ok=True)
r, m = stay(15); open(f"{out}/E/battery-20261215.csv", "w").write("\n".join(r) + "\n"); print("E", len(r), "lines, measured", round(m, 2), "Wh")
r, m = stay(16, 0.7); open(f"{out}/F/battery-20261216.csv", "w").write("\n".join(r) + "\n"); print("F", len(r), "lines, measured", round(m, 2), "Wh")
r, m = stay(3); open(f"{out}/G/battery-20261203.csv", "w").write("\n".join(r) + "\n"); print("G", len(r), "lines")
os.makedirs(f"{out}/I", exist_ok=True)
r, m = stay(19, None, 15.0); open(f"{out}/I/battery-20261219.csv", "w").write("\n".join(r) + "\n"); print("I", len(r), "lines")

# H: calibration run, battery = the calibration's (S = 1), constant mean power, pause with 10 Wh put back.
t = dt.datetime(2026, 12, 1, 9, 0, 0); rows = ["time,voltage_V,discharge_W,rem_Wh,pct"]; e = E0; paused = False; given = 0.0
while e > 0.05:
    rows.append(f"{t:%Y-%m-%d %H:%M:%S},{v_at(e):.3f},{PM:.2f},{e:.3f},{100 * e / E0:.0f}"); t += dt.timedelta(seconds=15)
    e -= PM * 15 / 3600; given += PM * 15 / 3600
    if not paused and e < 20: t += dt.timedelta(minutes=60); e += 10; paused = True
rows.append(f"{t:%Y-%m-%d %H:%M:%S},{curve[-1][0]:.3f},{PM:.2f},0.000,0")
open(f"{out}/H/calibration-run.csv", "w").write("\n".join(rows) + "\n")
win = ["time,voltage_V,discharge_W,rem_Wh"] + [",".join(r.split(",")[:4]) for r in rows[1:]]   # the Windows run file: no pct
open(f"{out}/H/calibration-run-win.csv", "w").write("\r\n".join(win) + "\r\n")
print("H", len(rows), "lines, given", round(given, 2), "Wh, capacity", E0, "Wh, start", rows[1][:19], "end", rows[-1][:19])

# J, L: a stay on battery at 4 W, then a charge to full with efficiency EFF. CC at 2.4 A until share xs of the worn
# battery, then the current falls in proportion to the energy still missing, until under 0.3 W; then the charger stops.
EFF = 0.90
def charge_day(day, low, xs, hour):
    t = dt.datetime(2026, 12, day, hour, 0, 0); rows = ["time,voltage_V,discharge_W,charge_W,ac"]
    def w(v, pd, pc, ac):
        nonlocal t; rows.append(f"{t:%H:%M:%S},{v:.3f},{pd:.2f},{pc:.2f},{ac}"); t += dt.timedelta(seconds=15)
    for i in range(8): w(12.72, 0, 0, 1)
    e = S * E0
    while e > low * S * E0:
        vm = v_at(e / S); w(vm - R * (4.0 - PM) / vm, 4.0, 0, 0); e -= 4.0 * 15 / 3600
    ein = 0.0; full = S * E0; esw = None
    while True:
        if e < xs * full: v = 12.2 + 0.6 * e / full; p = 2.4 * v
        else:
            if esw is None: esw = e; psw = 2.4 * (12.2 + 0.6 * e / full)
            v = 12.83; p = psw * (full - e) / (full - esw)
        if p < 0.3: break
        w(v, 0, p, 1); e += EFF * p * 15 / 3600; ein += p * 15 / 3600
    for i in range(8): w(12.72, 0, 0, 1)
    return rows, ein, e
for d, day, low, xs, hour in (("J", 21, 0.35, 0.75, 9), ("L", 22, 0.05, 0.0, 3)):
    os.makedirs(f"{out}/{d}", exist_ok=True)
    r, ein, e = charge_day(day, low, xs, hour); assert r[-1] > r[1], "the day must not wrap past midnight"; open(f"{out}/{d}/battery-202612{day}.csv", "w").write("\n".join(r) + "\n")
    print(d, len(r), "lines, charge in", round(ein, 2), "Wh, stored", round(EFF * ein, 2), "Wh, battery at the end", round(e, 2), "of", round(S * E0, 2))
c2 = dict(cal); c2["charge_eff"] = EFF
for d in "JL": json.dump(c2, open(f"{out}/{d}/calibration.json", "w"), indent=2)
