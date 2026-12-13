#!/usr/bin/env bash
# PostgreSQL availability check — runs from cron every 5 minutes.
#
# Exists because a down database makes every cron pipeline fail silently: the
# 2026-07-31 outage went hours unnoticed, and on 2026-12-08 a crash left a stale
# postmaster.pid that kept postgres down for 7 h (BAS-179, BAS-600).
#
# pg_isready over TCP needs no volume access, so TCC does not apply here.
# Deliberately NOT wrapped in run_job.sh: that records into postgres, which is
# the thing being checked.
#
# Alerts (Sentry, same DSN as the backups):
#   - "down" once when the check first fails, then a reminder every hour;
#   - "recovered" once when it comes back.
# Auto-recovery (BAS-600): from the second failed check on, when no postgres
# process exists at all, start it through the launcher's localhost key (the
# forced command pg_autostart_cmd.sh, which clears a stale postmaster.pid). At
# most once an hour. A planned stop must create $MAINTENANCE_FILE first, or
# this starts postgres again mid-maintenance; delete the file afterwards.
# State lives in ~/.cron_monitor/postgres_check.state (survives reboot — that
# is the whole point, /tmp does not).

set -uo pipefail

export PATH="/opt/homebrew/opt/postgresql@16/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
cd /Users/nicolaitanghoj/dev/infra_backups

set -a
[ -f .default.env ] && source .default.env
[ -f .development.env ] && source .development.env
set +a

STATE_DIR="/Users/nicolaitanghoj/.cron_monitor"
STATE_FILE="${STATE_DIR}/postgres_check.state"
LOG_FILE="${STATE_DIR}/postgres_check.log"
REMIND_SECS=3600
RESTART_SECS=3600
MAINTENANCE_FILE="${STATE_DIR}/pg_maintenance"
START_KEY="/Users/nicolaitanghoj/.ssh/pg_autostart_ed25519"
BOOT_GRACE_SECS=900  # the boot launcher's own wait and retries come first
LOCK_DIR="${STATE_DIR}/check_postgres.lock"
mkdir -p "$STATE_DIR"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG_FILE"; }

# Fire-and-forget Sentry event. Mirrors alert() in dump_psql_backup.sh.
alert() {
    local level="$1" summary="$2" detail="${3:-}"
    if [ -z "${SENTRY_DSN:-}" ]; then
        log "alerting disabled (no SENTRY_DSN) — would have sent: ${summary}"
        return 0
    fi
    local rest key hostpath host project payload event_id
    rest="${SENTRY_DSN#*://}"
    key="${rest%%@*}"
    hostpath="${rest#*@}"
    host="${hostpath%%/*}"
    project="${hostpath##*/}"
    event_id=$(uuidgen | tr -d '-' | tr '[:upper:]' '[:lower:]')
    payload=$(jq -n \
        --arg event_id "$event_id" \
        --arg ts "$(date -u '+%Y-%m-%dT%H:%M:%S')" \
        --arg level "$level" \
        --arg msg "$summary" \
        --arg detail "$detail" \
        --arg env "${SENTRY_ENVIRONMENT:-production}" \
        --arg host "$(hostname)" \
        '{event_id: $event_id, timestamp: $ts, platform: "other",
          level: $level, logger: "pg_check", server_name: $host,
          environment: $env,
          message: {formatted: $msg},
          tags: {job: "pg_check"},
          extra: {detail: $detail}}' 2>/dev/null) || return 0
    curl -sS --max-time 15 -X POST \
        "https://${host}/api/${project}/store/" \
        -H "Content-Type: application/json" \
        -H "X-Sentry-Auth: Sentry sentry_version=7, sentry_client=pg_check/1.0, sentry_key=${key}" \
        -d "$payload" >/dev/null 2>&1 \
        && log "Sentry alert sent: ${summary}" \
        || log "WARNING: could not reach Sentry to report: ${summary}"
    return 0
}

# A start attempt can take ~15 min, longer than the cron interval: one check at
# a time, so overlapping runs neither start twice nor overwrite the state.
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    holder=$(cat "$LOCK_DIR/pid" 2>/dev/null)
    if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then
        exit 0
    fi
    rm -rf "$LOCK_DIR"
    mkdir "$LOCK_DIR" 2>/dev/null || exit 0
