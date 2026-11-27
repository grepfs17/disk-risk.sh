#!/usr/bin/env bash
#
# disk-risk.sh - rank disks by how likely they are to fail, including how fast
#                their SMART error counters are currently deteriorating.
#
# What it does
#   1. Enumerates physical disks (lsblk) or a list you provide.
#   2. Reads SMART health + attributes (ATA) or NVMe health log via smartctl.
#   3. Counts real I/O errors reported by the kernel for each device (dmesg).
#   4. Keeps a small history of error counters per disk, so it can compute the
#      *rate* of new bad sectors per day (not just the lifetime total).
#   5. Produces a weighted 0-100 risk score and a ranked table, and tells you
#      what to do about the worst disks.
#
# "Falling rate" comes from the history under --state-dir. The first run has no
# history yet, so it falls back to a lifetime average (bad sectors / power-on
# hours) and marks the rate with '~'. Run it from cron/systemd-timer (e.g.
# hourly) and the 'delta/day' column becomes a true recent trend.
#
# Dependencies: bash >= 4, smartmontools, util-linux (lsblk), coreutils.
#               Optional: dmesg (root) for kernel I/O error counts.
#
# Exit status: 0 = all healthy, 1 = watch or no SMART data, 2 = degraded,
#              3 = at least one critical disk, 4 = no disks could be inspected.
#
# Examples
#   sudo ./disk-risk.sh                    # one-shot report
#   sudo ./disk-risk.sh --all              # details for every disk
#   sudo ./disk-risk.sh --watch 60         # refresh every 60s
#   sudo ./disk-risk.sh --json | ...       # machine readable
#   sudo ./disk-risk.sh --devices /dev/sda,/dev/sdb
#
# Typical cron entry (hourly, keeps the trend data fresh). Keep stderr out of
# the JSON file:
#   17 * * * * root /root/disk-risk.sh --json >/var/log/disk-risk.json 2>>/var/log/disk-risk.err
#
# Note: disks behind a RAID controller usually need a type suffix, e.g.
#   smartctl -d megaraid,0 /dev/bus/0
# Add such devices yourself with a wrapper or patch collect() if needed.
#
set -o pipefail
# Deliberately no 'set -e': smartctl uses non-zero exit codes as status bits
# (e.g. a failing disk is expected to return 8) and many fields are optional.
# Deliberately no 'set -u': values like an absent serial are normal.

if ((BASH_VERSINFO[0] < 4)); then
    printf '%s: bash 4+ required (associative arrays)\n' "${0##*/}" >&2
    exit 1
fi

PROG=${0##*/}
VERSION=1.2

# ---------------------------------------------------------------------------
# Defaults / options
# ---------------------------------------------------------------------------
STATE_DIR=${DISK_RISK_STATE_DIR:-/var/lib/disk-risk}
SMART_TIMEOUT=${DISK_RISK_SMART_TIMEOUT:-25}
MIN_TREND_SECONDS=${DISK_RISK_MIN_TREND:-21600}   # 6h: ignore shorter windows
MAX_TREND_SECONDS=${DISK_RISK_MAX_TREND:-2592000} # 30d: cap trend window
DMESG_MAX_AGE=${DISK_RISK_DMESG_MAX_AGE:-0}       # 0 = since boot
[[ $SMART_TIMEOUT =~ ^[0-9]+$ ]] || SMART_TIMEOUT=25
[[ $MIN_TREND_SECONDS =~ ^[0-9]+$ ]] || MIN_TREND_SECONDS=21600
[[ $MAX_TREND_SECONDS =~ ^[0-9]+$ ]] || MAX_TREND_SECONDS=2592000
[[ $DMESG_MAX_AGE =~ ^[0-9]+$ ]] || DMESG_MAX_AGE=0
SMART_TIMEOUT=$((10#$SMART_TIMEOUT))
MIN_TREND_SECONDS=$((10#$MIN_TREND_SECONDS))
MAX_TREND_SECONDS=$((10#$MAX_TREND_SECONDS))
DMESG_MAX_AGE=$((10#$DMESG_MAX_AGE))

OPT_JSON=0
OPT_COLOR=auto
OPT_DMESG=1
OPT_ALL=0
OPT_TOP=0
OPT_MIN=0
OPT_WATCH=0
OPT_INTERVAL=30
OPT_STATE=1
SORT_MODE=risk

USER_DEVS=()

# ---------------------------------------------------------------------------
# Globals (per-device associative arrays, reset for every collection pass)
# ---------------------------------------------------------------------------
DEVICES=()
DMESG_LOG=""
DMESG_STATUS="disabled"
STATE_WARNED=0
declare -A D_MODEL D_SERIAL D_TYPE D_SIZE D_POH D_TEMP
declare -A D_REALLOC D_PENDING D_OFFUNC D_REPUNC D_CMD_TO D_CRC
declare -A D_WEAR D_WEAR_KNOWN D_WEAR_SRC D_SPARE D_MEDIA D_ERRL D_CRIT D_HEALTH D_FAILING
declare -A D_PREFAIL D_PREFAIL_PAST D_SMART_ERRLOG D_SELFTEST_ERR D_SMART_RC
declare -A D_IOERR D_IOERR_MED D_NOTES D_SMART_OK
declare -A D_SCORE D_STATE D_REASONS D_ACTION D_RATE D_RATE_SRC

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
usage() {
    cat <<EOF
$PROG $VERSION - detect failing disks and rank them by risk and deterioration rate

Usage: $PROG [options]

Options:
  --devices LIST     Comma separated or quoted space separated devices
                     (default: all physical disks)
  --all              Show details for every disk, not only unhealthy ones
  --top N            Only show the N riskiest disks
  --min-score N      Hide disks with a risk score below N
  --sort MODE        'risk' (default) or 'rate' (fastest deterioration first)
  --state-dir DIR    Where to keep counter history (default: $STATE_DIR)
  --no-state         Do not read/write history (rate = lifetime estimate only)
  --no-dmesg         Do not scan kernel log for I/O errors
  --dmesg-age SEC    Only count kernel messages from the last SEC seconds
                     (default: since boot)
  --watch [SEC]      Refresh continuously (default interval: ${OPT_INTERVAL}s;
                     not compatible with --json)
  --interval SEC     Refresh interval in seconds for --watch
  --json             Machine readable output
  --no-color         Disable colors
  -h, --help         This help
  -V, --version      Version

Score: 0-19 OK, 20-39 WATCH, 40-69 DEGRADED, 70-100 CRITICAL.
Exit:  0 all OK, 1 watch/no-SMART, 2 degraded, 3 critical, 4 nothing inspected.
EOF
}

die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

state_warn() { # one diagnostic per run, so --watch does not spam
    ((STATE_WARNED)) && return 0
    printf '%s: %s\n' "$PROG" "$*" >&2
    STATE_WARNED=1
}

num() { # leading digits -> base-10 integer ("" -> 0); strips leading zeros
    local v=${1%%[!0-9]*}
    v=${v:-0}
    printf '%s' "$((10#$v))"
}

json_escape() { # string -> JSON-safe; remaining C0 controls become spaces
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=$(printf '%s' "$s" | LC_ALL=C tr '\001-\037' ' ')
    printf '%s' "$s"
}

sanitize() { # safe filename fragment
    local s=$1
    s=${s//\//_}
    s=${s//[^A-Za-z0-9._-]/_}
    printf '%s' "$s"
}

dmesg_recent() { # log, max_age_seconds, uptime_seconds -> filtered log
    local log=$1 max_age=$2 uptime=$3 min_ts
    if ((max_age <= 0)); then
        printf '%s' "$log"
        return 0
    fi
    min_ts=$((uptime - max_age))
    ((min_ts < 0)) && min_ts=0
    LC_ALL=C awk -v min="$min_ts" '
        {
            # dmesg default format: [  123.456789] message ...
            if (match($0, /^\[[ ]*[0-9]+/)) {
                ts = substr($0, RSTART + 1, RLENGTH - 1)
                gsub(/[^0-9]/, "", ts)
                if ((ts + 0) >= min) print
            } else {
                print
            }
        }' <<<"$log"
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
parse_args() {
    while (($#)); do
        case $1 in
            -h|--help)    usage; exit 0 ;;
            -V|--version) echo "$PROG $VERSION"; exit 0 ;;
            --json)       OPT_JSON=1; OPT_COLOR=0 ;;
            --no-color)   OPT_COLOR=0 ;;
            --no-dmesg)   OPT_DMESG=0 ;;
            --dmesg-age)
                          [[ ${2:-} =~ ^[0-9]+$ ]] || die "--dmesg-age needs seconds"
                          DMESG_MAX_AGE=$(num "$2"); shift ;;
            --no-state)   OPT_STATE=0 ;;
            --all)        OPT_ALL=1 ;;
            --top)        [[ ${2:-} =~ ^[0-9]+$ ]] || die "--top needs a number"
                          OPT_TOP=$(num "$2"); shift ;;
            --min-score)  [[ ${2:-} =~ ^[0-9]+$ ]] || die "--min-score needs a number"
                          OPT_MIN=$(num "$2"); shift ;;
            --sort)       case ${2:-} in
                              risk|rate) SORT_MODE=$2 ;;
                              *) die "--sort must be 'risk' or 'rate'" ;;
                          esac
                          shift ;;
            --state-dir)  [[ -n ${2:-} ]] || die "--state-dir needs a path"
                          STATE_DIR=$2; shift ;;
            --devices)
                          [[ -n ${2:-} ]] || die "--devices needs a list"
                          IFS=', ' read -r -a USER_DEVS <<<"$2"; shift ;;
            --watch)
                          OPT_WATCH=1
                          if [[ ${2:-} =~ ^[0-9]+$ ]]; then OPT_INTERVAL=$(num "$2"); shift; fi ;;
            --interval)
                          [[ ${2:-} =~ ^[0-9]+$ ]] || die "--interval needs seconds"
                          OPT_INTERVAL=$(num "$2"); shift ;;
            *) die "unknown option: $1 (try --help)" ;;
        esac
        shift
    done

    if ((OPT_WATCH && OPT_JSON)); then
        die "--watch and --json are incompatible (JSON is one document)"
    fi
    if ((OPT_INTERVAL < 1)); then
        printf '%s: warning: interval must be at least 1s; using 1s\n' "$PROG" >&2
        OPT_INTERVAL=1
    fi

    if [[ $OPT_COLOR == auto ]]; then
        if [[ -t 1 && ${TERM:-dumb} != dumb ]]; then OPT_COLOR=1; else OPT_COLOR=0; fi
    fi

    if ((OPT_STATE)); then
        if ! ( umask 077; mkdir -p -- "$STATE_DIR" 2>/dev/null ) || [[ ! -w $STATE_DIR ]]; then
            # Fall back to a per-user cache dir rather than failing.
            STATE_DIR=${XDG_CACHE_HOME:-$HOME/.cache}/disk-risk
            if ! ( umask 077; mkdir -p -- "$STATE_DIR" 2>/dev/null ) || [[ ! -w $STATE_DIR ]]; then
                OPT_STATE=0
            fi
        fi
    fi
}

