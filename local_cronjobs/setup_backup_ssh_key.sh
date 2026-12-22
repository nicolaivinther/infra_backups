#!/bin/bash
# One-time setup (no sudo) of the localhost SSH key the backup runs through while cron has no Full
# Disk Access (see backup_ssh_cmd.sh). Like the postgres launcher's key: it can only connect from
# this machine and only run the forced command — no shell, no pty, no forwarding.
set -euo pipefail

SSH_DIR="$HOME/.ssh"
KEY="$SSH_DIR/pg_backup_ed25519"
CMD="/Users/nicolaitanghoj/dev/infra_backups/local_cronjobs/backup_ssh_cmd.sh"
AK="$SSH_DIR/authorized_keys"
TAG="pg-backup-localhost"

[ -x "$CMD" ] || { echo "ERROR: $CMD missing or not executable" >&2; exit 1; }
mkdir -p "$SSH_DIR"; chmod 700 "$SSH_DIR"
[ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N "" -C "$TAG" -f "$KEY"
PUB=$(cut -d' ' -f1,2 "$KEY.pub")
LINE="command=\"$CMD\",from=\"127.0.0.1,::1\",no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty $PUB $TAG"
touch "$AK"
grep -v " ${TAG}\$" "$AK" > "$AK.tmp" || true
echo "$LINE" >> "$AK.tmp"
mv "$AK.tmp" "$AK"; chmod 600 "$AK"
echo "authorized_keys entry installed. Test (refused profile, runs nothing):"
echo "  ssh -o BatchMode=yes -i $KEY 127.0.0.1 nope"
