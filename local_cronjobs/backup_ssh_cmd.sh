#!/usr/bin/env bash
# Forced command of the localhost backup key (setup_backup_ssh_key.sh). cron has no Full Disk Access,
# so it cannot write to /Volumes/MiniBackup; an SSH session can. backup_postgres.sh re-runs itself
# through this key when its backup directory is not writable. The only input is the profile name.
set -euo pipefail

PROFILE="${SSH_ORIGINAL_COMMAND:-}"
case "$PROFILE" in
    daily|weekly|history|"") ;;
    *) echo "backup_ssh_cmd: refused profile '${PROFILE}'" >&2; exit 2 ;;
esac
export BACKUP_VIA_SSH=1
exec /Users/nicolaitanghoj/dev/infra_backups/local_cronjobs/backup_postgres.sh $PROFILE
