#!/bin/zsh
# t-health.sh - runs on the Mac, in ~/bm-dev, with the test binary ./bm (swiftc -O BatteryMonitor.swift -o bm).
# Replays of synthetic logs (J, L, E: tests/gen-discharge-logs.py) and a start-up scan of a copy of the user's real data
# (battery id renamed FAKE), each in its own data folder; prints the lines that matter. Needs ~/bm-dev/seg2 with
# cal.json (tests/mac/fixture-cal-mac-20261207.json), calJ.json (tests/mac/fixture-calJ.json), the E, J and L logs
# (battery-20261215/21/22.csv from gen-discharge-logs.py) and rp-20261208.csv (any day log of the Mac, the replay
# that drives the realscan). Expected results: DEVELOPMENT.md, "Tests".
cd ~/bm-dev; G=seg2
run() { local name=$1 log=$2 cal=$3; rm -rf data-$name; mkdir -p data-$name; cp $cal data-$name/calibration.json; echo "== $name"
  BM_DIR=$PWD/data-$name BM_FAKE="12.6,0,1,100" ./bm --replay $G/$log --lang fr | grep -E "^(discharges|charges|health|in use|auto calibration|curves rebuilt|charge currents|history duplicates|top runs)"; cat data-$name/errors.log 2>/dev/null; true }
run J battery-20261221.csv $G/calJ.json
run L battery-20261222.csv $G/calJ.json
run E battery-20261215.csv $G/cal.json
R=data-realscan; S=~/Library/Application\ Support/BatteryMonitor; rm -rf $R; mkdir -p $R/logs
for f in calibration.json calibration-history.json discharge-learning.json; do [ -f "$S/$f" ] && sed 's/F5D114100N6PJYVA0/FAKE/g' "$S/$f" > $R/$f; done
cp "$S"/calibration-run-2*.csv $R/ 2>/dev/null; cp "$S"/logs/*.csv $R/logs/
echo "== realscan"; BM_DIR=$PWD/$R BM_FAKE="12.6,0,1,100" ./bm --replay $G/rp-20261208.csv --lang fr | grep -E "^(discharges|charges|health|in use|auto calibration|curves rebuilt|charge currents|history duplicates|top runs)"; cat $R/errors.log 2>/dev/null; true
