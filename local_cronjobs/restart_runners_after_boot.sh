#!/usr/bin/env bash
# Restart every GitHub Actions runner once per boot — runs from cron every 5 minutes.
#
# After a reboot the runners start, but the first deploy fails at `git pull` with
# "Permission denied (publickey)" until the runner is restarted (root cause not
# found; BAS-600). So once per boot, after 5 minutes of uptime and while no job
# runs, kickstart every runner LaunchAgent. A running job (Runner.Worker) defers
# it to the next check.

set -uo pipefail

STATE_DIR="/Users/nicolaitanghoj/.cron_monitor"
STATE_FILE="${STATE_DIR}/runners_restarted_boot"
LOG_FILE="${STATE_DIR}/runners_restart.log"
AGENTS_DIR="/Users/nicolaitanghoj/Library/LaunchAgents"
MIN_UPTIME_SECS=300
mkdir -p "$STATE_DIR"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG_FILE"; }

boot=$(sysctl -n kern.boottime | sed 's/.*{ sec = \([0-9]*\).*/\1/')
[ "$(cat "$STATE_FILE" 2>/dev/null)" = "$boot" ] && exit 0
[ $(( $(date +%s) - boot )) -lt "$MIN_UPTIME_SECS" ] && exit 0
if pgrep -f Runner.Worker >/dev/null 2>&1; then
    log "a runner job is running; retry at the next check"
    exit 0
fi

failed=0
found=0
for plist in "$AGENTS_DIR"/com.github.actions-runner*.plist "$AGENTS_DIR"/actions.runner.*.plist; do
    [ -f "$plist" ] || continue
    label=$(basename "$plist" .plist)
    found=$((found + 1))
    if launchctl kickstart -k "gui/$(id -u)/${label}" >/dev/null 2>&1; then
        log "restarted ${label}"
    else
        log "WARNING: could not restart ${label}"
        failed=1
    fi
done
# Only a complete restart counts for this boot; otherwise retry at the next check
# (e.g. the gui domain does not exist until the user session is up).
if [ "$found" -eq 0 ]; then
    log "WARNING: no runner LaunchAgent found in $AGENTS_DIR"
    exit 1
fi
[ "$failed" -eq 0 ] && echo "$boot" > "$STATE_FILE"
exit "$failed"