# ---------------------------------------------------------------------------
# Device discovery
# ---------------------------------------------------------------------------
discover_devices() {
    if ((${#USER_DEVS[@]})); then
        local d
        DEVICES=()
        for d in "${USER_DEVS[@]}"; do
            [[ $d == /* ]] || d=/dev/$d
            DEVICES+=("$d")
        done
        return
    fi
    local list
    list=$(lsblk -d -n -p -o NAME,TYPE 2>/dev/null |
           awk '$2=="disk"{print $1}' |
           grep -Ev '/(loop|zram|ram|sr|fd|md|dm-)[0-9]')
    if [[ -z $list ]]; then
        # Reached when lsblk exists but its -p option is unavailable (e.g.
        # busybox). The primary dependency check still guarantees lsblk.
        list=$(lsblk -d -n -o NAME 2>/dev/null | sed 's|^|/dev/|' |
               grep -Ev '/dev/(loop|zram|ram|sr|fd|md|dm-)[0-9]')
    fi
    mapfile -t DEVICES <<<"$list"
}

# ---------------------------------------------------------------------------
# Per-device collection
# ---------------------------------------------------------------------------
init_device() {
    local dev=$1
    D_MODEL[$dev]="unknown"; D_SERIAL[$dev]=""; D_TYPE[$dev]="?"
    D_SIZE[$dev]=0; D_POH[$dev]=0; D_TEMP[$dev]=0
    D_REALLOC[$dev]=0; D_PENDING[$dev]=0; D_OFFUNC[$dev]=0
    D_REPUNC[$dev]=0; D_CMD_TO[$dev]=0; D_CRC[$dev]=0
    D_WEAR[$dev]=0; D_WEAR_KNOWN[$dev]=0; D_WEAR_SRC[$dev]="none"; D_SPARE[$dev]=-1; D_MEDIA[$dev]=0; D_ERRL[$dev]=0
    D_CRIT[$dev]=0; D_HEALTH[$dev]="unknown"; D_FAILING[$dev]=0
    D_PREFAIL[$dev]=0; D_PREFAIL_PAST[$dev]=0
    D_SMART_ERRLOG[$dev]=0; D_SELFTEST_ERR[$dev]=0; D_SMART_RC[$dev]=0
    D_IOERR[$dev]=0; D_IOERR_MED[$dev]=0; D_NOTES[$dev]=""
    D_SMART_OK[$dev]=0
    D_SCORE[$dev]=0; D_STATE[$dev]="OK"; D_REASONS[$dev]=""
    D_ACTION[$dev]=""; D_RATE[$dev]=0; D_RATE_SRC[$dev]="none"
}

# Fill type/size from lsblk (fast, works even if smartctl cannot open).
fill_lsblk_info() {
    local dev=$1 base rota size
    base=$(basename "$dev")
    read -r rota size < <(lsblk -d -n -b -o ROTA,SIZE "$dev" 2>/dev/null)
    if [[ ${rota:-} == 1 ]]; then D_TYPE[$dev]="HDD"; elif [[ $base == nvme* ]]; then D_TYPE[$dev]="NVMe"; elif [[ -n ${rota:-} ]]; then D_TYPE[$dev]="SSD"; fi
    [[ ${size:-} =~ ^[0-9]+$ ]] && D_SIZE[$dev]=$size
    return 0
}

collect() {
    local dev=$1 rc=0 text timed_out=0 started finished
    init_device "$dev"
    fill_lsblk_info "$dev"

    started=$(date +%s)
    text=$(timeout -k 5 -s TERM "$SMART_TIMEOUT" \
        smartctl -H -i -A "$dev" 2>&1) || rc=$?
    finished=$(date +%s)
    D_SMART_RC[$dev]=$rc

    # timeout(1) reports 124 on expiry. smartctl also uses bit flags, and 124
    # is a possible (highly unusual) bitmask, so only treat 124 as a timeout
    # when the command actually ran for the timeout period.
    if ((rc == 124 && finished - started >= SMART_TIMEOUT)); then
        timed_out=1
    else
        # Bits 0/1 = command line or device open/identify failure. Bit 3 = failing.
        if ((rc & 3)); then
            D_NOTES[$dev]="cannot open/identify device (root? USB bridge? needs -d TYPE?)"
        fi
        if ((rc & 8)); then
            D_FAILING[$dev]=1
            D_HEALTH[$dev]="failed"
            # Trust the status bit even if no attributes were parsed.
            D_SMART_OK[$dev]=1
        fi
        # Bits 4/5 = prefail attribute at threshold now / in the past.
        # Bits 6/7 = SMART error log / self-test log contains entries.
        ((rc & 16)) && { D_PREFAIL[$dev]=1; D_SMART_OK[$dev]=1; }
        ((rc & 32)) && { D_PREFAIL_PAST[$dev]=1; D_SMART_OK[$dev]=1; }
        ((rc & 64)) && { D_SMART_ERRLOG[$dev]=1; D_SMART_OK[$dev]=1; }
        ((rc & 128)) && { D_SELFTEST_ERR[$dev]=1; D_SMART_OK[$dev]=1; }
    fi

    # --- identity -----------------------------------------------------------
    local m s
    m=$(sed -n 's/^\(Device Model\|Model Number\|Product\|Vendor\):[[:space:]]*//p' <<<"$text" | head -n1)
    s=$(sed -n 's/^Serial Number:[[:space:]]*//p' <<<"$text" | head -n1)
    [[ -n $m ]] && D_MODEL[$dev]=$m
    [[ -n $s ]] && D_SERIAL[$dev]=$s

    # --- overall health -----------------------------------------------------
    if grep -q 'overall-health self-assessment test result: PASSED' <<<"$text" ||
       grep -q 'SMART Health Status: OK' <<<"$text"; then
        D_HEALTH[$dev]="passed"; D_SMART_OK[$dev]=1
    elif grep -q 'overall-health self-assessment test result: FAILED' <<<"$text" ||
         grep -q 'SMART Health Status: FAILED' <<<"$text"; then
        D_HEALTH[$dev]="failed"; D_SMART_OK[$dev]=1; D_FAILING[$dev]=1
    fi

    # --- SAS/SCSI grown defect list (the closest thing to reallocated) ------
    local grown
    grown=$(awk -F: '/Elements in grown defect list:/{gsub(/[^0-9]/,"",$2); print $2+0}' <<<"$text")
    if [[ -n $grown ]]; then
        D_SMART_OK[$dev]=1
        ((grown > D_REALLOC[$dev])) && D_REALLOC[$dev]=$grown
    fi
    local sas_temp
    sas_temp=$(awk -F: '/Current Drive Temperature:/{gsub(/[^0-9]/,"",$2); print $2+0}' <<<"$text")
    [[ -n $sas_temp ]] && D_TEMP[$dev]=$sas_temp
    local sas_poh
    sas_poh=$(awk '
        /Accumulated power on time/ {
            for (i = 1; i <= NF; i++)
                if ($i ~ /^[0-9]+:[0-9]+$/) { split($i, a, ":"); print a[1]; exit }
        }
        /^Power on time:/ {
            for (i = 2; i <= NF; i++)
                if ($i ~ /^[0-9]+$/) { print $i; exit }
        }' <<<"$text")
    [[ -n $sas_poh ]] && sas_poh=$(num "$sas_poh")
    (( ${sas_poh:-0} > D_POH[$dev] )) && D_POH[$dev]=$sas_poh

    # --- ATA attributes -----------------------------------------------------
    # Columns: ID NAME FLAG VALUE WORST THRESH TYPE UPDATED WHEN_FAILED RAW...
    local name val rest
    while IFS=$'\t' read -r _ name val rest; do
        [[ -z $name ]] && continue
        case $name in
            Reallocated_Sector_Ct)
                (( $(num "$rest") > D_REALLOC[$dev] )) && D_REALLOC[$dev]=$(num "$rest")
                D_SMART_OK[$dev]=1 ;;
            Current_Pending_Sector)
                (( $(num "$rest") > D_PENDING[$dev] )) && D_PENDING[$dev]=$(num "$rest")
                D_SMART_OK[$dev]=1 ;;
            Offline_Uncorrectable)
                (( $(num "$rest") > D_OFFUNC[$dev] )) && D_OFFUNC[$dev]=$(num "$rest")
                D_SMART_OK[$dev]=1 ;;
            Reported_Uncorrect)
                D_REPUNC[$dev]=$(num "$rest"); D_SMART_OK[$dev]=1 ;;
            Command_Timeout)
                D_CMD_TO[$dev]=$(num "$rest"); D_SMART_OK[$dev]=1 ;;
            UDMA_CRC_Error_Count)
                D_CRC[$dev]=$(num "$rest"); D_SMART_OK[$dev]=1 ;;
            Power_On_Hours)
                D_POH[$dev]=$(num "$rest"); D_SMART_OK[$dev]=1 ;;
            Temperature_Celsius|Temperature_Internal|Airflow_Temperature_Cel)
                D_TEMP[$dev]=$(num "$rest") ;;
            Media_Wearout_Indicator|SSD_Life_Left|Percent_Lifetime_Remain|Remaining_Lifetime_Perc)
                # Vendor-defined endurance indicator: normalized VALUE is
                # remaining life (100 = new). Raw_VALUE is not comparable
                # between vendors, so it is deliberately not used.
                local used=$((100 - $(num "$val")))
                ((used < 0)) && used=0
                ((used > D_WEAR[$dev])) && D_WEAR[$dev]=$used
                D_WEAR_KNOWN[$dev]=1; D_WEAR_SRC[$dev]="vendor"
                D_SMART_OK[$dev]=1 ;;
            Wear_Leveling_Count|Available_Reservd_Space)
                local used2=$((100 - $(num "$val")))
                ((used2 < 0)) && used2=0
                if [[ $name == Available_Reservd_Space ]]; then
                    D_SPARE[$dev]=$(num "$val")
                else
                    ((used2 > D_WEAR[$dev])) && D_WEAR[$dev]=$used2
                    D_WEAR_KNOWN[$dev]=1; D_WEAR_SRC[$dev]="vendor"
                fi
                D_SMART_OK[$dev]=1 ;;
        esac
    done < <(awk '
        $1 ~ /^[0-9]+$/ && $7 ~ /^(Pre-fail|Old_age)$/ {
            raw = "";
            for (i = 10; i <= NF; i++) raw = raw (i > 10 ? " " : "") $i;
            print $1 "\t" $2 "\t" $4 "\t" raw
        }' <<<"$text")

    # --- NVMe health log ----------------------------------------------------
    if [[ $dev == /dev/nvme* ]] || grep -q 'NVMe Log' <<<"$text"; then
        local k v
        while IFS=$'\t' read -r k v; do
            case $k in
                temp)   D_TEMP[$dev]=$v ;;
                spare)  D_SPARE[$dev]=$v ;;
                pct)    D_WEAR[$dev]=$v; D_WEAR_KNOWN[$dev]=1; D_WEAR_SRC[$dev]="nvme"; D_SMART_OK[$dev]=1 ;;
                media)  D_MEDIA[$dev]=$v; D_SMART_OK[$dev]=1 ;;
                errlog) D_ERRL[$dev]=$v; D_SMART_OK[$dev]=1 ;;
                poh)    D_POH[$dev]=$v; D_SMART_OK[$dev]=1 ;;
            esac
        done < <(awk -F: '
            function val(s) { gsub(/[^0-9]/, "", s); return s + 0 }
            /^Temperature:/                    { print "temp\t"  val($2) }
            /^Available Spare:/                { print "spare\t" val($2) }
            /^Percentage Used:/                { print "pct\t"   val($2) }
            /^Media and Data Integrity Errors:/{ print "media\t" val($2) }
            /^Error Information Log Entries:/  { print "errlog\t" val($2) }
            /^Power On Hours:/                 { print "poh\t"   val($2) }
        ' <<<"$text")
        # Critical warning is a hex bitmask. Convert safely in base 16.
        local cw
        cw=$(awk -F: '/^Critical Warning:/{gsub(/[ \t]/,"",$2); sub(/^0[xX]/,"",$2); print $2}' <<<"$text")
        if [[ $cw =~ ^[0-9A-Fa-f]+$ ]]; then D_CRIT[$dev]=$((16#$cw)); fi
    fi

    # --- kernel-reported I/O errors ----------------------------------------
    if [[ $DMESG_STATUS == ok && -n $DMESG_LOG ]]; then
        local base devre
        base=$(basename "$dev")
        # Match the whole disk and its partitions (sda1, nvme0n1p1, mmcblk0p1).
        # Kernel messages put the error before the device ("I/O error, dev sda")
        # as often as after it, so filter on the error text first, then device.
        devre="(dev(ice)? ${base}(p?[0-9]+)?[),:]|\[${base}(p?[0-9]+)?\])"
        D_IOERR[$dev]=$(grep -Ei 'I/O error|medium error' <<<"$DMESG_LOG" |
            grep -cE "$devre")
        D_IOERR_MED[$dev]=$(grep -Ei 'medium error|Unrecovered read error|Sense Key' <<<"$DMESG_LOG" |
            grep -cE "$devre")
    fi

    # A timed-out smartctl may have printed a partial, unrepresentative health
    # block. Report the disk as UNKNOWN rather than OK or FAILED.
    if ((timed_out)); then
        D_SMART_OK[$dev]=0
        D_HEALTH[$dev]="unknown"
        D_FAILING[$dev]=0
        D_CRIT[$dev]=0
        D_NOTES[$dev]="smartctl did not complete (timeout or signal, rc=$rc)"
    fi

    return 0
}

# ---------------------------------------------------------------------------
# Deterioration rate from history
# ---------------------------------------------------------------------------
state_file() {
    local dev=$1 key
    if [[ -n ${D_SERIAL[$dev]:-} ]]; then
        key=$(sanitize "${D_SERIAL[$dev]}")
    elif [[ -n ${D_MODEL[$dev]:-} && ${D_MODEL[$dev]} != unknown ]]; then
        # Blank serials are common behind USB bridges. Model + capacity is
        # more stable than a bare device name when /dev names shift.
        key=$(sanitize "${D_MODEL[$dev]}_${D_SIZE[$dev]:-0}")
    else
        key=$(sanitize "$(basename "$dev")")
    fi
    printf '%s/%s.state' "$STATE_DIR" "$key"
}

compute_rate() {
    local dev=$1 f now base_ts=0 br=0 bp=0 bo=0 bm=0 ts r p o m _c _h
    local dr dp do_ dm days total age prev_r="" prev_o="" prev_m=""
    local lock_open=0 lock_held=0 can_write=0

    now=$(date +%s)
    D_RATE[$dev]=0
    D_RATE_SRC[$dev]="none"

    if ((OPT_STATE)); then
        f=$(state_file "$dev")

        # Serialize the read/append/prune sequence. --watch never writes, so it
        # does not need the lock and a long watch session cannot rewrite (and
        # therefore cannot truncate) the history built by cron.
        if ((!OPT_WATCH)); then
            if have flock; then
                if exec 9>>"$STATE_DIR/.lock" 2>/dev/null; then
                    lock_open=1
                    if flock -w 10 9; then
                        lock_held=1
                        can_write=1
                    else
                        state_warn "state lock is busy; skipping history update for $dev"
                    fi
                else
                    state_warn "cannot open state lock in $STATE_DIR"
                fi
            else
                can_write=1
                state_warn "flock not found; state updates are not serialized"
            fi
        fi

        if [[ -r $f ]]; then
            while IFS=$'\t' read -r ts r p o m _c _h; do
                # Reject short/partial lines and leading-zero arithmetic.
                [[ $ts =~ ^[0-9]+$ && $r =~ ^[0-9]+$ && $p =~ ^[0-9]+$ &&
                   $o =~ ^[0-9]+$ && $m =~ ^[0-9]+$ &&
                   $_c =~ ^[0-9]+$ && $_h =~ ^[0-9]+$ ]] || continue
                ts=$((10#$ts)); r=$((10#$r)); p=$((10#$p))
                o=$((10#$o)); m=$((10#$m))

                # Reallocated/offline/media counters are monotonic. A decrease
                # means a firmware reset, replacement, or wiped counter: throw
                # away samples from before it instead of clamping for 30 days.
                if [[ -n $prev_r ]] && (( r < prev_r || o < prev_o || m < prev_m )); then
                    base_ts=0
                fi
                prev_r=$r prev_o=$o prev_m=$m

                age=$((now - ts))
                # Use the oldest sample inside the trend window so short-term
                # noise does not dominate. Require at least MIN_TREND_SECONDS.
                if ((age >= MIN_TREND_SECONDS && age <= MAX_TREND_SECONDS)); then
                    if ((base_ts == 0 || ts < base_ts)); then
                        base_ts=$ts br=$r bp=$p bo=$o bm=$m
                    fi
                fi
            done <"$f"
        fi
    fi

    if ((base_ts > 0)); then
        days=$(LC_ALL=C awk -v a="$now" -v b="$base_ts" 'BEGIN{printf "%.6f", (a-b)/86400}')
        dr=$(LC_ALL=C awk -v a="${D_REALLOC[$dev]}" -v b="$br" 'BEGIN{printf "%d", (a>b?a-b:0)}')
        dp=$(LC_ALL=C awk -v a="${D_PENDING[$dev]}" -v b="$bp" 'BEGIN{printf "%d", (a>b?a-b:0)}')
        do_=$(LC_ALL=C awk -v a="${D_OFFUNC[$dev]}" -v b="$bo" 'BEGIN{printf "%d", (a>b?a-b:0)}')
        dm=$(LC_ALL=C awk -v a="${D_MEDIA[$dev]}" -v b="$bm" 'BEGIN{printf "%d", (a>b?a-b:0)}')
        total=$((dr + dp + do_ + dm))
        if ((total > 0)); then
            D_RATE[$dev]=$(LC_ALL=C awk -v t="$total" -v d="$days" 'BEGIN{printf "%.3f", (d>0? t/d : 0)}')
            D_RATE_SRC[$dev]="trend"
        fi
    else
        # No usable history: lifetime average as a rough proxy, marked '~'.
        local bad=$(( D_REALLOC[$dev] + D_PENDING[$dev] + D_OFFUNC[$dev] + D_MEDIA[$dev] ))
        if ((bad > 0 && D_POH[$dev] > 0)); then
            D_RATE[$dev]=$(LC_ALL=C awk -v b="$bad" -v h="${D_POH[$dev]}" 'BEGIN{printf "%.3f", b/h*24}')
            D_RATE_SRC[$dev]="lifetime"
        fi
    fi

    if ((OPT_STATE && can_write && !OPT_WATCH)); then
        local old_umask tmp cutoff
        old_umask=$(umask)
        umask 077
        if printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$now" "${D_REALLOC[$dev]}" "${D_PENDING[$dev]}" "${D_OFFUNC[$dev]}" \
            "${D_MEDIA[$dev]}" "${D_CRC[$dev]}" "${D_POH[$dev]}" >>"$f" 2>/dev/null; then
            # Keep everything inside the trend window; 96 samples was far less
            # than the default 30-day window at any useful sampling rate.
            cutoff=$((now - MAX_TREND_SECONDS))
            tmp=$(mktemp "$f.tmp.XXXXXX" 2>/dev/null) || tmp="$f.tmp.$$"
            if LC_ALL=C awk -v cutoff="$cutoff" \
                'NF == 7 && $1 ~ /^[0-9]+$/ && ($1 + 0) >= cutoff { print }' "$f" >"$tmp" 2>/dev/null; then
                if ! mv -f -- "$tmp" "$f" 2>/dev/null; then
                    rm -f -- "$tmp"
                    state_warn "cannot replace history file $f"
                fi
            else
                rm -f -- "$tmp"
                state_warn "cannot prune history file $f"
            fi
        else
            state_warn "cannot write history file $f"
        fi
        umask "$old_umask"
    fi

    if ((lock_held)); then flock -u 9 2>/dev/null; fi
    if ((lock_open)); then exec 9>&- 2>/dev/null; fi

    return 0
}

# ---------------------------------------------------------------------------
# Scoring
# ---------------------------------------------------------------------------
score_device() {
    local dev=$1 s=0 reason="" action=""
    local r=${D_REALLOC[$dev]} p=${D_PENDING[$dev]} o=${D_OFFUNC[$dev]}
    local rep=${D_REPUNC[$dev]} to=${D_CMD_TO[$dev]} crc=${D_CRC[$dev]}
    local wear=${D_WEAR[$dev]} media=${D_MEDIA[$dev]} spare=${D_SPARE[$dev]}
    local io=${D_IOERR[$dev]} iom=${D_IOERR_MED[$dev]} temp=${D_TEMP[$dev]}
    local poh=${D_POH[$dev]} rate=${D_RATE[$dev]} errl=${D_ERRL[$dev]}

    if ((D_FAILING[$dev])); then
        s=$((s + 60)); reason+="SMART overall-health: FAILED| "
    fi
    if ((D_CRIT[$dev] != 0)); then
        s=$((s + 45)); reason+="NVMe critical warning is active| "
    fi
    if ((D_PREFAIL[$dev])); then
        s=$((s + 20)); reason+="SMART prefail attribute is at threshold| "
    fi
    if ((D_PREFAIL_PAST[$dev])); then
        s=$((s + 8)); reason+="SMART attribute was at threshold in the past| "
    fi
    if ((D_SMART_ERRLOG[$dev])); then
        s=$((s + 3)); reason+="SMART error log has entries| "
    fi
    if ((D_SELFTEST_ERR[$dev])); then
        s=$((s + 5)); reason+="SMART self-test log has errors| "
    fi
    if ((errl > 0)); then
        # Operational errors are not proof of media failure; report only.
        reason+="$errl NVMe error-log entries (inspect with smartctl -l error)| "
    fi

    if ((r > 0)); then
        local pts=9
        ((r >= 11)) && pts=16
        ((r >= 100)) && pts=24
        ((r >= 1000)) && pts=32
        s=$((s + pts)); reason+="$r reallocated sectors| "
    fi

    if ((p > 0)); then
        local pts=14
        ((p >= 6)) && pts=22
        ((p >= 50)) && pts=30
        s=$((s + pts)); reason+="$p pending sectors (waiting for reallocation)| "
    fi

    if ((o > 0)); then
        local pts=12
        ((o >= 6)) && pts=20
        ((o >= 50)) && pts=28
        s=$((s + pts)); reason+="$o offline-uncorrectable sectors| "
    fi

    if ((media > 0)); then
        local pts=20
        ((media >= 10)) && pts=28
        ((media >= 100)) && pts=35
        s=$((s + pts)); reason+="$media NVMe media/data-integrity errors| "
        action="back up now, replace disk"
    fi

    if ((rep > 0)); then
        s=$((s + 5)); reason+="$rep reported uncorrectable errors| "
    fi
    if ((to > 0)); then
        s=$((s + 4)); reason+="$to command timeouts| "
    fi
    if ((crc > 0)); then
        s=$((s + 6)); reason+="$crc UDMA CRC errors (cable/backplane)| "
    fi

    if ((wear >= 100)); then
        s=$((s + 20)); reason+="SSD endurance exhausted (${wear}% used)| "
    elif ((wear >= 90)); then
        s=$((s + 16)); reason+="SSD endurance ${wear}% used| "
    elif ((wear >= 80)); then
        s=$((s + 11)); reason+="SSD endurance ${wear}% used| "
    elif ((wear >= 60)); then
        s=$((s + 5)); reason+="SSD endurance ${wear}% used| "
    fi

    # NVMe spare below ~10% or reported at/below threshold.
    if ((spare >= 0 && spare <= 10)); then
        s=$((s + 10)); reason+="only ${spare}% spare blocks left| "
    fi

    if ((temp >= 65)); then
        s=$((s + 8)); reason+="temperature ${temp} C| "
    elif ((temp >= 55)); then
        s=$((s + 4)); reason+="temperature ${temp} C| "
    fi

    if ((poh > 0)); then
        if [[ ${D_TYPE[$dev]} == HDD && $poh -ge 50000 ]]; then
            s=$((s + 6)); reason+="very high power-on hours (${poh} h)| "
        elif [[ ${D_TYPE[$dev]} == HDD && $poh -ge 30000 ]]; then
            s=$((s + 3)); reason+="high power-on hours (${poh} h)| "
        fi
    fi

    if ((io > 0)); then
        local pts=6
        ((io >= 10)) && pts=12
        s=$((s + pts)); reason+="$io kernel I/O errors since boot| "
    fi
    if ((iom > 0)); then
        s=$((s + 8)); reason+="$iom medium/unrecovered read errors| "
    fi

    # Deterioration rate. Pending sectors and media errors weigh more.
    if LC_ALL=C awk -v x="$rate" 'BEGIN{exit !(x > 0)}'; then
        local weighted
        weighted=$(LC_ALL=C awk -v r="$rate" 'BEGIN{printf "%.3f", r}')
        local pts
        pts=$(LC_ALL=C awk -v x="$weighted" 'BEGIN{
            if (x >= 5) print 25; else if (x >= 1) print 18; else print 10 }')
        # Lifetime averages are weaker evidence than an observed trend.
        [[ ${D_RATE_SRC[$dev]} == lifetime ]] && pts=$((pts / 2))
        s=$((s + pts))
        local rsrc=${D_RATE_SRC[$dev]}
        [[ $rsrc == lifetime ]] && rsrc="lifetime average"
        printf -v reason '%sgrowth: %.2f new bad sectors/day (%s)| ' "$reason" "$rate" "$rsrc"
    fi

    if ((s > 100)); then s=100; fi

    # A failed SMART health assessment or an active NVMe critical warning is an
    # overriding condition. Without this, a disk whose health status is FAILED
    # but whose counters are still small scores 60 (DEGRADED) and exits 2.
    if ((D_FAILING[$dev] || D_CRIT[$dev] != 0)); then
        s=100
    fi

    D_SCORE[$dev]=$s
    D_REASONS[$dev]=${reason%| }
    [[ -z $reason ]] && D_REASONS[$dev]="no failure indicators"

    if ((s >= 70)); then D_STATE[$dev]="CRITICAL"
    elif ((s >= 40)); then D_STATE[$dev]="DEGRADED"
    elif ((s >= 20)); then D_STATE[$dev]="WATCH"
    else D_STATE[$dev]="OK"
    fi

    # Recommendation, most specific first.
    if ((D_FAILING[$dev] || D_CRIT[$dev] != 0)); then
        action="replace this disk now and restore from backup"
    elif ((p > 0 || o > 0 || media > 0)); then
        action="back up now, plan replacement (surface errors are growing)"
    elif ((D_PREFAIL[$dev])); then
        action="SMART prefail attribute is at threshold; back up and monitor closely"
    elif ((D_PREFAIL_PAST[$dev])); then
        action="a SMART attribute crossed its threshold in the past; monitor it"
    elif ((crc > 0)); then
        action="replace the SATA/power cable or backplane, then watch for more CRC errors"
    elif ((wear >= 80)); then
        action="SSD is near its endurance limit, replace soon"
    elif ((rep > 0 || to > 0)); then
        action="monitor closely, investigate cabling, PSU and controller"
    elif ((D_SELFTEST_ERR[$dev] || D_SMART_ERRLOG[$dev] || errl > 0)); then
        action="inspect the SMART error and self-test logs"
    elif [[ ${D_RATE_SRC[$dev]} == trend ]] && ((s >= 20)); then
        action="counters are deteriorating, re-check daily and back up"
    elif ((s >= 20)); then
        action="watch, re-run after a few days of history"
    else
        action="none needed"
    fi
    D_ACTION[$dev]=$action
}

# ---------------------------------------------------------------------------
# Rendering
# ---------------------------------------------------------------------------
setup_colors() {
    if ((OPT_COLOR)); then
        C_RED=$'\033[1;31m'; C_ORG=$'\033[1;33m'; C_YEL=$'\033[0;33m'
        C_GRN=$'\033[0;32m'; C_DIM=$'\033[2m'; C_BLD=$'\033[1m'; C_RST=$'\033[0m'
    else
        C_RED=""; C_ORG=""; C_YEL=""; C_GRN=""; C_DIM=""; C_BLD=""; C_RST=""
    fi
}

state_color() {
    case $1 in
        CRITICAL) printf '%s' "$C_RED" ;;
        DEGRADED) printf '%s' "$C_ORG" ;;
        WATCH)    printf '%s' "$C_YEL" ;;
        UNKNOWN)  printf '%s' "$C_DIM" ;;
        *)        printf '%s' "$C_GRN" ;;
    esac
}

fmt_rate() {
    local dev=$1
    if awk -v x="${D_RATE[$dev]}" 'BEGIN{exit !(x > 0)}'; then
        if [[ ${D_RATE_SRC[$dev]} == lifetime ]]; then
            printf '~%.2f' "${D_RATE[$dev]}"
        else
            printf '%.2f' "${D_RATE[$dev]}"
        fi
    else
        printf '%s' "-"
    fi
}

fmt_wear() {
    local dev=$1
    if ((D_WEAR_KNOWN[$dev])); then
        printf '%d%%' "${D_WEAR[$dev]}"
    else
        printf '%s' "-"
    fi
}

fmt_temp() {
    local dev=$1
    if (( ${D_TEMP[$dev]:-0} > 0 )); then
        printf '%dC' "${D_TEMP[$dev]}"
    else
        printf '%s' "-"
    fi
}

print_report() {
    local now dev
    now=$(date +%s)
    local -a order=()
    local -a sortkeys=("-k1,1nr" "-k2,2nr")
    [[ $SORT_MODE == rate ]] && sortkeys=("-k2,2nr" "-k1,1nr")
    mapfile -t order < <(
        for dev in "${DEVICES[@]}"; do
            printf '%s\t%s\t%s\n' "${D_SCORE[$dev]}" "${D_RATE[$dev]}" "$dev"
        done | sort -t$'\t' "${sortkeys[@]}" | cut -f3
    )

    local shown=0 crit=0 deg=0 watch=0 unknown=0
    for dev in "${order[@]}"; do
        case ${D_STATE[$dev]} in
            CRITICAL) ((crit++)) ;;
            DEGRADED) ((deg++)) ;;
            WATCH) ((watch++)) ;;
        esac
        ((D_SMART_OK[$dev])) || ((unknown++))
    done

    if ((OPT_JSON)); then
        render_json "${order[@]}"
        [[ $crit -gt 0 ]] && return 3
        [[ $deg -gt 0 ]] && return 2
        ((watch > 0 || unknown > 0)) && return 1
        return 0
    fi

    printf '%s%s%s  %s\n' "$C_BLD" "DISK FAILURE RISK REPORT" "$C_RST" \
        "$(date '+%Y-%m-%d %H:%M:%S')"
    printf '%s%s  smartctl: %s  history: %s%s\n' "$C_DIM" "$(hostname 2>/dev/null || echo localhost)" \
        "$(smartctl --version 2>/dev/null | awk '/^smartctl/{print $2; exit}')" \
        "$([[ $OPT_STATE == 1 ]] && echo "$STATE_DIR" || echo "disabled")" "$C_RST"
    printf '%s' "$C_DIM"
    printf 'devices: %d   critical: %d   degraded: %d   watch: %d   no-smart: %d\n' \
        "${#DEVICES[@]}" "$crit" "$deg" "$watch" "$unknown"
    if [[ $DMESG_STATUS == unavailable ]]; then
        printf '%sNOTE%s  kernel log unavailable (dmesg missing or restricted); I/O error counts are unavailable.\n' \
            "$C_BLD" "$C_RST"
    fi
    printf '%s\n' "--------------------------------------------------------------------------------------------------------------------"
    printf '%s' "$C_RST"

    printf '%-4s %-10s %-12s %-20s %-4s %5s %5s %7s %7s %7s %6s %9s %-8s\n' \
        "RISK" "DEVICE" "SERIAL" "MODEL" "TYPE" "WEAR" "TEMP" "AGE(h)" "REALLOC" "PENDING" "UNCORR" "NEW/DAY" "STATE"
    for dev in "${order[@]}"; do
        if ((OPT_TOP > 0 && shown >= OPT_TOP)); then break; fi
        if ((D_SCORE[$dev] < OPT_MIN)); then continue; fi
        local col; col=$(state_color "${D_STATE[$dev]}")
        local wcol=""
        if ((D_WEAR_KNOWN[$dev])); then
            if ((D_WEAR[$dev] >= 90)); then wcol=$C_RED
            elif ((D_WEAR[$dev] >= 80)); then wcol=$C_ORG
            fi
        fi
        local tcol=""
        if ((D_TEMP[$dev] >= 65)); then tcol=$C_RED
        elif ((D_TEMP[$dev] >= 55)); then tcol=$C_ORG
        fi
        printf '%s%4d%s %-10s %-12.12s %-20.20s %-4s %s%5s%s %s%5s%s %7s %7s %7s %6s %9s %s%-8s%s\n' \
            "$col" "${D_SCORE[$dev]}" "$C_RST" \
            "${dev#/dev/}" "${D_SERIAL[$dev]:--}" "${D_MODEL[$dev]}" "${D_TYPE[$dev]}" \
            "$wcol" "$(fmt_wear "$dev")" "$C_RST" \
            "$tcol" "$(fmt_temp "$dev")" "$C_RST" \
            "${D_POH[$dev]:-0}" "${D_REALLOC[$dev]}" "${D_PENDING[$dev]}" \
            "${D_OFFUNC[$dev]}" "$(fmt_rate "$dev")" \
            "$col" "${D_STATE[$dev]}" "$C_RST"
        shown=$((shown + 1))
    done

    local detail_header=0 detail_shown=0
    for dev in "${order[@]}"; do
        if ((OPT_TOP > 0 && detail_shown >= OPT_TOP)); then break; fi
        if ((!OPT_ALL && D_SCORE[$dev] < 20)); then continue; fi
        if ((OPT_MIN > 0 && D_SCORE[$dev] < OPT_MIN)); then continue; fi
        if ((!detail_header)); then
            if [[ $SORT_MODE == rate ]]; then
                printf '\n%sDETAILS%s  (fastest deteriorating first)\n' "$C_BLD" "$C_RST"
            else
                printf '\n%sDETAILS%s  (highest risk first)\n' "$C_BLD" "$C_RST"
            fi
            detail_header=1
        fi
        detail_shown=$((detail_shown + 1))
        local col; col=$(state_color "${D_STATE[$dev]}")
        local wear_txt=""
        ((D_WEAR_KNOWN[$dev])) && printf -v wear_txt ' | wear %d%%' "${D_WEAR[$dev]}"

        printf '\n%s  %s%s\n' "$C_DIM" "--------------------------------------------------------------------------" "$C_RST"
        printf '  %s%s%s\n' "$C_BLD" "$dev" "$C_RST"
        printf '    %sStatus:%s %s%-8s%s  %sRisk:%s %s%3d/100%s\n' \
            "$C_DIM" "$C_RST" "$col" "${D_STATE[$dev]}" "$C_RST" \
            "$C_DIM" "$C_RST" "$col" "${D_SCORE[$dev]}" "$C_RST"
        printf '    %s%s | %s | %s | %s h | SN %s | SMART %s%s%s\n' "$C_DIM" \
            "${D_MODEL[$dev]}" "${D_TYPE[$dev]}" "$(fmt_size "${D_SIZE[$dev]}")" \
            "${D_POH[$dev]:-0}" "${D_SERIAL[$dev]:-n/a}" "${D_HEALTH[$dev]}" "$wear_txt" "$C_RST"

        printf '    %sSymptoms%s\n' "$C_BLD" "$C_RST"
        local f
        local -a findings=()
        IFS='|' read -r -a findings <<<"${D_REASONS[$dev]}"
        for f in "${findings[@]}"; do
            f=${f#"${f%%[![:space:]]*}"}
            [[ -n $f ]] && printf '      - %s\n' "$f"
        done

        printf '    %sAction%s\n' "$C_BLD" "$C_RST"
        wrap_indent "      " "${D_ACTION[$dev]}"
    done

    if ((unknown > 0)); then
        printf '\n%sNOTE%s  %d disk(s) exposed no SMART data; they cannot be scored.\n' \
            "$C_BLD" "$C_RST" "$unknown"
        for dev in "${DEVICES[@]}"; do
            ((D_SMART_OK[$dev])) && continue
            printf '      %-10s %s\n' "${dev#/dev/}" "${D_NOTES[$dev]:-SMART not available/enabled}"
        done
    fi

    local legend has_trend=0 has_lifetime=0 has_wear=0 has_temp=0
    for dev in "${DEVICES[@]}"; do
        case ${D_RATE_SRC[$dev]} in
            trend) has_trend=1 ;;
            lifetime) has_lifetime=1 ;;
        esac
        ((D_WEAR_KNOWN[$dev])) && has_wear=1
        (( ${D_TEMP[$dev]:-0} > 0 )) && has_temp=1
    done
    if ((has_trend)); then
        legend="NEW/DAY: new bad sectors per day, measured from stored history"
    elif ((has_lifetime)); then
        legend="NEW/DAY: new bad sectors per day. '~' = lifetime average (no history yet)"
    else
        legend="NEW/DAY: new bad sectors per day. Run this periodically to build a trend"
    fi
    printf '\n%s%s%s\n' "$C_DIM" "$legend" "$C_RST"
    if ((has_wear)); then
        printf '%sWEAR: %% of the SSD/NVMe endurance already consumed, as reported by the drive ("-" = not reported)%s\n' \
            "$C_DIM" "$C_RST"
    fi
    if ((has_temp)); then
        printf '%sTEMP: current drive temperature in C ("-" = not reported)%s\n' \
            "$C_DIM" "$C_RST"
    fi

    if ((crit > 0)); then return 3; fi
    if ((deg > 0)); then return 2; fi
    if ((watch > 0 || unknown > 0)); then return 1; fi
    return 0
}

