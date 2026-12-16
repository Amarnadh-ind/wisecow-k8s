#!/usr/bin/env bash
#
# system-health-monitor.sh
#
# Problem Statement 2, Objective 1: System Health Monitoring Script.
#
# Monitors CPU usage, memory usage, disk space and running-process count on a
# Linux host. Any metric that crosses its threshold is reported as a WARNING
# (console + log file); the script never aborts on a single bad reading, so it
# is safe to run repeatedly from cron or a systemd timer.
#
# Usage:
#   ./system-health-monitor.sh [options]
#
# Options:
#   -c, --cpu-threshold <pct>     CPU usage alert threshold   (default: 80)
#   -m, --mem-threshold <pct>     Memory usage alert threshold (default: 80)
#   -d, --disk-threshold <pct>    Disk usage alert threshold  (default: 80)
#   -p, --proc-threshold <count>  Running-process alert threshold (default: 500)
#   -l, --log-file <path>         Log file path (default: ./health-monitor.log)
#   -i, --interval <seconds>      Repeat forever, sleeping <seconds> between runs
#   -1, --once                    Run exactly one check and exit (default)
#   -q, --quiet                   Suppress OK lines on the console (still logged)
#   -h, --help                    Show this help and exit
#
# Exit status (single-run mode):
#   0  all metrics within thresholds
#   1  one or more metrics breached a threshold
#   2  usage / environment error
#
# Example cron entry (every 5 minutes):
#   */5 * * * * /opt/scripts/system-health-monitor.sh -l /var/log/health-monitor.log >> /var/log/health-monitor.cron.log 2>&1

set -uo pipefail

# ---------------------------------------------------------------------------
# Defaults
# ---------------------------------------------------------------------------
CPU_THRESHOLD=80
MEM_THRESHOLD=80
DISK_THRESHOLD=80
PROC_THRESHOLD=500
LOG_FILE="./health-monitor.log"
INTERVAL=0          # 0 = run once
QUIET=0
DISK_PATH="/"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
usage() {
    sed -n '2,/^set -uo/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'
}

timestamp() { date '+%Y-%m-%d %H:%M:%S%z'; }

log() {
    # log <LEVEL> <message>
    local level="$1"; shift
    local line
    line="$(timestamp) [${level}] $*"
    echo "$line" >> "$LOG_FILE"
    if [[ "$level" == "OK" && "$QUIET" -eq 1 ]]; then
        return 0
    fi
    if [[ -t 1 ]]; then
        case "$level" in
            CRIT) printf '\033[1;31m%s\033[0m\n' "$line" ;;
            WARN) printf '\033[1;33m%s\033[0m\n' "$line" ;;
            OK)   printf '\033[1;32m%s\033[0m\n' "$line" ;;
            *)    printf '%s\n' "$line" ;;
        esac
    else
        printf '%s\n' "$line"
    fi
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || { echo "Required command not found: $1" >&2; exit 2; }
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        -c|--cpu-threshold)  CPU_THRESHOLD="${2:?missing value for $1}"; shift 2 ;;
        -m|--mem-threshold)  MEM_THRESHOLD="${2:?missing value for $1}"; shift 2 ;;
        -d|--disk-threshold) DISK_THRESHOLD="${2:?missing value for $1}"; shift 2 ;;
        -p|--proc-threshold) PROC_THRESHOLD="${2:?missing value for $1}"; shift 2 ;;
        -l|--log-file)       LOG_FILE="${2:?missing value for $1}"; shift 2 ;;
        -i|--interval)       INTERVAL="${2:?missing value for $1}"; shift 2 ;;
        -1|--once)           INTERVAL=0; shift ;;
        -q|--quiet)          QUIET=1; shift ;;
        -h|--help)           usage; exit 0 ;;
        --disk-path)         DISK_PATH="${2:?missing value for $1}"; shift 2 ;;
        *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
    esac
done

require_cmd df
require_cmd free
require_cmd ps

mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
touch "$LOG_FILE" 2>/dev/null || { echo "Cannot write to log file: $LOG_FILE" >&2; exit 2; }

# ---------------------------------------------------------------------------
# Metric collectors
# Each prints a single integer percentage (or count) to stdout.
# ---------------------------------------------------------------------------

# CPU usage, sampled over a short window using /proc/stat deltas so it does
# not depend on `top`/`mpstat` being installed.
get_cpu_usage() {
    local cpu a b c d total1 total2 idle1 idle2 diff_total diff_idle
    read -r cpu a b c d _ < /proc/stat
    idle1=$d
    total1=$((a + b + c + d))
    sleep 1
    read -r cpu a b c d _ < /proc/stat
    idle2=$d
    total2=$((a + b + c + d))
    diff_total=$((total2 - total1))
    diff_idle=$((idle2 - idle1))
    if [[ "$diff_total" -le 0 ]]; then
        echo 0
        return
    fi
    echo $(( (100 * (diff_total - diff_idle)) / diff_total ))
}

get_mem_usage() {
    free | awk '/^Mem:/ { printf "%d", ($2-$7)/$2*100 }'
}

get_disk_usage() {
    df -P "$DISK_PATH" | awk 'NR==2 { gsub("%","",$5); print $5 }'
}

get_process_count() {
    ps -e --no-headers | wc -l
}

get_top_processes() {
    # Top 3 processes by CPU, for context in alert logs.
    ps -eo pid,comm,%cpu,%mem --sort=-%cpu --no-headers | head -n 3 |
        awk '{ printf "%s%s(pid %s, cpu %s%%, mem %s%%)", sep, $2, $1, $3, $4; sep=", " }'
}

# ---------------------------------------------------------------------------
# One full check cycle
# ---------------------------------------------------------------------------
run_check() {
    local breached=0
    local cpu mem disk procs

    cpu=$(get_cpu_usage)
    mem=$(get_mem_usage)
    disk=$(get_disk_usage)
    procs=$(get_process_count)

    if [[ "$cpu" -ge "$CPU_THRESHOLD" ]]; then
        log WARN "CPU usage ${cpu}% >= threshold ${CPU_THRESHOLD}% | top: $(get_top_processes)"
        breached=1
    else
        log OK "CPU usage ${cpu}% (threshold ${CPU_THRESHOLD}%)"
    fi

    if [[ "$mem" -ge "$MEM_THRESHOLD" ]]; then
        log WARN "Memory usage ${mem}% >= threshold ${MEM_THRESHOLD}%"
        breached=1
    else
        log OK "Memory usage ${mem}% (threshold ${MEM_THRESHOLD}%)"
    fi

    if [[ "$disk" -ge "$DISK_THRESHOLD" ]]; then
        log WARN "Disk usage ${disk}% on ${DISK_PATH} >= threshold ${DISK_THRESHOLD}%"
        breached=1
    else
        log OK "Disk usage ${disk}% on ${DISK_PATH} (threshold ${DISK_THRESHOLD}%)"
    fi

    if [[ "$procs" -ge "$PROC_THRESHOLD" ]]; then
        log WARN "Running processes ${procs} >= threshold ${PROC_THRESHOLD}"
        breached=1
    else
        log OK "Running processes ${procs} (threshold ${PROC_THRESHOLD})"
    fi

    if [[ "$breached" -eq 1 ]]; then
        log CRIT "One or more thresholds breached on $(hostname) at $(timestamp)"
    fi

    return "$breached"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
if [[ "$INTERVAL" -gt 0 ]]; then
    log OK "Starting continuous monitoring every ${INTERVAL}s (Ctrl+C to stop)"
    while true; do
        run_check || true
        sleep "$INTERVAL"
    done
else
    run_check
    exit $?
fi
