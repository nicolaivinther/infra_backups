# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

PostgreSQL off-site backup system that dumps databases weekly and syncs to a remote server (Marcus) via rsync over a WireGuard VPN. Designed for a Mac mini with a ~320GB database on one plain APFS SSD (`MiniData`; the AppleRAID mirror was dropped in BAS-600 after its driver kernel-panicked), backing up to a brother's server for redundancy.

## Deploy

A merge to `main` deploys itself: the repo's runner on the Mac mini (`~/actions-runner-infra-backups`,
label `infra-backups`) runs `.github/workflows/deploy.yml`, a `git pull --ff-only` in
`~/dev/infra_backups`. Cron runs the scripts from that checkout, so they are live at once. The
LaunchDaemon scripts are root-owned copies: after a change under `local_launchdaemons/` (the run
warns) someone runs `sudo ./local_launchdaemons/install.sh` on the Mini.

## Commands

```bash
# Run backup manually (loads env, then runs the dump script)
./local_cronjobs/backup_postgres.sh

# Or run the dump script directly (requires env vars already exported)
./dump_psql_backup.sh

# View logs (persistent — survives reboot)
tail -f /Volumes/MiniBackup/pg_backups/pg_backup.log

# Did the last run succeed?
cat /Volumes/MiniBackup/pg_backups/last_run_status_daily   # or _weekly

# Install / reinstall the LaunchDaemons (WireGuard + PostgreSQL)
sudo ./local_launchdaemons/install.sh
./local_launchdaemons/setup_pg_ssh_key.sh      # once, no sudo: localhost key for the postgres launcher

# PostgreSQL boot daemon: state, launcher + postgres log, availability watchdog
sudo launchctl print system/com.nicolai.postgresql16 | grep -E "state|last exit"
grep launcher: /Users/nicolaitanghoj/Library/Logs/postgresql16.log | tail
tail -5 ~/.cron_monitor/postgres_check.log

# Manual fallback if the daemon failed (no sudo)
~/start-pg.sh

# Tunnel state
sudo wg show
route -n get 192.168.11.3          # must show a utunN interface, not en0
tail -20 /var/log/wireguard-watchdog.log
tail -20 /var/log/wireguard-nicolai-macmini.log

# Restore a backup (a table-only dump restores the same way, into the existing database)
gunzip -c database_name_YYYYMMDD_HHMM.dump.gz | pg_restore -U nicolaivinther -d database_name
```

## Architecture

