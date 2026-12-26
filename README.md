# Snapdot

Hands-off [restic](https://restic.net) backups for macOS, with an LED dot-matrix status in the menu bar.

```sh
brew install melihsd/tap/snapdot && snapdot
```

**[Website](https://melihsd.github.io/snapdot/)** · **[Install](#install)** · **[Releases](https://github.com/melihsd/snapdot/releases/latest)** · [restic](https://restic.net)

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-111?logo=apple) ![License: MIT](https://img.shields.io/badge/license-MIT-111) ![Built on restic](https://img.shields.io/badge/built%20on-restic-d71921)

<p>
  <img src="docs/shots/menubar.png" width="300" alt="Snapdot in the menu bar">
  <img src="docs/menu-running-dark.png" width="300" alt="Menu while a backup runs">
</p>

- **Runs by itself.** Pick how often – every hour, every 4 hours, twice a day, daily or weekly – and the settings show when the next backup is due. History is one choice (1 week to 2 years); older backups are thinned out automatically. A launchd job checks every 30 minutes and backs up only when your server is reachable (and, if you like, only on the power adapter). Interrupted runs simply continue next time (restic deduplicates).
- **Status at a glance.** A tiny 6 × 3 LED bar in the menu bar: it fills while a backup runs (a light sweeps across, the head LED pulses red), sits full after a backup and drains over three days, and blinks red when something failed.
- **A proper menu.** Full LED panel with dot-matrix readout (`42%`, `7H`, `2D`, `ERR`), progress, transferred size, files, time remaining, target.
- **Several addresses, one repository.** Add e.g. your home network address first and an internet or Tailscale address second; Snapdot uses the first that answers and shows the route (LAN, Tailscale, Internet) in the menu, settings and log. Each address shows a live ✓ / ✕; while a backup runs over the internet or Tailscale, the top-right LED of the bar turns orange. Rename the server in the sidebar with a double-click.
- **Mirrors.** Add further servers with the *Add mirror* button in the settings toolbar: after every backup to the main server, Snapdot copies the new snapshots there with `restic copy` (same snapshots, read once, same history rules). Each mirror has its own page with an LED and status; if one is down (copy failed or none for 3 days), the bottom-right LED in the menu bar turns red. Rename servers in the sidebar by double-clicking.
- **Smart excludes.** One switch skips what apps mark as not needed for backups (the marker Time Machine uses, detected once a day). Further switches for macOS and Windows clutter, developer build output, and one per media app – Ableton Live, Pro Tools, DaVinci Resolve, Premiere Pro & After Effects, Final Cut Pro, Lightroom Classic, Reaper, Cubase & Nuendo, Audition – plus a field for your own patterns.
- **Settings window in Finder style.** Your server and its mirrors are listed under *Locations* like attached drives, each with a live LED where Finder shows the eject button. Password show and renew behind Touch ID; a typed password is only saved if it opens the repository.
- **Browse and restore.** A Restore page with a folder tree of any snapshot (loaded as you expand), search by name, multi-select, and *Restore to …* or *Restore to Downloads*. Items land directly in the target folder, and existing files are never overwritten – on a name clash the restore goes into a new folder.
- **Readable log.** Every run as a section with result and duration, monospaced timecodes, filter by warnings or errors, full-text search, identical file problems collapsed into one row (e.g. "116 × Only in iCloud"), right-click to copy or reveal a file.
- **iCloud Drive aware.** Files that exist only in iCloud cannot be read by a background job (macOS reports "resource deadlock avoided"). Snapdot asks iCloud to download them before the backup and skips whatever is still missing, so the run does not end in errors. With *Automatically download iCloud files* (Folders page, on by default) Snapdot keeps those files downloaded every 15 minutes and right before each backup, using the official iCloud API.
- **Reminders.** A notification when a backup fails, and once a day when there was no backup for three days.
- **Light on resources.** Native AppKit, ~10 MB RAM, 0 % CPU when idle, < 1 % while animating. Installed as `Snapdot.app` with its own icon, so macOS can ask for Local Network access.
- English and German UI, chosen from your system language.

<p>
  <img src="docs/shots/repository.png" width="420" alt="Settings: server with two addresses">
  <img src="docs/shots/restore.png" width="420" alt="Restore: browse any snapshot">
</p>
<p>
  <img src="docs/shots/folders.png" width="420" alt="Folders and smart excludes">
  <img src="docs/shots/log.png" width="420" alt="Readable log">
</p>

## Requirements

- macOS 14 or newer
- `restic` (`brew install restic`)
- Xcode Command Line Tools for building (`xcode-select --install`)
- A restic repository on a [rest-server](https://github.com/restic/rest-server) (home server, NAS) or a local path such as an external drive. The job first checks that the server answers, so a LAN-only server simply gets skipped while you are away. Cloud backends (S3, B2, …) are not supported yet: Snapdot has no place for their credentials.

## Install

With [Homebrew](https://brew.sh) (installs restic too):

```sh
brew install melihsd/tap/snapdot
snapdot
```

`snapdot` sets up the two background jobs (menu bar app and backup runner) and starts the app. Snapdot is installed as `Snapdot.app`; the first time it reaches your server on the home network, macOS asks for **Local Network** access – click *Allow*, otherwise the app cannot see a server on your LAN. Updates: `brew upgrade snapdot`.

From source instead:

```sh
git clone https://github.com/melihsd/snapdot.git
cd snapdot
./scripts/install.sh
```

The LED bar appears in the menu bar and the settings open on first start:

1. **Account:** enter the repository (e.g. `rest:http://nas.local:8000/user/mac`), the server user and password if your rest-server uses `htpasswd`, and the repository password (or press *Generate* and store it in your password manager). *Test connection*, then *Create repository* if it does not exist yet.
2. **Folders:** add the folders to back up and adjust the exclude patterns.
3. **Full Disk Access:** background jobs may not read Desktop, Documents, Downloads or iCloud Drive. Add `/opt/homebrew/bin/restic` under *System Settings → Privacy & Security → Full Disk Access*. If the menu reports "some files could not be read", this is usually the reason. Re-add it after `brew upgrade restic` if that happens again.

*Back up now* in the menu starts a run right away.

### The repository password

restic encrypts everything with the repository password. **If it is lost, the backup cannot be restored.** Keep a copy in your password manager.

Snapdot manages it on the **Repository** page:

- **Show** reveals the saved password after Touch ID or your Mac password (hidden again after a minute).
- **Renew** (also behind Touch ID) runs `restic key passwd`: the repository gets a new key, your backups stay as they are, and the new password is shown once so you can store it. The new password is parked in the Keychain before anything changes and must open the repository before it replaces the old one, so no step can lock you out.
- *Generate* is only offered while no password is saved, and a password typed over a saved one is only stored after restic confirmed that it opens the repository.
- A forgotten password cannot be reset or recovered – that is what keeps the backups private.

`snapdot --selftest` checks password renew, search and restore on a throwaway local repository.

## How it works

| What | Where |
|---|---|
| Menu bar app | `Snapdot.app` (Homebrew prefix or `~/Applications`), launch agent `io.github.melihsd.snapdot.menubar` |
| Backup runner | `Snapdot.app/Contents/Resources/snapdot-backup`, launch agent `io.github.melihsd.snapdot.backup` (checks every 30 min) |
| Settings | `~/.config/snapdot/config.env`, `paths`, `excludes` (your own patterns), `excludes-builtin` (generated from the switches), `mirrors` – plain files |
| Passwords | Keychain items `snapdot-repo` and `snapdot-rest` |
| State | `~/.local/state/snapdot/` (`status`, `progress`, `last-backup`) |
| Log | `~/Library/Logs/snapdot.log` (readable in *Settings → Log*, every line timestamped) |

Each run calls `restic backup --exclude-caches` with your folders and excludes, keeps the Mac awake with `caffeinate`, and once a week runs `restic forget --prune` with your retention settings (default 7 daily, 4 weekly, 12 monthly).

## Uninstall

```sh
snapdot uninstall-agents        # then: brew uninstall snapdot
# or, for a source install: ./scripts/uninstall.sh
```

Settings, Keychain items and the repository are kept; the script prints how to remove the passwords.

## License

MIT
