#!/bin/zsh
# Removes restic-glyph's launch agents and binaries. Keeps your settings, Keychain items and the repository.
for job in backup menubar; do
  label=io.github.melihsd.restic-glyph.$job
  launchctl bootout gui/$UID/$label 2>/dev/null
  rm -f ~/Library/LaunchAgents/$label.plist
done
rm -f ~/.local/bin/restic-glyph ~/.local/bin/restic-glyph-backup
print "Removed. Settings are still in ~/.config/restic-glyph, state in ~/.local/state/restic-glyph."
print "To remove the stored passwords as well:"
print "  security delete-generic-password -s restic-glyph-repo"
print "  security delete-generic-password -s restic-glyph-rest"
