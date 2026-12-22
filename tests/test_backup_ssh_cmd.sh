#!/usr/bin/env bash
# The localhost backup key's forced command accepts only a profile name (no postgres, no ssh needed).
# Run: bash tests/test_backup_ssh_cmd.sh
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
for bad in "nope" "daily; rm -rf /" "\$(id)" "weekly history"; do
    SSH_ORIGINAL_COMMAND="$bad" bash "$REPO/local_cronjobs/backup_ssh_cmd.sh" >/dev/null 2>&1
    if [ $? -eq 2 ]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: '$bad' not refused"; fi
done
echo "passed ${PASS}, failed ${FAIL}"
[ "$FAIL" -eq 0 ]
