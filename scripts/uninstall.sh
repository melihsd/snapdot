#!/bin/zsh
# Removes Snapdot's background jobs and the binaries installed by install.sh.
# Keeps your settings, Keychain items and the repository.
~/.local/bin/snapdot uninstall-agents 2>/dev/null || true
rm -f ~/.local/bin/snapdot ~/.local/bin/snapdot-backup
print "To remove the stored passwords as well:"
print "  security delete-generic-password -s snapdot-repo"
print "  security delete-generic-password -s snapdot-rest"
