# rac-service-failback

A small, dependency-free shell script that detects **Oracle RAC services running on a non-preferred instance** (typically after a node failure and automatic failover) and safely relocates them back to their preferred instance.

One POSIX `sh` script for **Solaris** and **Linux**. Tested on **Solaris 11.4** and **Red Hat Enterprise Linux 8.6** (Oracle 19c).

> **Safe by default:** without an execute switch the script only reports drift and prints the `srvctl` command that would fix it. Nothing is changed.

---

## Features

### Detection
- Reads each service's **preferred instances** from `srvctl config service`
- Reads the **actual running instance(s)** from `srvctl status service`
- Reports every service running on a non-preferred instance, together with the exact `srvctl relocate service` command to fix it
- Verifies the target preferred instance is **up** before proposing a relocation
- Reports `WAIT` when no preferred instance is available yet (no blind relocation)
- Optional single-service mode (`-s <service>`)

### Safety model
- **Report-only by default** - zero changes unless `-x` is given
- **Interactive confirmation** (`y/N`) before every relocation
- **Unattended runs must be explicit**: `-y` is required when not on a terminal (e.g. cron); otherwise the script refuses to execute
- **`-force` is opt-in** (`-f`) and prints a warning that sessions will be disconnected immediately
- **Hold file** (`/tmp/rac_failback.hold`, configurable): while it exists, execution is refused and the script stays report-only. Use it during patching or any deliberate service move so the script never undoes it
- **Post-relocation verification**: confirms the service is actually running on the target instance
- **Never starts a stopped service** and **never touches disabled services**
- **Policy-managed services are skipped** (no preferred instances)
- **Single-run lock** (atomic `mkdir` with stale-lock detection) when executing
- Does not modify service configuration (preferred/available instances); `srvctl relocate` moves the running service only

### Operations and integration
- **Audit log** with timestamp, mode, executing user and every decision (`DRIFT`, `CMD`, `WAIT`, `SKIP`, `ERROR`)
- **Exit codes for monitoring/automation**

  | Code | Meaning |
  |------|---------|
  | 0 | No drift |
  | 1 | Usage error or `srvctl` failure |
  | 2 | Drift remains (report-only, declined, or no target available) |
  | 3 | At least one relocation failed |

- Summary line per run: `drift / relocated / remaining / declined / failed`
- Suitable as a building block for monitoring checks (e.g. an OEM Metric Extension) or runbooks

### Portability
- Pure POSIX `sh`: no bash, arrays, `flock`, process substitution or GNU-only options
- Re-executes itself under `/usr/xpg4/bin/sh` when present (Solaris)
- Uses XPG4 tools first in `PATH` on Solaris (`grep`, `awk`, `sed`, `tr`)
- `srvctl` calls are isolated from the script's stdin, so the service loop cannot be consumed by a child process

---

## Usage

```sh
# Report only (default) - nothing is changed
./rac_service_failback_v2.sh -d ORCL

# Check a single service
./rac_service_failback_v2.sh -d ORCL -s mysvc

# Execute with confirmation before each relocation
./rac_service_failback_v2.sh -d ORCL -x

# Unattended execution in an approved window (use with care)
./rac_service_failback_v2.sh -d ORCL -x -y

# Also disconnect sessions immediately (srvctl -force)
./rac_service_failback_v2.sh -d ORCL -x -f

# Block execution during maintenance
touch /tmp/rac_failback.hold
```

| Option | Description |
|--------|-------------|
| `-d` | `db_unique_name` (required) |
| `-s` | Limit to one service |
| `-x` | Execute relocations (asks `y/N` for each) |
| `-y` | With `-x`: do not ask (non-interactive) |
| `-f` | With `-x`: add `-force` to `srvctl relocate` |

### Environment

| Variable | Default | Purpose |
|----------|---------|---------|
| `ORACLE_HOME` | set inside the script - adjust it | Location of `srvctl` |
| `LOG_DIR` | `/tmp` | Log directory (`rac_service_failback_<db>.log`) |
| `HOLD_FILE` | `/tmp/rac_failback.hold` | Maintenance hold file |

Run as the database software owner. Note that cron provides a minimal environment, so set `ORACLE_HOME` explicitly.

---

## Example output

```
[INFO]  ===== check started: DB=ORCL mode=REPORT-ONLY user=oracle force=no =====
[DRIFT] svcA: on ORCL2 (preferred: ORCL1) -> target ORCL1
[CMD]   srvctl relocate service -d ORCL -s svcA -oldinst ORCL2 -newinst ORCL1
[INFO]  svcC: disabled - skipped
[INFO]  ===== summary: drift=1 relocated=0 remaining=1 declined=0 failed=0 =====
```

---

## Tested on

| Platform | Status |
|----------|--------|
| Solaris 11.4 | Run and verified on a real Oracle RAC environment |
| Red Hat Enterprise Linux 8.6 + Oracle 19c | Run and verified on a real Oracle RAC environment |
| Other Linux distributions | Not tested on real systems; logic was also validated with a mocked `srvctl` (report-only, refusal without a terminal, hold file, execute with `-y`). Feedback is welcome |
| Solaris 10 | Written to be Bourne-shell safe (re-executes under `/usr/xpg4/bin/sh`), but not tested |

---

## Requirements and limitations

- Oracle RAC with **admin-managed** databases (services with preferred/available instances)
- `srvctl` syntax for **12c / 19c** (`-oldinst` / `-newinst`). For 11g, replace with `-i <old> -t <new>`
- Output parsing relies on the standard `srvctl config/status service` text format; verify it on your version with report-only mode first
- Relocation behaviour (session draining, failover) depends on each service's own attributes (`drain_timeout`, `stopoption`, `failovertype`, TAC/AC). Applications without FAN/TAC/AC may see disconnects

---

## Disclaimer

Relocating services in a production environment can disconnect sessions. Always run in report-only mode first, test in a non-production environment, and follow your organization's change-management process. Provided as is, without warranty.
