#!/bin/bash
# Forced command for the pg-autostart SSH key. Runs UNDER sshd, which is the
# whole point: macOS TCC attributes file access to the responsible process,
# and sshd (Remote Login) holds Full Disk Access while a launchd job does not.
# So the LaunchDaemon cannot read /Volumes/MiniData itself, but a process it
# reaches through `ssh localhost` can. See CLAUDE.md "PostgreSQL auto-start".
#
# Installed by install.sh to /usr/local/libexec (root-owned, so the key holder
# cannot change what the key runs). Referenced from ~/.ssh/authorized_keys via
# command="/usr/local/libexec/pg_autostart_cmd.sh" — set up by setup_pg_ssh_key.sh.
# Also run by check_postgres.sh (auto-recovery) through the same key.
#
# Idempotent: exits 0 if a postmaster is already running. After a start it
# exits 0 only when pg_isready answers.

set -uo pipefail

DATA_DIR="/Volumes/MiniData/postgres_data"
PG_BIN="/opt/homebrew/opt/postgresql@16/bin"
LOG="/Users/nicolaitanghoj/Library/Logs/postgresql16.log"
PID_FILE="${DATA_DIR}/postmaster.pid"
READY_SECS=600
# The boot launcher and check_postgres.sh both run this command: one start at a
# time. /tmp is emptied at boot, so no lock outlives a reboot.
LOCK_DIR="/tmp/pg_autostart.lock"
export LANG=C.UTF-8 LC_ALL=C.UTF-8

if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    holder=$(cat "$LOCK_DIR/pid" 2>/dev/null)
    if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then
        echo "another start is in progress (pid $holder); retry later"
        exit 1
    fi
    rm -rf "$LOCK_DIR"
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
        echo "ERROR: could not take the start lock $LOCK_DIR"
        exit 1
    fi
fi
echo $$ > "$LOCK_DIR/pid"
trap 'rm -rf "$LOCK_DIR"' EXIT

# A crash leaves postmaster.pid behind, and after the reboot its PID can belong
# to an unrelated process (BAS-600, 8 Dec: `cdpd`). pg_ctl then sees a live PID
# and refuses to start, so check that the PID really is a postgres process.
if [ -f "$PID_FILE" ]; then
    pid=$(head -1 "$PID_FILE" | tr -dc '0-9')
    # A starting postmaster creates the file before it writes its PID.
    if [ -z "$pid" ] && [ $(( $(date +%s) - $(stat -f %m "$PID_FILE") )) -lt 60 ]; then
        echo "postmaster.pid has no PID yet (a start in progress?); retry later"
        exit 1
    fi
    comm=""
    [ -n "$pid" ] && comm=$(ps -p "$pid" -o comm= 2>/dev/null)
    if [ "$(basename "${comm:-none}")" = "postgres" ]; then
        echo "postmaster already running (pid $pid)"
        exit 0
    fi
    stale="${PID_FILE}.stale-$(date '+%Y%m%d-%H%M%S')"
    if ! mv "$PID_FILE" "$stale"; then
        echo "ERROR: could not move stale postmaster.pid aside"
        exit 1
    fi
    echo "moved stale postmaster.pid aside (pid ${pid:-?} is ${comm:-not running}): $stale"
fi

# pg_ctl detaches postgres into its own session; TCC responsibility was fixed
# at exec under sshd, so the grant survives the ssh session ending. Crash
# recovery can outlast pg_ctl's wait, so readiness is checked on its own.
if ! "$PG_BIN/pg_ctl" -D "$DATA_DIR" -l "$LOG" -w -t 300 start && ! pgrep -x postgres >/dev/null; then
    echo "ERROR: pg_ctl start failed and no postgres process exists"
    exit 1
fi

for _ in $(seq 1 $((READY_SECS / 5))); do
    if "$PG_BIN/pg_isready" -q -h 127.0.0.1 -p 5432 -t 5; then
        echo "postgres accepting connections"
        exit 0
    fi
    sleep 5
done
echo "ERROR: postgres not accepting connections ${READY_SECS}s after start"
exit 1
