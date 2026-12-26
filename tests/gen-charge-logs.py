import datetime as dt, sys
E, EFF = 42.37, 0.85
def P(x): return 30.0 if x < 0.75 else max(2.0, 30 - 28 * (x - 0.75) / 0.25)
def run(name, day, x0, vbat, stop, after):
    t = dt.datetime(2026, 12, day, 10, 0, 0); out = ["time,voltage_V,discharge_W,charge_W,ac"]
    def w(v, pd, pc, ac):
        nonlocal t; out.append(f"{t:%H:%M:%S},{v:.3f},{pd:.2f},{pc:.2f},{ac}"); t += dt.timedelta(seconds=15)
    for i in range(24): w(vbat, 3.9, 0, 0)
    w(vbat, 0, 0, 1)                      # first mains sample reads no charge
    x = x0; ein = 0.0
    while x < stop:
        p = P(x); w(11.9 + 0.85 * x, 0, p, 1); x += EFF * p * 15 / 3600 / E; ein += p * 15 / 3600
    for kind, n, v, pd in after:
        for i in range(n): w(v, pd, 0, 1 if kind == "ac" else 0)
    open(f"{name}/battery-202612{day:02d}.csv", "w").write("\n".join(out) + "\n")
    print(name, "x0", x0, "end x", round(x, 3), "energy in", round(ein, 2), "Wh, minutes on mains", round(len(out) * 15 / 60))
import os
for d in "ABCD": os.makedirs(d, exist_ok=True)
run("A", 10, 0.071, 10.76, 0.999, [("ac", 12, 12.74, 0), ("bat", 20, 12.5, 5)])
run("B", 11, 0.071, 10.76, 0.80, [("ac", 40, 12.35, 0), ("bat", 20, 12.2, 5)])
run("C", 12, 0.071, 10.76, 0.60, [("bat", 120, 11.7, 20)])
run("D", 13, 0.624, 11.60, 0.999, [("ac", 12, 12.74, 0)])
