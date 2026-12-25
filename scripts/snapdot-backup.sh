#!/bin/zsh
# snapdot backup runner. Started by launchd every 30 minutes.
# Runs at most once per MIN_HOURS (or immediately when the menu asks via the "force" file),
# skips when a rest: server is not reachable or the battery is low.
# Writes "<state>|<epoch>|<pid>|<code>" to $STATE/status and restic's JSON progress to $STATE/progress.
set -u
CONF=${SNAPDOT_CONF:-~/.config/snapdot}   # both overridable for the self-test
STATE=${SNAPDOT_STATE:-~/.local/state/snapdot}; mkdir -p $STATE
RESTIC=${RESTIC_BIN:-}
for c in /opt/homebrew/bin/restic /usr/local/bin/restic /usr/bin/restic; do [[ -z $RESTIC && -x $c ]] && RESTIC=$c; done

zmodload zsh/datetime
stamp() { strftime "%F %T" $EPOCHSECONDS; }
log() { print -r -- "$(stamp) $*"; }
age_h() { [[ -f $1 ]] && print $(( ($(date +%s) - $(stat -f %m $1)) / 3600 )) || print 9999; }
status() { print "$1|$(date +%s)|$$|$2" > $STATE/status; log "$1 $2"; }
notify() { osascript -e "display notification \"$1\" with title \"Snapdot\" sound name \"Basso\""; }

[[ -f $CONF/config.env ]] || { status skipped noconfig; exit 0; }
MIN_HOURS=20 KEEP_DAILY=7 KEEP_WEEKLY=4 KEEP_MONTHLY=12 MIN_BATTERY=20 ICLOUD_DOWNLOAD=1 ALLOW_BATTERY=1
source $CONF/config.env
[[ -n ${RESTIC_REPOSITORY:-} && -n $RESTIC ]] || { status skipped noconfig; exit 0; }
export RESTIC_REPOSITORY
[[ -n ${RESTIC_REST_USERNAME:-} ]] && export RESTIC_REST_USERNAME
KEY=${SNAPDOT_KEY_PREFIX:-snapdot}   # Keychain names; the self-test uses its own prefix
pw=$(security find-generic-password -s $KEY-rest -w 2>/dev/null) && export RESTIC_REST_PASSWORD=$pw
export RESTIC_PASSWORD_COMMAND="security find-generic-password -s $KEY-repo -w"

if [[ -f $STATE/force || ${1:-} == --force ]]; then rm -f $STATE/force
elif (( $(age_h $STATE/last-backup) < MIN_HOURS )); then exit 0; fi

