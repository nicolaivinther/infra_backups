#!/usr/bin/env bash
# Tests for the postgres start and check scripts with stubbed binaries.
# Run: bash tests/test_pg_scripts.sh   (no postgres, ssh or Sentry needed)

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0

check() {  # check <name> <condition...>
    local name="$1"; shift
    if "$@"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: $name"; fi
}

# A sandbox: stub bin dir, a data dir, and a copy of the script with its paths
# pointed into the sandbox. Stubs record their calls in $T/calls.
sandbox() {
    T=$(mktemp -d)
    mkdir -p "$T/bin" "$T/data" "$T/state" "$T/repo"
    : > "$T/calls"
    cat > "$T/bin/pg_ctl" <<EOF
#!/bin/bash
echo "pg_ctl \$*" >> "$T/calls"
[ ! -f "$T/pg_ctl_fails" ]
EOF
    cat > "$T/bin/pg_isready" <<EOF
#!/bin/bash
echo "pg_isready" >> "$T/calls"
[ -f "$T/ready" ]
EOF
    cat > "$T/bin/ps" <<EOF
#!/bin/bash
cat "$T/ps_comm" 2>/dev/null
EOF
    cat > "$T/bin/pgrep" <<EOF
#!/bin/bash
[ -f "$T/pg_proc" ]
EOF
    cat > "$T/bin/ssh" <<EOF
#!/bin/bash
echo "ssh \$*" >> "$T/calls"
touch "$T/ready"
echo "postgres accepting connections"
EOF
    cat > "$T/bin/sleep" <<'EOF'
#!/bin/bash
exit 0
EOF
    chmod +x "$T/bin/"*
}

autostart() {
    sed -e "s|^DATA_DIR=.*|DATA_DIR=\"$T/data\"|" \
        -e "s|^PG_BIN=.*|PG_BIN=\"$T/bin\"|" \
        -e "s|^LOG=.*|LOG=\"$T/pg.log\"|" \
        -e "s|^READY_SECS=.*|READY_SECS=10|" \
        -e "s|^LOCK_DIR=.*|LOCK_DIR=\"$T/lock\"|" \
        "$REPO/local_launchdaemons/pg_autostart_cmd.sh" > "$T/autostart.sh"
    PATH="$T/bin:$PATH" bash "$T/autostart.sh" > "$T/out" 2>&1
}

check_pg() {
    sed -e "s|^export PATH=\"|export PATH=\"$T/bin:|" \
        -e "s|^cd /Users/nicolaitanghoj/dev/infra_backups|cd $T/repo|" \
        -e "s|^STATE_DIR=.*|STATE_DIR=\"$T/state\"|" \
        -e "s|/usr/bin/ssh|$T/bin/ssh|" \
        -e "s|^BOOT_GRACE_SECS=[0-9]*|BOOT_GRACE_SECS=${GRACE:-0}|" \
        "$REPO/local_cronjobs/check_postgres.sh" > "$T/check.sh"
    SENTRY_DSN="" bash "$T/check.sh" > "$T/out" 2>&1
}

down_state() {  # down_state <down_since> <last_start>
    printf 'prev_status=down\ndown_since=%s\nlast_alert=%s\nlast_start=%s\n' \
        "$1" "$(date +%s)" "$2" > "$T/state/postgres_check.state"
}

# --- pg_autostart_cmd.sh ---------------------------------------------------

sandbox; touch "$T/ready"
autostart; rc=$?
check "no pid file: starts" grep -q "pg_ctl .* start" "$T/calls"
check "no pid file: exit 0" [ "$rc" -eq 0 ]

sandbox; touch "$T/ready"; echo 1034 > "$T/data/postmaster.pid"; echo "/usr/libexec/cdpd" > "$T/ps_comm"
autostart; rc=$?
check "stale pid (other process): moved aside" [ ! -f "$T/data/postmaster.pid" ]
check "stale pid: kept a copy" ls "$T/data/"postmaster.pid.stale-* >/dev/null 2>&1
check "stale pid: starts" grep -q "pg_ctl .* start" "$T/calls"
check "stale pid: exit 0" [ "$rc" -eq 0 ]

sandbox; echo 1034 > "$T/data/postmaster.pid"
autostart; rc=$?
check "stale pid (no process): moved aside" [ ! -f "$T/data/postmaster.pid" ]

sandbox; echo 777 > "$T/data/postmaster.pid"; echo "/opt/homebrew/Cellar/postgresql@16/16.4/bin/postgres" > "$T/ps_comm"
autostart; rc=$?
check "live postmaster: no start" [ ! -s "$T/calls" ]
check "live postmaster: pid file kept" [ -f "$T/data/postmaster.pid" ]
check "live postmaster: exit 0" [ "$rc" -eq 0 ]

