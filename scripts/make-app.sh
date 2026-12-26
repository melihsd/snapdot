#!/bin/zsh
# Packages the built binary and the backup runner as Snapdot.app in the given folder.
# A real app bundle is needed so macOS can ask for (and remember) Local Network access;
# a bare executable is blocked from the home network without ever being asked.
# Usage: scripts/make-app.sh <destination folder> <version>
set -euo pipefail
cd "${0:A:h}/.."
dest=$1 version=$2
app=$dest/Snapdot.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 .build/release/snapdot "$app/Contents/MacOS/snapdot"
# scripts belong in Resources: everything in MacOS must be signed code
install -m 755 scripts/snapdot-backup.sh "$app/Contents/Resources/snapdot-backup"
install -m 644 assets/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>io.github.melihsd.snapdot</string>
  <key>CFBundleName</key><string>Snapdot</string>
  <key>CFBundleDisplayName</key><string>Snapdot</string>
  <key>CFBundleExecutable</key><string>snapdot</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSLocalNetworkUsageDescription</key>
  <string>Snapdot checks whether your backup server on the home network answers and backs up to it directly.</string>
</dict>
</plist>
EOF
# ad-hoc signature: gives the app a stable identity on this Mac (no Apple developer account needed)
codesign --force --sign - --identifier io.github.melihsd.snapdot "$app"
print -r -- "$app"
