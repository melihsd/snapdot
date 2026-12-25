#!/bin/zsh
# Builds Snapdot from source and installs it for the current user (no sudo needed):
# ~/Applications/Snapdot.app, with `snapdot` and `snapdot-backup` linked into ~/.local/bin.
# With Homebrew instead: brew install melihsd/tap/snapdot && snapdot
set -euo pipefail
cd "${0:A:h}/.."

[[ -x /opt/homebrew/bin/restic || -x /usr/local/bin/restic ]] || { print "restic not found. Install it first: brew install restic"; exit 1; }
command -v swift >/dev/null || { print "Swift not found. Install the Xcode Command Line Tools: xcode-select --install"; exit 1; }

swift build -c release
version=$(.build/release/snapdot --version | awk '{print $2}')
mkdir -p ~/Applications ~/.local/bin ~/.config/snapdot ~/Library/Logs
app=$(scripts/make-app.sh ~/Applications "$version")
ln -sf "$app/Contents/MacOS/snapdot" ~/.local/bin/snapdot
ln -sf "$app/Contents/Resources/snapdot-backup" ~/.local/bin/snapdot-backup
[[ -f ~/.config/snapdot/excludes ]] || cp examples/excludes ~/.config/snapdot/excludes
"$app/Contents/MacOS/snapdot" install-agents
