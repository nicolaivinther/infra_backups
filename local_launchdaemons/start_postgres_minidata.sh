#!/bin/bash
# PostgreSQL boot launcher — runs as nicolaitanghoj from com.nicolai.postgresql16.plist.
#
# It does NOT touch the data directory itself: macOS TCC denies launchd-spawned
# processes access to /Volumes/MiniData (open() blocks, see CLAUDE.md). Instead
# it starts postgres through `ssh localhost` with a key restricted to the
# forced command pg_autostart_cmd.sh. sshd holds Full Disk Access, so the
# postmaster it spawns can read the volume. No GUI grant, no Cellar-path pin.
#
# One-shot at boot with retries; launchd does not supervise the postmaster
# (pg_ctl detaches it). check_postgres.sh alerts if it is ever down and
# starts it once through the same key.

set -uo pipefail

DATA_DIR="/Volumes/MiniData/postgres_data"
KEY="/Users/nicolaitanghoj/.ssh/pg_autostart_ed25519"
KNOWN_HOSTS="/Users/nicolaitanghoj/.ssh/known_hosts"
PG_BIN="/opt/homebrew/opt/postgresql@16/bin"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] launcher: $*"; }

# Wait up to 5 minutes for the external volume. stat/-d is metadata and is
# allowed by TCC; only content reads are denied.
for _ in $(seq 1 60); do
    [ -d "$DATA_DIR" ] && break
    sleep 5
done
if [ ! -d "$DATA_DIR" ]; then
    log "ERROR: $DATA_DIR not present after 5 min — is MiniData mounted?"
    exit 1
fi

# Wait up to 2 minutes for sshd to accept connections.
for _ in $(seq 1 24); do
    nc -z -w 2 127.0.0.1 22 >/dev/null 2>&1 && break
    sleep 5
done

# The forced command exits 0 only once postgres answers; pg_isready over TCP
# (no volume access, so no TCC) confirms it from here before logging success.
for attempt in 1 2 3 4 5; do
    /usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=15 \
        -o StrictHostKeyChecking=accept-new \
        -o UserKnownHostsFile="$KNOWN_HOSTS" \
        -i "$KEY" 127.0.0.1
    rc=$?
    if [ "$rc" -eq 0 ] && "$PG_BIN/pg_isready" -q -h 127.0.0.1 -p 5432 -t 10; then
        log "postgres accepting connections (attempt $attempt)"
        exit 0
    fi
    log "attempt $attempt failed (ssh exit $rc, not accepting connections); retrying in 30s"
    sleep 30
done
log "ERROR: could not start postgres via ssh after 5 attempts"
exit 1
