# disk-risk.sh

Ranks physical disks by failure risk and by how fast their SMART error
counters are deteriorating.

## What it does

1. Finds physical disks with `lsblk`, or uses the devices you pass in.
2. Reads SMART health, ATA attributes, the NVMe health log and SAS grown
   defects with `smartctl`.
3. Counts kernel I/O errors per device from `dmesg`.
4. Keeps a small counter history per disk serial under `/var/lib/disk-risk`.
5. Computes new bad sectors per day, plus a weighted risk score from 0 to 100.

## Requirements

- bash 4 or newer
- smartmontools (`smartctl`)
- util-linux (`lsblk`)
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
17 * * * * root /root/disk-risk.sh --json >/var/log/disk-risk.json 2>&1
```

## Table columns

| Column | Meaning |
|---|---|
| `RISK` | Weighted score, 0 to 100 |
| `DEVICE` | Kernel device name |
| `SERIAL` | Drive serial, shortened to 12 characters |
| `MODEL` | Model string, shortened to 20 characters |
| `TYPE` | HDD, SSD or NVMe |
| `WEAR` | Endurance used for SSD and NVMe, `-` when not reported |
| `TEMP` | Current drive temperature in °C, `-` when not reported |
| `AGE(h)` | Power-on hours |
| `REALLOC` | Reallocated sectors, or grown defects on SAS |
| `PENDING` | Sectors waiting for reallocation |
| `UNCORR` | Offline uncorrectable sectors |
| `NEW/DAY` | New bad sectors per day, `~` marks a lifetime estimate |
| `STATE` | OK, WATCH, DEGRADED or CRITICAL |

## Scoring inputs

- Overall SMART health failure or an NVMe critical warning
- Reallocated, pending and offline-uncorrectable sectors
- NVMe media and data-integrity errors
- Reported uncorrectable errors, command timeouts and UDMA CRC errors
- SSD or NVMe endurance used, spare blocks and temperature (from 55 °C, and
  more heavily from 65 °C)
- Power-on hours for HDDs
- Kernel I/O and medium error counts
- Rate of new bad sectors per day

Score bands: 0 to 19 OK, 20 to 39 WATCH, 40 to 69 DEGRADED, 70 to 100 CRITICAL.

## History and the rate column

Counters are stored per serial, so a device rename does not lose history.
The rate uses the oldest sample in the trend window (default: at least 6 hours
old and at most 30 days old; see `DISK_RISK_MIN_TREND` and
`DISK_RISK_MAX_TREND`). Up to 96 samples are kept per disk. With no usable
history the script falls back to a lifetime average and marks the value with
`~`.

## Options

| Option | Effect |
|---|---|
| `--devices LIST` | Inspect only these devices |
| `--all` | Show details for every disk |
| `--top N` | Show the N riskiest disks |
| `--min-score N` | Hide disks below score N |
| `--sort risk\|rate` | Sort by risk or by deterioration rate |
| `--state-dir DIR` | Store history in DIR |
| `--no-state` | Disable history reads and writes |
| `--no-dmesg` | Skip kernel I/O error counts |
| `--watch [SEC]` | Refresh continuously (default 30 s) |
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

If the history directory is not writable, the script falls back to
`$XDG_CACHE_HOME/disk-risk` (or `~/.cache/disk-risk`).

## Exit codes

| Code | Meaning |
|---|---|
| 0 | All disks OK |
| 1 | At least one disk in WATCH |
| 2 | At least one disk DEGRADED |
| 3 | At least one disk CRITICAL |
| 4 | No disk could be inspected (or none found) |

## Notes and limits

- Disks behind a RAID controller usually need a type suffix such as
  `-d megaraid,0`. Add a wrapper if you need this.
- USB bridges may expose no SMART data. Try a `-d sat` option for those.
- SMART is predictive, not a guarantee. Keep backups independent of this tool.
- The first run cannot know a recent trend. Schedule it regularly for that.
