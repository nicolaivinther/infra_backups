#!/usr/bin/env bash
# Tests for dump_psql_backup.sh's pg_dump_target / dump_file_base (BAS-725), without postgres:
# the two functions are cut out of the script and run on their own.
# Run: bash tests/test_dump_targets.sh

set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
eq() {  # eq <name> <expected> <actual>
    if [ "$2" == "$3" ]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: $1: '$3' != '$2'"; fi
}

eval "$(sed -n '/^pg_dump_target() {/,/^}/p; /^dump_file_base() {/,/^}/p' "$REPO/dump_psql_backup.sh")"

EXCLUDE_TABLE_DATA=""
eq "whole db" "basketball_stats" "$(pg_dump_target basketball_stats)"
EXCLUDE_TABLE_DATA="basketball_stats/apexium_odds"
eq "excluded table data" "--exclude-table-data=apexium_odds basketball_stats" \
    "$(pg_dump_target basketball_stats)"
eq "other db untouched" "pinnacle_odds" "$(pg_dump_target pinnacle_odds)"
EXCLUDE_TABLE_DATA="basketball_stats/apexium_odds,basketball_stats/big_log"
eq "two excluded tables" \
    "--exclude-table-data=apexium_odds --exclude-table-data=big_log basketball_stats" \
    "$(pg_dump_target basketball_stats)"
eq "table only" "-t apexium_odds basketball_stats" "$(pg_dump_target basketball_stats/apexium_odds)"
eq "file base db" "basketball_stats" "$(dump_file_base basketball_stats)"
eq "file base table" "basketball_stats.apexium_odds" "$(dump_file_base basketball_stats/apexium_odds)"

echo "passed ${PASS}, failed ${FAIL}"
[ "$FAIL" -eq 0 ]