fi
echo $$ > "$LOCK_DIR/pid"
trap 'rm -rf "$LOCK_DIR"' EXIT

now=$(date +%s)
prev_status="up"; down_since=0; last_alert=0; last_start=0
[ -f "$STATE_FILE" ] && source "$STATE_FILE"
boot_time=$(sysctl -n kern.boottime | sed 's/.*{ sec = \([0-9]*\).*/\1/')
# An outage from before the last boot is over: this boot is judged afresh.
if [ "$prev_status" = "down" ] && [ "$down_since" -lt "$boot_time" ]; then
    prev_status="up"; down_since=0; last_alert=0; last_start=0
fi

save_state() {
    printf 'prev_status=%s\ndown_since=%s\nlast_alert=%s\nlast_start=%s\n' \
        "$1" "$2" "$3" "$last_start" > "${STATE_FILE}.tmp" \
        && mv "${STATE_FILE}.tmp" "$STATE_FILE"
}

# Start postgres once through the launcher's key; sets start_note for the alert.
try_start() {
    start_note=""
    if [ -f "$MAINTENANCE_FILE" ]; then
        start_note="auto-start skipped: maintenance ($MAINTENANCE_FILE)"
    elif pgrep -x postgres >/dev/null 2>&1; then
        start_note="auto-start skipped: a postgres process exists (recovery or shutdown in progress?)"
    elif [ $(( now - boot_time )) -lt "$BOOT_GRACE_SECS" ]; then
        start_note="auto-start waits: the boot launcher runs in the first $((BOOT_GRACE_SECS / 60)) min"
    elif [ $(( now - last_start )) -lt "$RESTART_SECS" ]; then
        return 0
    else
        last_start=$now
        save_state down "$down_since" "$last_alert"
        local out rc
        out=$(/usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=15 \
            -o StrictHostKeyChecking=accept-new -i "$START_KEY" 127.0.0.1 2>&1)
        rc=$?
        start_note="auto-start ran (exit ${rc}): $(echo "$out" | tail -3 | tr '\n' ' ')"
    fi
    log "$start_note"
}

output=$(pg_isready -h 127.0.0.1 -p 5432 -t 10 2>&1)
if [ $? -eq 0 ]; then
    last_start=0
    if [ "$prev_status" = "down" ]; then
        mins=$(( (now - down_since) / 60 ))
        log "RECOVERED after ${mins} min"
        alert info "PostgreSQL recovered on $(hostname) after ${mins} min" "$output"
    fi
    save_state up 0 0
    exit 0
fi

uptime_secs=$(( now - boot_time ))
flag_note=""
[ -f "$MAINTENANCE_FILE" ] && flag_note=" (maintenance flag set: no auto-start)"
detail="pg_isready: ${output} | uptime=$((uptime_secs / 60))min | fix: run ~/start-pg.sh on the mini (BAS-179)"

start_note=""
if [ "$prev_status" = "down" ]; then
    try_start
    if [ -n "$start_note" ]; then
        detail="${detail} | ${start_note}"
        if pg_isready -h 127.0.0.1 -p 5432 -t 10 >/dev/null 2>&1; then
            mins=$(( ($(date +%s) - down_since) / 60 ))
            log "RECOVERED by auto-start after ${mins} min"
            alert warning "PostgreSQL auto-started on $(hostname) after ${mins} min down" "$detail"
            last_start=0
            save_state up 0 0
            exit 0
        fi
    fi
fi

if [ "$prev_status" = "up" ]; then
    log "DOWN — ${output}"
    alert error "PostgreSQL DOWN on $(hostname) — not accepting connections${flag_note}" "$detail"
    save_state down "$now" "$now"
elif [ $(( now - last_alert )) -ge "$REMIND_SECS" ]; then
    mins=$(( (now - down_since) / 60 ))
    log "still down (${mins} min)"
    alert error "PostgreSQL still DOWN on $(hostname) — ${mins} min${flag_note}" "$detail"
    save_state down "$down_since" "$now"
else
    save_state down "$down_since" "$last_alert"
fi
exit 1
