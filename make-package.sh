#!/bin/bash
# make-package.sh - builds dist/BatteryMonitor-win-<version>.zip, the installable Windows package of the battery monitor.
# Version: date-<commits>-g<commit> of this repository, "-dirty" if the packaged files differ from that commit ("dev"
# outside a git checkout). Windows files get CRLF line ends, and UTF-8 with BOM where Windows PowerShell 5.1 and
# Notepad need it to read accents.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
files="battery-monitor.ps1 start.vbs battery.ico package/install.ps1 package/uninstall.ps1 package/install.cmd package/LISEZMOI.txt package/README.txt"
if git -C "$here" rev-parse --git-dir >/dev/null 2>&1; then
  hash=$(git -C "$here" rev-parse --short HEAD); count=$(git -C "$here" rev-list --count HEAD); dirty=""
  for f in $files; do
    if ! git -C "$here" diff --quiet HEAD -- "$f" 2>/dev/null || [ -z "$(git -C "$here" ls-files -- "$f")" ]; then dirty="-dirty"; fi
  done
  version="$(date +%Y%m%d)-${count}-g${hash}${dirty}"
else
  version="$(date +%Y%m%d)-dev"
fi
out="$here/dist/BatteryMonitor-win-$version"
rm -rf "$out" "$out.zip"; mkdir -p "$out"
python3 - "$here" "$out" "$version" $files <<'PY'
import os, sys, zipfile
here, out, version, files = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4:]
for f in files:
    data = open(os.path.join(here, f), 'rb').read()
    name = os.path.basename(f)
    if not name.endswith('.ico'):
        text = data.decode('utf-8-sig').replace('\r\n', '\n')
        if name == 'battery-monitor.ps1':
            assert text.count("$AppVersion = 'dev'") == 1
            text = text.replace("$AppVersion = 'dev'", "$AppVersion = '%s'" % version)
        text = text.replace('\n', '\r\n')
        bom = name.endswith(('.ps1', '.txt'))
        data = (b'\xef\xbb\xbf' if bom else b'') + text.encode('utf-8' if bom else 'ascii')
    open(os.path.join(out, name), 'wb').write(data)
open(os.path.join(out, 'VERSION.txt'), 'wb').write(('Battery monitor / Moniteur de batterie ' + version + '\r\n').encode('ascii'))
z = zipfile.ZipFile(out + '.zip', 'w', zipfile.ZIP_DEFLATED)
for name in sorted(os.listdir(out)):
    z.write(os.path.join(out, name), 'BatteryMonitor-%s/%s' % (version, name))
z.close()
PY
echo "$out.zip"
