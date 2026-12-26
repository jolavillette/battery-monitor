#!/bin/bash
# make-app.sh - builds dist/BatteryMonitor-mac-<version>.dmg, the Mac package of the battery monitor. Run it on a Mac with
# the Xcode command line tools (xcode-select --install). Version: date-<commits>-g<commit> of this repository, "-dirty"
# if the packaged files differ from that commit ("dev" outside a git checkout); BM_VERSION=<version> sets it instead (a
# build from an exported copy of a commit).
# A universal binary (arm64 from macOS 11, x86_64 from macOS 10.15, where the Swift runtime is part of the system), the
# app bundle with its icon and its French and English names, an ad hoc signature (Apple silicon runs nothing unsigned;
# without a Developer ID, Gatekeeper asks once, see mac/LISEZMOI-mac.txt), then a compressed read-only disk image: the
# app, a link to /Applications to drag it onto, the readmes and VERSION.txt.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
[ "$(uname -s)" = Darwin ] || { echo "make-app.sh runs on a Mac" >&2; exit 1; }
files="mac/BatteryMonitor.swift mac/LISEZMOI-mac.txt mac/README-mac.txt make-app.sh"
if [ -n "${BM_VERSION:-}" ]; then
  version=$BM_VERSION
elif git -C "$here" rev-parse --git-dir >/dev/null 2>&1; then
  hash=$(git -C "$here" rev-parse --short HEAD); count=$(git -C "$here" rev-list --count HEAD); dirty=""
  for f in $files; do
    if ! git -C "$here" diff --quiet HEAD -- "$f" 2>/dev/null || [ -z "$(git -C "$here" ls-files -- "$f")" ]; then dirty="-dirty"; fi
  done
  version="$(date +%Y%m%d)-${count}-g${hash}${dirty}"
else
  version="$(date +%Y%m%d)-dev"
fi
name="BatteryMonitor-mac-$version"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
grep -c 'let AppVersion = "dev"' "$here/mac/BatteryMonitor.swift" | grep -qx 1
sed "s/let AppVersion = \"dev\"/let AppVersion = \"$version\"/" "$here/mac/BatteryMonitor.swift" > "$work/BatteryMonitor.swift"
cd "$work"
swiftc -O -target arm64-apple-macos11 BatteryMonitor.swift -o bm-arm64
swiftc -O -target x86_64-apple-macos10.15 BatteryMonitor.swift -o bm-x86_64
app="$name/BatteryMonitor.app"; mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/en.lproj" "$app/Contents/Resources/fr.lproj"
lipo -create bm-arm64 bm-x86_64 -output "$app/Contents/MacOS/BatteryMonitor"
./bm-arm64 --icons BatteryMonitor.iconset && iconutil -c icns BatteryMonitor.iconset -o "$app/Contents/Resources/BatteryMonitor.icns"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>BatteryMonitor</string>
  <key>CFBundleIdentifier</key><string>net.batterymonitor.app</string>
  <key>CFBundleName</key><string>BatteryMonitor</string>
  <key>CFBundleDisplayName</key><string>Battery monitor</string>
  <key>CFBundleIconFile</key><string>BatteryMonitor</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>fr</string></array>
  <key>LSHasLocalizedDisplayName</key><true/>
  <key>LSMinimumSystemVersion</key><string>10.15</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
printf '"CFBundleDisplayName" = "Battery monitor";\n"CFBundleName" = "Battery monitor";\n' > "$app/Contents/Resources/en.lproj/InfoPlist.strings"
printf '"CFBundleDisplayName" = "Moniteur de batterie";\n"CFBundleName" = "Moniteur de batterie";\n' > "$app/Contents/Resources/fr.lproj/InfoPlist.strings"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
cp "$here/mac/LISEZMOI-mac.txt" "$name/LISEZMOI.txt"; cp "$here/mac/README-mac.txt" "$name/README.txt"
printf 'Battery monitor / Moniteur de batterie %s (macOS)\n' "$version" > "$name/VERSION.txt"
ln -s /Applications "$name/Applications"
hdiutil create -quiet -volname "BatteryMonitor $version" -srcfolder "$name" -ov -format UDZO "$name.dmg"
hdiutil verify -quiet "$name.dmg"
mkdir -p "$here/dist"; cp "$name.dmg" "$here/dist/"
echo "$here/dist/$name.dmg"
