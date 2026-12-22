#!/usr/bin/env bash
# Cron wrapper. Takes an optional profile name:
#
#   ./local_cronjobs/backup_postgres.sh daily    # small operational DBs, nightly
#   ./local_cronjobs/backup_postgres.sh weekly   # pinnacle_odds, weekly
#   ./local_cronjobs/backup_postgres.sh          # everything in .default.env
#
# A profile is just `.<name>.env`, sourced last so it wins on DB_LIST and
# retention. Profiles cover disjoint sets of databases, and rotation globs are
# per-database (`<db>_*.dump.gz`), so the two schedules never rotate each
# other's dumps despite sharing one remote directory.

set -euo pipefail

PROFILE="${1:-}"

# cron runs with a minimal PATH that lacks Homebrew's pg_dump; set it explicitly.
export PATH="/opt/homebrew/opt/postgresql@16/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"

cd /Users/nicolaitanghoj/dev/infra_backups

# Load environment variables
set -a
[ -f .default.env ] && source .default.env
[ -f .development.env ] && source .development.env
if [ -n "$PROFILE" ]; then
    if [ ! -f ".${PROFILE}.env" ]; then
        echo "ERROR: unknown profile '${PROFILE}' (no .${PROFILE}.env in $(pwd))" >&2
        exit 1
    fi
    source ".${PROFILE}.env"
fi
set +a

export BACKUP_PROFILE="$PROFILE"

# cron has no Full Disk Access, so it cannot write to an external volume such as
# /Volumes/MiniBackup. Then run through `ssh localhost` (an SSH session can), with a key that may
# only start this script (setup_backup_ssh_key.sh). Once cron gets Full Disk Access the write test
# passes and this detour is skipped.
if [ -z "${BACKUP_VIA_SSH:-}" ] && ! { mkdir -p "$BACKUP_DIR" && : > "$BACKUP_DIR/.write_test"; } 2>/dev/null; then
    echo "$(date '+%Y-%m-%d %H:%M:%S') ${BACKUP_DIR} not writable from cron: running through ssh localhost"
    exec ssh -o BatchMode=yes -o ConnectTimeout=15 -i "$HOME/.ssh/pg_backup_ed25519" 127.0.0.1 "$PROFILE"
fi
rm -f "$BACKUP_DIR/.write_test"

# The WireGuard tunnel is managed by the LaunchDaemons and stays up 24/7 —
# this script must NOT bring it up or down (see local_launchdaemons/). It also
# cannot: cron has no tty for sudo, and tearing the tunnel down would fight the
# watchdog. dump_psql_backup.sh's preflight fails fast with a Sentry alert if
# the tunnel is down.

./dump_psql_backup.sh