sandbox
autostart; rc=$?
check "never ready: exit 1" [ "$rc" -eq 1 ]
check "never ready: says so" grep -q "not accepting connections" "$T/out"

sandbox; touch "$T/ready" "$T/pg_ctl_fails"
autostart; rc=$?
check "pg_ctl fails, no process: exit 1 at once" [ "$rc" -eq 1 ]
check "pg_ctl fails: no readiness wait" [ "$(grep -c pg_isready "$T/calls")" -eq 0 ]

sandbox; touch "$T/ready"; mkdir "$T/lock"; echo $$ > "$T/lock/pid"
autostart; rc=$?
check "start in progress (lock held): no start" [ ! -s "$T/calls" ]
check "start in progress: exit 1" [ "$rc" -eq 1 ]
check "start in progress: lock left to its holder" [ -d "$T/lock" ]

sandbox; touch "$T/ready"; mkdir "$T/lock"; echo 999999 > "$T/lock/pid"
autostart; rc=$?
check "dead lock holder: lock taken over, starts" grep -q "pg_ctl .* start" "$T/calls"
check "lock released after the run" [ ! -d "$T/lock" ]

sandbox; touch "$T/ready"; : > "$T/data/postmaster.pid"
autostart; rc=$?
check "fresh pid file without PID: no start" [ ! -s "$T/calls" ]
check "fresh pid file without PID: kept" [ -f "$T/data/postmaster.pid" ]

sandbox; touch "$T/ready"; : > "$T/data/postmaster.pid"; touch -t 202001010000 "$T/data/postmaster.pid"
autostart
check "old empty pid file: moved aside, starts" grep -q "pg_ctl .* start" "$T/calls"

# --- check_postgres.sh -----------------------------------------------------

now=$(date +%s)

sandbox
check_pg; rc=$?
check "first failure: no start" [ "$(grep -c '^ssh' "$T/calls")" -eq 0 ]
check "first failure: state down" grep -q "prev_status=down" "$T/state/postgres_check.state"
check "first failure: exit 1" [ "$rc" -eq 1 ]

sandbox; down_state $((now - 300)) 0
check_pg; rc=$?
check "second failure: starts via the key" grep -q "^ssh .*127.0.0.1" "$T/calls"
check "second failure: recovered state" grep -q "prev_status=up" "$T/state/postgres_check.state"
check "second failure: exit 0" [ "$rc" -eq 0 ]

sandbox; down_state $((now - 300)) 0; touch "$T/state/pg_maintenance"
check_pg; rc=$?
check "maintenance: no start" [ "$(grep -c '^ssh' "$T/calls")" -eq 0 ]
check "maintenance: stays down" [ "$rc" -eq 1 ]

sandbox; down_state $((now - 300)) 0; touch "$T/pg_proc"
check_pg
check "postgres process exists: no start" [ "$(grep -c '^ssh' "$T/calls")" -eq 0 ]

sandbox; down_state $((now - 900)) $((now - 600))
check_pg
check "started within the hour: no second start" [ "$(grep -c '^ssh' "$T/calls")" -eq 0 ]

sandbox; down_state $((now - 7200)) $((now - 3700))
check_pg
check "an hour after the last start: starts again" grep -q "^ssh" "$T/calls"

sandbox; down_state 1 0
check_pg
check "outage from before the boot: counts as a first failure" [ "$(grep -c '^ssh' "$T/calls")" -eq 0 ]
check "outage from before the boot: new down_since" \
    [ "$(grep down_since "$T/state/postgres_check.state" | cut -d= -f2)" -gt 1 ]

sandbox; down_state $((now - 300)) 0
GRACE=999999999 check_pg
check "inside the boot grace: no start" [ "$(grep -c '^ssh' "$T/calls")" -eq 0 ]

sandbox; down_state $((now - 300)) 0; mkdir "$T/state/check_postgres.lock"; echo $$ > "$T/state/check_postgres.lock/pid"
check_pg; rc=$?
check "check already running: does nothing" [ ! -s "$T/calls" ]
check "check already running: exit 0" [ "$rc" -eq 0 ]

sandbox; printf 'prev_status=down\ndown_since=%s\nlast_alert=%s\n' $((now - 300)) "$now" \
    > "$T/state/postgres_check.state"
check_pg
check "old state file without last_start: starts" grep -q "^ssh" "$T/calls"

echo "passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
