#!/bin/zsh
# Builds Snapdot from source and installs it for the current user (no sudo needed).
# With Homebrew instead: brew install melihsd/tap/snapdot && snapdot install-agents
set -euo pipefail
cd "${0:A:h}/.."

[[ -x /opt/homebrew/bin/restic || -x /usr/local/bin/restic ]] || { print "restic not found. Install it first: brew install restic"; exit 1; }
command -v swift >/dev/null || { print "Swift not found. Install the Xcode Command Line Tools: xcode-select --install"; exit 1; }

swift build -c release
BIN=~/.local/bin CONF=~/.config/snapdot
mkdir -p $BIN $CONF ~/Library/Logs
install -m 755 .build/release/snapdot $BIN/snapdot
install -m 755 scripts/snapdot-backup.sh $BIN/snapdot-backup
[[ -f $CONF/excludes ]] || cp examples/excludes $CONF/excludes
$BIN/snapdot install-agents
