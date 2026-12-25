#!/bin/zsh
# restic-glyph backup runner. Started by launchd every 2 hours.
# Runs at most once per MIN_HOURS (or immediately when the menu asks via the "force" file),
# skips when a rest: server is not reachable or the battery is low.
# Writes "<state>|<epoch>|<pid>|<code>" to $STATE/status and restic's JSON progress to $STATE/progress.
set -u
CONF=~/.config/restic-glyph
STATE=~/.local/state/restic-glyph; mkdir -p $STATE
RESTIC=${RESTIC_BIN:-}
for c in /opt/homebrew/bin/restic /usr/local/bin/restic /usr/bin/restic; do [[ -z $RESTIC && -x $c ]] && RESTIC=$c; done

log() { print "$(date '+%F %T') $*"; }
age_h() { [[ -f $1 ]] && print $(( ($(date +%s) - $(stat -f %m $1)) / 3600 )) || print 9999; }
status() { print "$1|$(date +%s)|$$|$2" > $STATE/status; log "$1 $2"; }
notify() { osascript -e "display notification \"$1\" with title \"restic-glyph\" sound name \"Basso\""; }

[[ -f $CONF/config.env ]] || { status skipped noconfig; exit 0; }
MIN_HOURS=20 KEEP_DAILY=7 KEEP_WEEKLY=4 KEEP_MONTHLY=12 MIN_BATTERY=20
source $CONF/config.env
[[ -n ${RESTIC_REPOSITORY:-} && -n $RESTIC ]] || { status skipped noconfig; exit 0; }
export RESTIC_REPOSITORY
[[ -n ${RESTIC_REST_USERNAME:-} ]] && export RESTIC_REST_USERNAME
pw=$(security find-generic-password -s restic-glyph-rest -w 2>/dev/null) && export RESTIC_REST_PASSWORD=$pw
export RESTIC_PASSWORD_COMMAND="security find-generic-password -s restic-glyph-repo -w"

if [[ -f $STATE/force || ${1:-} == --force ]]; then rm -f $STATE/force
elif (( $(age_h $STATE/last-backup) < MIN_HOURS )); then exit 0; fi

paths=()
[[ -f $CONF/paths ]] && while IFS= read -r p; do [[ -n ${p//[[:space:]]/} ]] && paths+=("${p/#\~/$HOME}"); done < $CONF/paths
(( $#paths )) || { status skipped nopaths; exit 0; }

if [[ $RESTIC_REPOSITORY == rest:* ]]; then
  url=${RESTIC_REPOSITORY#rest:}
  base=${url%%://*}://${${url#*://}%%/*}
  curl -s -o /dev/null --max-time 5 "$base/" || { status skipped unreachable; exit 0; }
fi
batt=$(pmset -g batt)
if [[ $batt != *"AC Power"* && $batt == *%* ]] && (( ${${batt##*	}%%%*} < MIN_BATTERY )); then status skipped battery; exit 0; fi

status running ""
$RESTIC unlock >/dev/null 2>&1   # removes only stale locks left by crashed runs
excl=(); [[ -f $CONF/excludes ]] && excl=(--exclude-file $CONF/excludes)
rm -f $STATE/progress
# caffeinate keeps the Mac awake while restic runs; JSON status lines go to $STATE/progress, the rest to the log
RESTIC_PROGRESS_FPS=0.2 caffeinate -i $RESTIC backup --json --exclude-caches $excl "${paths[@]}" |
while IFS= read -r line; do
  if [[ $line == '{"message_type":"status"'* ]]; then print -r -- $line > $STATE/progress.tmp && mv $STATE/progress.tmp $STATE/progress
  else print -r -- $line; fi
done
rc=${pipestatus[1]}
rm -f $STATE/progress

# restic exit code 3: snapshot written, but some files could not be read
if (( rc == 0 )); then touch $STATE/last-backup; status ok ""
elif (( rc == 3 )); then touch $STATE/last-backup; status warn partial
else
  status failed "exit:$rc"
  [[ $(defaults read -g AppleLanguages 2>/dev/null) == *\"de* || $(defaults read -g AppleLanguages 2>/dev/null) == *" de"* ]] \
    && notify "Backup fehlgeschlagen (Code $rc). Details im Protokoll." || notify "Backup failed (code $rc). See the log."
  exit $rc
fi

if (( $(age_h $STATE/last-prune) >= 168 )); then
  $RESTIC forget --keep-daily $KEEP_DAILY --keep-weekly $KEEP_WEEKLY --keep-monthly $KEEP_MONTHLY --prune && touch $STATE/last-prune
fi
