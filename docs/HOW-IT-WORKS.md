# How it works

Why a battery monitor that reads the voltage itself, and how it turns a voltage into an energy left and a time left.
For the code behind each step, see [DEVELOPMENT.md](../DEVELOPMENT.md), section 5.

## 1. The voltage tells the energy left

A lithium battery's voltage falls as it empties. Once you know, for *your* battery, which voltage goes with which
energy left, a voltage reading gives the energy left. The calibration records that relation over one full discharge:

![Discharge curve](images/discharge-curve.png)

The time left is then the energy left divided by the present power. Near the end, where the curve drops fast, the app
also uses how fast the voltage is falling.

## 2. The load moves the voltage: the app corrects it

Under a heavy load the voltage sags at once, by the battery's internal resistance times the current, and comes back
when the load drops. Read as it is, the energy left would jump with every load change. The app moves each reading to
the calibration's mean power, with the internal resistance it measured from the load steps:

![Voltage under load](images/voltage-under-load.png)

The same correction is applied when the curve is built from a calibration, so that a heavy moment during the
calibration does not bend the curve. Right after an unplug the voltage has not settled yet: for 8 minutes (30 after a
charge) the app counts down from the level it knew on mains instead.

## 3. A recharge has two phases

While charging, the charger first gives its full current: the voltage rises slowly ("fast charge"). Near full, the
voltage reaches its limit, the charger holds it there and the current falls. Where that fall starts tells the battery's
health: a battery in good shape keeps the full current to 70-85 %; a worn one, with a high internal resistance, reaches
the voltage limit much earlier.

![Charge phases](images/charge-phases.png)

The app learns the charge power, current and voltage along the energy stored. The time to full comes from that learned
power.

## 4. What the app learns, and from what

```mermaid
flowchart LR
  cal["Calibration<br/>one full discharge"] --> hist[("History of<br/>calibrations")]
  top["Discharge that starts full<br/>(stops anywhere)"] -->|"shape of the top of the curve<br/>half weight"| hist
  hist --> curve["Combined curve<br/>voltage to energy left"]
  dis["Every discharge"] -->|"correction of the capacity<br/>as the battery wears"| curve
  curve --> est["Energy left<br/>time left, alarm"]
  rech["Every recharge"] --> prof["Charge curves<br/>power, current, voltage"]
  prof --> full["Time to full<br/>fast charge up to"]
  rech -->|"charge efficiency<br/>(from under 10 %)"| health["Health report"]
  curve --> health
```

- **Calibrations** give the curve and the usable capacity. Several calibrations are averaged; a calibration's weight
  halves every 60 days, since the battery ages.
- **Every discharge** compares the energy the battery really gave with what the curve predicted, and corrects the
  capacity in use.
- **A discharge that starts from a full battery** gives the true shape of the top of the curve, down to where it stopped,
  without a full calibration.
- **Every recharge** (with at least 10 % left to fill) refines the charge curves. A recharge from under 10 % also measures
  the charge efficiency.
- On a Mac, a discharge from full down to macOS's low-battery sleep counts as a full calibration.

## 5. Why not the system's percentage?

The system's gauge is an estimate kept inside the battery, and on a worn battery it drifts: it can show 20 % when the
battery is about to cut, or stay at 100 % for a long time. Battery monitor uses only the voltage and the power, which the
battery measures directly, against measurements made on your own battery.