paths=()
[[ -f $CONF/paths ]] && while IFS= read -r p; do [[ -n ${p//[[:space:]]/} ]] && paths+=("${p/#\~/$HOME}"); done < $CONF/paths
(( $#paths )) || { status skipped nopaths; exit 0; }

# The repository can have several addresses (e.g. home network first, then internet): use the first that answers.
# Non-rest backends cannot be checked cheaply and count as reachable.
candidates=("$RESTIC_REPOSITORY")
[[ -n ${RESTIC_REPOSITORY_ALTERNATES:-} ]] && candidates+=("${(@s:|:)RESTIC_REPOSITORY_ALTERNATES}")
chosen=""
for r in "${candidates[@]}"; do
  if [[ $r == rest:* ]]; then
    url=${r#rest:}
    base=${url%%://*}://${${url#*://}%%/*}
    curl -s -o /dev/null --max-time 5 "$base/" || continue
  fi
  chosen=$r; break
done
[[ -n $chosen ]] || { status skipped unreachable; exit 0; }
export RESTIC_REPOSITORY=$chosen
print -r -- "$chosen" > $STATE/route
log "route $chosen"
batt=$(pmset -g batt)
if [[ $batt != *"AC Power"* && $batt == *%* ]]; then
  [[ $ALLOW_BATTERY == 1 ]] || { status skipped nopower; exit 0; }
  (( ${${batt##*	}%%%*} < MIN_BATTERY )) && { status skipped battery; exit 0; }
fi

status running ""
$RESTIC unlock >/dev/null 2>&1   # removes only stale locks left by crashed runs

# iCloud Drive: files that exist only in the cloud cannot be read by a background job
# ("resource deadlock avoided"). Ask iCloud to download them, wait a while, skip whatever is still missing.
icloud_skip=0; : > $STATE/icloud-excludes
for p in "${paths[@]}"; do
  [[ $p == "$HOME/Library/Mobile Documents/"* ]] || continue
  [[ -n $(find "$p" -type f -flags +dataless -print -quit 2>/dev/null) ]] || continue
  if [[ ${ICLOUD_DOWNLOAD:-1} == 1 ]]; then
    log "icloud downloading $p"
    # official download request through the app binary; brctl as a fallback
    app_bin=${0:A:h}/snapdot; [[ -x $app_bin ]] || app_bin=${0:A:h}/../MacOS/snapdot   # inside Snapdot.app
    "$app_bin" --download-icloud >/dev/null 2>&1 || brctl download "$p" >/dev/null 2>&1
    for i in {1..30}; do [[ -z $(find "$p" -type f -flags +dataless -print -quit 2>/dev/null) ]] && break; sleep 10; done
  fi
  # restic exclude patterns: escape glob characters in file names
  find "$p" -type f -flags +dataless 2>/dev/null | sed -e 's/[][*?\\]/\\&/g' >> $STATE/icloud-excludes
done
icloud_skip=$(wc -l < $STATE/icloud-excludes | tr -d " ")
(( icloud_skip )) && log "icloud $icloud_skip files are only in iCloud and are skipped this time"
excl=(); [[ -f $CONF/excludes ]] && excl=(--exclude-file $CONF/excludes)
[[ -f $CONF/excludes-builtin ]] && excl+=(--exclude-file $CONF/excludes-builtin)   # switches in Settings → Folders
(( icloud_skip )) && excl+=(--exclude-file $STATE/icloud-excludes)
# Folders that apps mark as not needed for backups (the marker Time Machine uses), looked up at most once a day
if [[ ${AUTO_EXCLUDE:-1} == 1 ]]; then
  if (( $(age_h $STATE/auto-excludes) >= 24 )); then
    find "${paths[@]}" -xattrname com.apple.metadata:com_apple_backup_excludeItem -prune 2>/dev/null \
      | sed -e 's/[][*?\\]/\\&/g' > $STATE/auto-excludes.tmp && mv $STATE/auto-excludes.tmp $STATE/auto-excludes
    log "auto-exclude $(wc -l < $STATE/auto-excludes | tr -d " ") folders marked as not needed"
  fi
  [[ -s $STATE/auto-excludes ]] && excl+=(--exclude-file $STATE/auto-excludes)
fi
rm -f $STATE/progress
# caffeinate keeps the Mac awake while restic runs; JSON status lines go to $STATE/progress,
# everything else (stdout and stderr) to the log with a timestamp
RESTIC_PROGRESS_FPS=0.2 caffeinate -i $RESTIC backup --json --exclude-caches $excl "${paths[@]}" 2>&1 |
while IFS= read -r line; do
  if [[ $line == '{"message_type":"status"'* ]]; then print -r -- $line > $STATE/progress.tmp && mv $STATE/progress.tmp $STATE/progress
  else print -r -- "$(stamp) $line"; fi
done
rc=${pipestatus[1]}
rm -f $STATE/progress

# restic exit code 3: snapshot written, but some files could not be read
if (( rc == 0 && icloud_skip )); then touch $STATE/last-backup; status warn "icloud:$icloud_skip"
elif (( rc == 0 )); then touch $STATE/last-backup; status ok ""
elif (( rc == 3 )); then touch $STATE/last-backup; status warn partial
else
  status failed "exit:$rc"
  [[ $(defaults read -g AppleLanguages 2>/dev/null) == *\"de* || $(defaults read -g AppleLanguages 2>/dev/null) == *" de"* ]] \
    && notify "Backup fehlgeschlagen (Code $rc). Details im Protokoll." || notify "Backup failed (code $rc). See the log."
  exit $rc
fi

# Mirrors: copy the new snapshots to every further server listed in $CONF/mirrors ("id|name|repository|user").
# Logins go into the repository URLs, because the main server and the mirror are used at the same time.
urlenc() { print -rn -- "$1" | jq -sRr @uri; }
withlogin() {   # repository user password
  [[ $1 == rest:* && -n $2 && -n $3 ]] || { print -r -- "$1"; return; }
  local url=${1#rest:}
  print -r -- "rest:${url%%://*}://$(urlenc "$2"):$(urlenc "$3")@${url#*://}"
}
mirror_status() { print "$2|$(date +%s)|$3" > $STATE/mirror-$1; log "mirror $1 $2 $3"; }
from=$(withlogin "$RESTIC_REPOSITORY" "${RESTIC_REST_USERNAME:-}" "${RESTIC_REST_PASSWORD:-}")
mirrors=()
[[ -f $CONF/mirrors ]] && while IFS= read -r l; do [[ -n $l ]] && mirrors+=("$l"); done < $CONF/mirrors
for l in "${mirrors[@]}"; do
  IFS="|" read -r mid mname mrepo muser <<< "$l"
  [[ -n $mid && -n $mrepo ]] || continue
  if [[ $mrepo == rest:* ]]; then
    u=${mrepo#rest:}; b=${u%%://*}://${${u#*://}%%/*}
    curl -s -o /dev/null --max-time 5 "$b/" || { mirror_status $mid skipped unreachable; continue; }
  fi
  mpw=$(security find-generic-password -s $KEY-mirror-$mid-rest -w 2>/dev/null)
  mirror_status $mid running ""
  (
    unset RESTIC_REST_USERNAME RESTIC_REST_PASSWORD
    export RESTIC_REPOSITORY=$(withlogin "$mrepo" "$muser" "$mpw") RESTIC_FROM_REPOSITORY=$from
    export RESTIC_PASSWORD_COMMAND="security find-generic-password -s $KEY-mirror-$mid-repo -w"
    export RESTIC_FROM_PASSWORD_COMMAND="security find-generic-password -s $KEY-repo -w"
    $RESTIC copy < /dev/null 2>&1 | while IFS= read -r line; do print -r -- "$(stamp) $line"; done
    mrc=${pipestatus[1]}
    # the mirror keeps the same history as the main server
    if (( mrc == 0 && $(age_h $STATE/last-prune) >= 168 )); then
      $RESTIC forget --keep-daily $KEEP_DAILY --keep-weekly $KEEP_WEEKLY --keep-monthly $KEEP_MONTHLY --prune < /dev/null 2>&1 | while IFS= read -r line; do print -r -- "$(stamp) $line"; done
    fi
    exit $mrc
  )
  mrc=$?
  if (( mrc == 0 )); then touch $STATE/mirror-$mid-ok; mirror_status $mid ok ""; else mirror_status $mid failed "exit:$mrc"; fi
done

if (( $(age_h $STATE/last-prune) >= 168 )); then
  log "prune starting"
  $RESTIC forget --keep-daily $KEEP_DAILY --keep-weekly $KEEP_WEEKLY --keep-monthly $KEEP_MONTHLY --prune 2>&1 | while IFS= read -r line; do print -r -- "$(stamp) $line"; done
  (( ${pipestatus[1]} == 0 )) && touch $STATE/last-prune
fi
