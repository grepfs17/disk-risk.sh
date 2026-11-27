# disk-risk.sh

Ranks physical disks by failure risk and by how fast their SMART error
counters are deteriorating.

## What it does

1. Finds physical disks with `lsblk`, or uses the devices you pass in.
2. Reads SMART health, ATA attributes, the NVMe health log and SAS grown
   defects with `smartctl`.
3. Counts kernel I/O errors per device from `dmesg`.
4. Keeps counter history under `/var/lib/disk-risk`, keyed by serial when
   available.
5. Computes new bad sectors per day, plus a weighted risk score from 0 to 100.

## Requirements

- bash 4 or newer
- smartmontools (`smartctl`)
- util-linux (`lsblk`; `flock` is used when available)
- coreutils (`timeout`, `mktemp`, `fold`, `tr`, ...)
- `awk`, `grep`, `sed`
- root for SMART access and `dmesg`

## Usage

```bash
chmod +x disk-risk.sh
sudo ./disk-risk.sh
sudo ./disk-risk.sh --all
sudo ./disk-risk.sh --sort rate
sudo ./disk-risk.sh --watch 60
sudo ./disk-risk.sh --json
sudo ./disk-risk.sh --devices sda,sdb
```

Hourly cron entry to build a real trend:

```cron
17 * * * * root /root/disk-risk.sh --json >/var/log/disk-risk.json 2>>/var/log/disk-risk.err
```

## Table columns

| Column | Meaning |
|---|---|
| `RISK` | Weighted score, 0 to 100 |
| `DEVICE` | Kernel device name |
| `SERIAL` | Drive serial, shortened to 12 characters |
| `MODEL` | Model string, shortened to 20 characters |
| `TYPE` | HDD, SSD, NVMe or `?` |
| `WEAR` | Endurance used, as reported by the drive, `-` when not reported |
| `TEMP` | Current drive temperature in °C, `-` when not reported |
| `AGE(h)` | Power-on hours |
| `REALLOC` | Reallocated sectors, or grown defects on SAS |
| `PENDING` | Sectors waiting for reallocation |
| `UNCORR` | Offline uncorrectable sectors |
| `NEW/DAY` | New bad sectors per day, `~` marks a lifetime estimate |
| `STATE` | OK, WATCH, DEGRADED, CRITICAL or UNKNOWN |

## Scoring inputs

- Overall SMART health failure or an NVMe critical warning
- smartctl status bits for prefail attributes, past thresholds, the error log
  and the self-test log
- Reallocated, pending and offline-uncorrectable sectors
- NVMe media and data-integrity errors; NVMe error-log entries are reported but
  not scored, because they can include ordinary command errors
- Reported uncorrectable errors, command timeouts and UDMA CRC errors
- SSD or NVMe endurance used, spare blocks and temperature (from 55 °C, and
  more heavily from 65 °C)
- Power-on hours for HDDs and SAS drives
- Kernel I/O and medium error counts
- Rate of new bad sectors per day

Score bands: 0 to 19 OK, 20 to 39 WATCH, 40 to 69 DEGRADED, 70 to 100 CRITICAL.

## History and the rate column

Counters are keyed by serial when the drive reports one, so a device rename
does not lose history. Without a serial, model and capacity are used, then the
device name as a last resort. The rate uses the oldest valid sample in the trend
window (default: at least 6 hours old and at most 30 days old; see
`DISK_RISK_MIN_TREND` and `DISK_RISK_MAX_TREND`). Samples inside the trend
window are kept; watch mode does not write history, so a long `--watch` session
cannot prune the samples collected by cron. History files are written with mode
0600 and serialized with `flock` when it is available. With no usable history
the script falls back to a lifetime average and marks the value with `~`.

## Options

| Option | Effect |
|---|---|
| `--devices LIST` | Inspect only these devices (comma separated, or quote a space separated list) |
| `--all` | Show details for every disk |
| `--top N` | Show the N riskiest disks |
| `--min-score N` | Hide disks below score N |
| `--sort risk\|rate` | Sort by risk or by deterioration rate |
| `--state-dir DIR` | Store history in DIR |
| `--no-state` | Disable history reads and writes |
| `--no-dmesg` | Skip kernel I/O error counts |
| `--dmesg-age SEC` | Only count kernel messages from the last SEC seconds (default: since boot) |
| `--watch [SEC]` | Refresh continuously (default 30 s; not compatible with `--json`) |
| `--interval SEC` | Refresh interval for watch mode |
| `--json` | Machine readable output |
| `--no-color` | Disable colors |
| `-h`, `--help` | Show help |
| `-V`, `--version` | Show version |

Environment variables (used as defaults when the option is not given):

| Variable | Effect |
|---|---|
| `DISK_RISK_STATE_DIR` | History directory instead of `/var/lib/disk-risk` |
| `DISK_RISK_SMART_TIMEOUT` | `smartctl` timeout in seconds, default 25 |
| `DISK_RISK_MIN_TREND` | Minimum history window in seconds, default 21600 (6 h) |
| `DISK_RISK_MAX_TREND` | Maximum history window in seconds, default 2592000 (30 d) |
| `DISK_RISK_DMESG_MAX_AGE` | Ignore kernel messages older than this many seconds, default 0 (since boot) |

If the history directory is not writable, the script falls back to
`$XDG_CACHE_HOME/disk-risk` (or `~/.cache/disk-risk`).

## Exit codes

| Code | Meaning |
|---|---|
| 0 | All disks OK |
| 1 | At least one disk in WATCH, or no SMART data for a disk |
| 2 | At least one disk DEGRADED |
| 3 | At least one disk CRITICAL |
| 4 | No disk could be inspected (or none found) |

## Notes and limits

- Disks behind a RAID controller usually need a type suffix such as
  `-d megaraid,0`. Add a wrapper if you need this.
- USB bridges may expose no SMART data. Try a `-d sat` option for those.
- If `dmesg` is restricted, the report says so; kernel I/O error counts are
  then unavailable rather than silently reported as zero. `--dmesg-age` limits
  the scan to recent messages using dmesg's default relative timestamps; the
  physical device name is still used, so device-mapper/RAID logs may not
  attribute every error perfectly.
- In JSON output, unknown temperature and spare values are `null`, and
  `dmesg_available` shows whether kernel error counts could be read.
  `ssd_wear_source` is `vendor`, `nvme` or `none`; `smart_exit_status` exposes
  the raw smartctl status bits.
- History is keyed by serial. If a bridge hides the serial, model and capacity
  are used instead, then the device name as a last resort.
- `--top N` is applied after `--min-score`, so it shows up to N disks that pass
  the score filter.
- SMART is predictive, not a guarantee. Keep backups independent of this tool.
- The first run cannot know a recent trend. Schedule it regularly for that.

## Tests

`./tests/run-tests.sh` runs the suite using captured `smartctl`, `lsblk` and
`dmesg` fixtures, so it does not need real disks or root.