fmt_size() {
    local b=${1:-0}
    if ((b >= 1000000000000)); then LC_ALL=C awk -v b="$b" 'BEGIN{printf "%.1fT", b/1e12}'
    elif ((b >= 1000000000)); then LC_ALL=C awk -v b="$b" 'BEGIN{printf "%.1fG", b/1e9}'
    elif ((b >= 1000000)); then LC_ALL=C awk -v b="$b" 'BEGIN{printf "%.1fM", b/1e6}'
    elif ((b >= 1000)); then LC_ALL=C awk -v b="$b" 'BEGIN{printf "%.1fK", b/1e3}'
    elif ((b > 0)); then printf '%sB' "$b"
    else printf '%s' "-"; fi
}

wrap_indent() { # indent, then text folded to the terminal width
    local indent=$1 text=${2:-} width line
    width=$(( ${COLUMNS:-100} - ${#indent} ))
    (( width < 40 )) && width=40
    while IFS= read -r line; do
        printf '%s%s\n' "$indent" "$line"
    done < <(fold -s -w "$width" <<<"$text")
}

render_json() {
    local -a order=("$@")
    local dev first=1 shown=0
    printf '{\n'
    printf '  "generated": %s,\n' "$(date +%s)"
    printf '  "generated_at": "%s",\n' "$(date -Is)"
    printf '  "host": "%s",\n' "$(json_escape "$(hostname 2>/dev/null || echo localhost)")"
    printf '  "state_dir": "%s",\n' "$(json_escape "$STATE_DIR")"
    printf '  "dmesg_status": "%s",\n' "$DMESG_STATUS"
    printf '  "dmesg_available": %s,\n' "$([[ $DMESG_STATUS == ok ]] && echo true || echo false)"
    printf '  "disks": [\n'
    for dev in "${order[@]}"; do
        if ((OPT_MIN > 0 && D_SCORE[$dev] < OPT_MIN)); then continue; fi
        if ((OPT_TOP > 0 && shown >= OPT_TOP)); then break; fi
        shown=$((shown + 1))
        ((first)) || printf ',\n'
        first=0
        local temp_json=null spare_json=null t=${D_TEMP[$dev]:-0} sp=${D_SPARE[$dev]:--1}
        ((t > 0)) && temp_json=$t
        ((sp >= 0)) && spare_json=$sp
        printf '    {"device":"%s","model":"%s","serial":"%s","type":"%s",' \
            "$(json_escape "$dev")" "$(json_escape "${D_MODEL[$dev]}")" \
            "$(json_escape "${D_SERIAL[$dev]}")" "$(json_escape "${D_TYPE[$dev]}")"
        printf '"size_bytes":%s,"power_on_hours":%s,"temperature_c":%s,' \
            "${D_SIZE[$dev]:-0}" "${D_POH[$dev]:-0}" "$temp_json"
        printf '"reallocated":%s,"pending":%s,"offline_uncorrectable":%s,' \
            "${D_REALLOC[$dev]}" "${D_PENDING[$dev]}" "${D_OFFUNC[$dev]}"
        printf '"reported_uncorrect":%s,"command_timeouts":%s,"crc_errors":%s,' \
            "${D_REPUNC[$dev]}" "${D_CMD_TO[$dev]}" "${D_CRC[$dev]}"
        printf '"ssd_wear_percent":%s,"ssd_wear_known":%s,"ssd_wear_source":"%s","available_spare_percent":%s,' \
            "${D_WEAR[$dev]}" "$([[ ${D_WEAR_KNOWN[$dev]} == 1 ]] && echo true || echo false)" \
            "$(json_escape "${D_WEAR_SRC[$dev]}")" "$spare_json"
        printf '"nvme_media_errors":%s,"nvme_critical_warning":%s,' \
            "${D_MEDIA[$dev]}" "${D_CRIT[$dev]}"
        printf '"nvme_error_log_entries":%s,' "${D_ERRL[$dev]}"
        printf '"kernel_io_errors":%s,"kernel_medium_errors":%s,' \
            "${D_IOERR[$dev]}" "${D_IOERR_MED[$dev]}"
        printf '"smart_health":"%s","smart_available":%s,"smart_exit_status":%s,' \
            "$(json_escape "${D_HEALTH[$dev]}")" "$([[ ${D_SMART_OK[$dev]} == 1 ]] && echo true || echo false)" \
            "${D_SMART_RC[$dev]}"
        printf '"bad_sectors_per_day":%s,"rate_source":"%s",' \
            "${D_RATE[$dev]}" "$(json_escape "${D_RATE_SRC[$dev]}")"
        printf '"risk_score":%s,"state":"%s","reasons":"%s","action":"%s"}' \
            "${D_SCORE[$dev]}" "$(json_escape "${D_STATE[$dev]}")" \
            "$(json_escape "${D_REASONS[$dev]}")" "$(json_escape "${D_ACTION[$dev]}")"
    done
    printf '\n  ]\n}\n'
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
run_once() {
    DEVICES=()
    discover_devices
    if [[ -z ${DEVICES[0]:-} ]]; then
        printf '%s: no physical disks found\n' "$PROG" >&2
        return 4
    fi
    local dev
    DMESG_LOG=""
    DMESG_STATUS="disabled"
    if ((OPT_DMESG)); then
        if have dmesg && DMESG_LOG=$(dmesg 2>/dev/null); then
            DMESG_STATUS="ok"
            if ((DMESG_MAX_AGE > 0)); then
                local uptime_s
                uptime_s=$(LC_ALL=C awk '{printf "%d", $1}' /proc/uptime 2>/dev/null)
                if [[ $uptime_s =~ ^[0-9]+$ ]]; then
                    DMESG_LOG=$(dmesg_recent "$DMESG_LOG" "$DMESG_MAX_AGE" "$uptime_s")
                fi
            fi
        else
            DMESG_STATUS="unavailable"
            DMESG_LOG=""
        fi
    fi
    for dev in "${DEVICES[@]}"; do collect "$dev"; done
    for dev in "${DEVICES[@]}"; do
        if ((D_SMART_OK[$dev])); then
            compute_rate "$dev"
            score_device "$dev"
        else
            D_STATE[$dev]="UNKNOWN"
            D_REASONS[$dev]="SMART data not available"
            D_ACTION[$dev]="install smartmontools / run as root / try a -d TYPE option"
        fi
    done
    print_report
    local rc=$? inspected=0
    for dev in "${DEVICES[@]}"; do
        ((D_SMART_OK[$dev])) && inspected=$((inspected + 1))
    done
    ((inspected == 0)) && return 4
    return "$rc"
}

main() {
    parse_args "$@"
    have smartctl || die "smartctl not found (install smartmontools)"
    have lsblk || die "lsblk not found (install util-linux)"
    have timeout || die "timeout not found (install coreutils)"
    ((EUID == 0)) || printf '%s: warning: not running as root, SMART data may be unavailable\n' "$PROG" >&2

    setup_colors

    if ((OPT_WATCH)); then
        trap 'printf "\n"; exit 0' INT TERM
        while :; do
            ((OPT_JSON)) || clear 2>/dev/null
            run_once
            ((OPT_JSON)) || printf '\n%srefresh in %ss (Ctrl-C to stop)%s\n' "$C_DIM" "$OPT_INTERVAL" "$C_RST"
            sleep "$OPT_INTERVAL"
        done
    fi

    run_once
    exit $?
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    main "$@"
fi