- `dump_psql_backup.sh` - Main script. Runs preflight checks, then for each database in `DB_LIST`: dump → verify → transfer → verify remote → rotate.
- `local_cronjobs/backup_postgres.sh` - Cron wrapper. `cd`s into the repo, sources `.default.env` then `.development.env` (with `set -a` to export), and calls `dump_psql_backup.sh`.
- `local_launchdaemons/` - Root LaunchDaemons: two that keep the WireGuard tunnel alive, one that auto-starts PostgreSQL at boot (via `ssh localhost` — see below), plus `install.sh` to deploy them and `setup_pg_ssh_key.sh` for the launcher's key.
- `local_cronjobs/backup_ssh_cmd.sh` + `setup_backup_ssh_key.sh` - cron has no Full Disk Access, so it cannot write to `/Volumes/MiniBackup`. `backup_postgres.sh` then re-runs itself through `ssh localhost` with a key that may only run `backup_ssh_cmd.sh <profile>` (from 127.0.0.1, no shell). With Full Disk Access for `/usr/sbin/cron` the write test passes and the detour is skipped.
- `local_cronjobs/check_postgres.sh` - 5-minute cron check; Sentry alert when PostgreSQL is not accepting connections, and one start attempt per hour (see "Auto-recovery").
- `local_cronjobs/restart_runners_after_boot.sh` - 5-minute cron; restarts every GitHub Actions runner once per boot (deploys fail with `publickey` until they are restarted).
- `local_logrotate/realgm.conf` - logrotate config, run daily from cron (`cronjob.example`): pipeline logs (betting, predictions, scrapers) and `postgresql16.log`, 4 weeks each. Homebrew's logrotate is `/opt/homebrew/sbin/logrotate`, not `bin`.
- `tests/test_pg_scripts.sh` - tests for the start and check scripts with stubbed binaries: `bash tests/test_pg_scripts.sh`.
- `.default.env` - Committed defaults (DB user/list, paths, retention, Sentry DSN).
- `.development.env` - Local, gitignored overrides (`REMOTE_USER`, `REMOTE_HOST`).
- `.envrc` - direnv config; loads both env files into the interactive shell.
- Backups stored locally at `/Volumes/MiniBackup/pg_backups/` (the Mini's second internal disk, not the boot disk) and remotely at `/media/antimac/Z/pg_backups/` (Marcus renamed the disk from `Cloud` to `Z` in Aug 2026 — capital Z).
- Runs via cron in three profiles: daily at 03:30 (operational DBs, `.daily.env`), weekly Sunday at 10:00 (pinnacle_odds, `.weekly.env`) and history Sunday at 13:00 (`basketball_stats/apexium_odds`, `.history.env`).
- A `DB_LIST` entry is a database (`basketball_stats`) or one table of it (`basketball_stats/apexium_odds`, `pg_dump -t`, files `basketball_stats.apexium_odds_<date>.dump.gz`). `EXCLUDE_TABLE_DATA` (`db/table,...`) leaves those tables' rows out of a whole-database dump (`--exclude-table-data`; their structure stays in it): the daily profile leaves out `apexium_odds`, which the history profile dumps weekly.

### Ordering guarantees

Rotation only runs *after* the new dump has been verified locally and confirmed
byte-for-byte on the remote. A corrupt, truncated, or partially transferred dump
can therefore never evict a known-good backup.

### Preflight

Before dumping anything, the script checks required variables, `pg_dump` on PATH,
local free space (`MIN_FREE_GB`), SSH reachability, and that `REMOTE_PATH` is a
writable *real mount*. This matters: without it, a down tunnel means ~18GB is
dumped before the failure surfaces, and a remote disk that failed to mount after
a rebuild would silently fill the boot volume instead.

### Verification

Two checks, because neither is sufficient alone:
- `gzip -t` validates the whole compressed stream and its CRC — this is what
  catches truncation.
- `pg_restore --list` confirms the archive TOC is structurally readable.
  It reads **only the header**, so it does *not* detect truncation.

`pg_restore --list` exits as soon as it has the header, which kills `gunzip` with
SIGPIPE. That pipeline is deliberately wrapped in `( set +o pipefail; ... )` —
without it, `pipefail` fails every healthy dump.

### Alerting

On any failure the script writes `last_run_status` and sends a Sentry event
(same project as `heartbeat_server`) tagged with the database and the stage that
failed. Set `SENTRY_DSN=""` to disable; the backup still runs.

The `heartbeat_server` service is **not** suitable for this: its
`OFFLINE_THRESHOLD_MINUTES` is global (10 minutes) and `last_seen` is in-memory,
so a weekly ping would be permanently "offline".

## Key Configuration Variables

In `.default.env` (committed):
- `DB_USER` - PostgreSQL role used for `pg_dump` / `pg_restore`.
- `DB_LIST` - Comma-separated string of database names to back up.
- `BACKUP_DIR` - Local backup directory (`/Volumes/MiniBackup/pg_backups`). Not the boot disk (two ~18GB dumps filled it) and **not `/tmp`** (macOS wipes it on reboot). A `/Volumes/<disk>` path that isn't mounted fails the run before anything is written.
- `REMOTE_PATH` - Remote destination directory (default: `/media/antimac/Z/pg_backups`).
- `KEEP_LOCAL_BACKUPS` - Local retention per database (default: 1). `0` is valid and means "ship then delete": the local dump is removed once the remote copy is size-verified — the weekly profile uses this so the ~18GB pinnacle_odds dump never occupies local disk between runs.
- `KEEP_REMOTE_BACKUPS` - Remote retention per database (default: 12, ~3 months).
- `MIN_FREE_GB` - Preflight local space floor (default: 45). Profiles override it: daily 40 (two ~18GB basketball_stats dumps), weekly 25 (one in-flight ~18GB dump plus margin, since the weekly profile deletes the local copy after shipping).
- `SENTRY_DSN` / `SENTRY_ENVIRONMENT` - Failure alerting. Empty DSN disables it.

In `.development.env` (gitignored):
- `REMOTE_USER` - SSH user on the remote server.
- `REMOTE_HOST` - Address of Marcus's backup server as reached over the tunnel: `192.168.11.3`. It sits on Marcus's LAN behind the WireGuard gateway, so it is routed through the VPN (not this Mac mini's own LAN, which is `192.168.86.0/24`).

### Sizing

One full set is ~36GB compressed (basketball_stats ~17.7GB, pinnacle_odds ~17.8GB,
multisport_stats ~0.4GB, icehockey_stats ~0.02GB). The remote disk is a 938GB dedicated
volume: the weekly profile's 12 copies take ~214GB, the daily profile's 10 copies ~180GB.

Retention must comfortably exceed how long a failure can plausibly go
unnoticed. The July 2026 outage ran three weeks undetected — which a retention
of 2 would not have survived.

## WireGuard

- Tunnel config lives at `/usr/local/etc/wireguard/Nicolai_MacMini.conf` (root-owned, 0600 — contains the private key; never commit it).
- Topology: peer endpoint `62.66.180.35:51821`; this Mac mini is `192.168.3.4` inside the tunnel; `192.168.3.1` is the WireGuard gateway; Marcus's backup server is `192.168.11.3` on his LAN behind that gateway.
- **Split tunnel:** `AllowedIPs = 192.168.11.3/32, 192.168.3.1/32`, so only backup traffic uses the VPN — all other traffic (scrapers, LAN, Tailscale) stays on the normal internet. The `DNS =` line from the provider's config is intentionally omitted so the Mac mini keeps its own resolver.
- WireGuard routes by IP (`AllowedIPs`), not by port — there is no per-port toggle. To restrict to a single port, use a firewall on Marcus's server instead.
- The tunnel stays up 24/7; the backup script does not bring it up/down.

### The two daemons

Both live in `local_launchdaemons/` and are installed by `install.sh`:

1. **`com.wireguard.Nicolai_MacMini.plist`** — `wg-quick up` at boot (`RunAtLoad`).
2. **`com.wireguard.watchdog.plist`** — runs `wireguard_watchdog.sh` every 600s to recover a tunnel that dies *while the machine is running*.

**`wg-quick` MUST be referenced as `/opt/homebrew/bin/wg-quick`.** This is an
Apple Silicon Mac; there is no `/usr/local/bin/wg-quick`. The original plist used
the Intel path, so the daemon failed silently at every boot. `EnvironmentVariables/PATH`
is also required, because `wg-quick` is a shell script that shells out to `wg`
and launchd's default PATH excludes Homebrew.

`KeepAlive` is deliberately `false` on the boot daemon: `wg-quick up` exits once
the interface is configured, so `KeepAlive` would relaunch it forever. That is
precisely why the watchdog exists.

**Both plists MUST set `AbandonProcessGroup=true`.** On macOS the tunnel is a
userspace `wireguard-go` process that `wg-quick` backgrounds before exiting.
By default launchd SIGKILLs whatever remains of a job's process group when the
job exits — i.e. it kills the tunnel that was just brought up. This caused the
Aug 2026 outage: the watchdog logged "tunnel back up" every 10 minutes for days,
while each recovered tunnel was killed seconds later, and every backup failed
preflight with an SSH error.

The watchdog recycles the tunnel when the interface is missing, or the route to
`192.168.11.3` is no longer on a `utun` device. If the interface and route are
healthy but the host is unreachable, it waits for **two consecutive** failures
(~20 min) before acting — Marcus's server being down is not a reason to tear
down our end.

## PostgreSQL auto-start (BAS-179)

The cluster's data directory is `/Volumes/MiniData/postgres_data` (external
Thunderbolt SSD), so `brew services start postgresql@16` is **wrong twice**: it
points at the internal default data dir, and it would race the volume mount at
boot.

### The TCC problem

macOS TCC denies launchd-spawned processes content access to the removable
volume. `stat` works, reads fail with EPERM, and `open()` blocks instead of
erroring, so a daemon-run `postgres` hangs in `PostmasterMain → SelectConfigFiles
→ open(postgresql.conf)` — and a hung daemon child can wedge the *live*
postmaster's lock-file recheck (the 4-hour outage on 2026-07-31). Interactive
and SSH sessions work because TCC judges the **responsible process**, and
`Terminal` / `sshd` (Remote Login) hold Full Disk Access; a launchd job is its
own responsible process and hits the per-binary deny rows in the TCC dbs.

**Never run `postgres`/`pg_ctl` directly from launchd, cron, a LaunchAgent or
a login item.** All of them hit the same deny. The daemon did exactly that
until 2026-08-26 (and was reinstalled by accident on 2026-08-25, respawning
hung postgres processes for a day).

### How it works now: start through `ssh localhost`

`com.nicolai.postgresql16.plist` runs `/usr/local/libexec/start_postgres_minidata.sh`
as `nicolaitanghoj` at boot (`RunAtLoad`, one-shot, no `KeepAlive`). The
launcher waits for `/Volumes/MiniData` (up to 5 min) and for sshd (up to 2
min), then runs `ssh -i ~/.ssh/pg_autostart_ed25519 127.0.0.1`, retrying up
to 5 times. That key is restricted in `~/.ssh/authorized_keys` to
`from="127.0.0.1,::1"`, no pty/forwarding, and the forced command
`/usr/local/libexec/pg_autostart_cmd.sh` (root-owned, installed by
`install.sh`), which runs `pg_ctl start` — or exits 0 if a postmaster is
already running. "Running" means the PID in `postmaster.pid` is a `postgres`
process: after a crash that PID can belong to an unrelated process, and
`pg_ctl` would refuse to start (the 7-hour outage on 2026-12-08), so a stale
file is moved aside to `postmaster.pid.stale-<time>`. After a start the
command exits 0 only once `pg_isready` answers, and the launcher logs success
only after its own `pg_isready` check. Because the postmaster is exec'd under sshd, it inherits
sshd's Full Disk Access; `pg_ctl` detaches it, and TCC responsibility is fixed
at exec, so it keeps working after the ssh session ends.

Verified 2026-08-26 with a LaunchAgent probe: direct `cat PG_VERSION` from
launchd → `Operation not permitted`; the same via `ssh localhost` → OK.

Why this beats the GUI Full Disk Access grant: no Screen Sharing needed, and
the grant is not pinned to a Cellar path, so a Homebrew `postgresql@16`
upgrade cannot silently break boot. It does depend on **Remote Login staying
enabled** and on the key line in `authorized_keys` — `setup_pg_ssh_key.sh`
recreates it (run without sudo, after `install.sh`).

Nothing supervises the running postmaster. That is what
`local_cronjobs/check_postgres.sh` is for: cron every 5 min, `pg_isready`
over TCP (no volume access, so TCC does not apply), Sentry alert on first
failure, hourly reminders, recovery event. Fallback start: `~/start-pg.sh`.

### Auto-recovery

From the second failed check on, when no `postgres` process exists at all,
`check_postgres.sh` starts PostgreSQL through the same localhost key (so the
forced command and its stale-pid handling apply), at most once an hour, and
reports the attempt in the alert. **Before a planned stop, create
`~/.cron_monitor/pg_maintenance`** (and delete it afterwards), or the check
restarts PostgreSQL in the middle of the maintenance.

Logs: launcher lines are prefixed `launcher:` in
`/Users/nicolaitanghoj/Library/Logs/postgresql16.log`, alongside postgres's own.

## Incident: July 2026 — three weeks of silent backup loss

Worth understanding, because most of the hardening above exists because of it.

| Date | Event |
|---|---|
| Jun 22 | Split-tunnel migration; tunnel brought up **manually**, masking the broken daemon |
| Jun 28, Jul 5 | Backups succeed on that manually-started tunnel |
| **Jul 10 12:58** | Reboot. Broken daemon can't restore the tunnel |
| Jul 12, 19, 26 | Three backups fail silently |
| Jul 31 | Discovered; daemon path fixed, watchdog + preflight + alerting added |

Four independent failures had to line up: the wrong `wg-quick` path, no
mid-session tunnel recovery, logs on a volume wiped by reboot, and no alert on
failure. Each one is addressed above.

Note that SSH key auth and the remote mount were both **fine** throughout — a
down tunnel makes every symptom look like an auth or mount problem. Check
`route -n get 192.168.11.3` before suspecting credentials.
