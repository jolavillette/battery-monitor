#!/bin/bash
# run-replay-win.sh <host> <data> <log> [<from>] [ps2] [cons=<level>] - one Windows replay (mk-replay-win.py) on <host>
# (ssh, cmd.exe), in %USERPROFILE%\bm-rp: data folder <data> (made afresh from pristine\, or from the data folder <from>
# when given, "-" for none), log src\<log>. ps2: the PowerShell 2.0 engine (Windows 7's). cons=80: a fake battery saver.
# The folder holds bm-replay.ps1, pristine\BatteryMonitor (calibration with battery id TEST) and src\ (the logs).
set -euo pipefail
host=$1 data=$2 log=$3 from=${4:--}; shift 3; [ $# -gt 0 ] && shift
ver=""; cons=""
for a in "$@"; do case $a in ps2) ver="-Version 2";; cons=*) cons="set \"BM_FAKECONS=${a#cons=}\" && ";; esac; done
src=pristine; [ "$from" != "-" ] && src=$from
ssh "$host" "cd bm-rp && (if exist $data rmdir /s /q $data) && xcopy /e /i /q $src $data >NUL && (if exist $data\\BatteryMonitor\\charge-state.json del $data\\BatteryMonitor\\charge-state.json) && set \"LOCALAPPDATA=%USERPROFILE%\\bm-rp\\$data\" && set \"BM_REPLAYLOG=%USERPROFILE%\\bm-rp\\src\\$log\" && ${cons}powershell $ver -NoProfile -ExecutionPolicy Bypass -File bm-replay.ps1 -UiTest -Lang fr" < /dev/null 2>&1 | tr -d '\r' | iconv -f cp850 -t utf-8 2>/dev/null || true
