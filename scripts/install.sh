#!/bin/zsh
# Builds restic-glyph and installs it for the current user (no sudo needed).
set -euo pipefail
cd "${0:A:h}/.."

[[ -x /opt/homebrew/bin/restic || -x /usr/local/bin/restic ]] || { print "restic not found. Install it first: brew install restic"; exit 1; }
command -v swift >/dev/null || { print "Swift not found. Install the Xcode Command Line Tools: xcode-select --install"; exit 1; }

swift build -c release
BIN=~/.local/bin AGENTS=~/Library/LaunchAgents CONF=~/.config/restic-glyph
mkdir -p $BIN $AGENTS $CONF ~/Library/Logs
install -m 755 .build/release/restic-glyph $BIN/restic-glyph
install -m 755 scripts/restic-glyph-backup.sh $BIN/restic-glyph-backup
[[ -f $CONF/excludes ]] || cp examples/excludes $CONF/excludes

LOG=~/Library/Logs/restic-glyph.log
cat > $AGENTS/io.github.melihsd.restic-glyph.backup.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>io.github.melihsd.restic-glyph.backup</string>
  <key>ProgramArguments</key><array><string>/bin/zsh</string><string>$BIN/restic-glyph-backup</string></array>
  <key>StartInterval</key><integer>7200</integer>
  <key>RunAtLoad</key><true/>
  <key>LowPriorityIO</key><true/>
  <key>Nice</key><integer>10</integer>
  <key>StandardOutPath</key><string>$LOG</string>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
EOF
cat > $AGENTS/io.github.melihsd.restic-glyph.menubar.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>io.github.melihsd.restic-glyph.menubar</string>
  <key>ProgramArguments</key><array><string>$BIN/restic-glyph</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
EOF

# Already loaded jobs are kept, so an update never kills a running backup;
# the menu bar app is restarted to pick up the new binary.
for job in backup menubar; do
  label=io.github.melihsd.restic-glyph.$job
  if launchctl print gui/$UID/$label >/dev/null 2>&1; then
    [[ $job == menubar ]] && launchctl kickstart -k gui/$UID/$label
  else
    launchctl bootstrap gui/$UID $AGENTS/$label.plist
  fi
done
print "Installed. Click the LED bar in the menu bar → Settings to connect your repository."
