#!/bin/zsh
# Removes snapdot's launch agents and binaries. Keeps your settings, Keychain items and the repository.
for job in backup menubar; do
  label=io.github.melihsd.snapdot.$job
  launchctl bootout gui/$UID/$label 2>/dev/null
  rm -f ~/Library/LaunchAgents/$label.plist
done
rm -f ~/.local/bin/snapdot ~/.local/bin/snapdot-backup
print "Removed. Settings are still in ~/.config/snapdot, state in ~/.local/state/snapdot."
print "To remove the stored passwords as well:"
print "  security delete-generic-password -s snapdot-repo"
print "  security delete-generic-password -s snapdot-rest"
