#!/usr/bin/env bash
#
# app-health-checker.sh
#
# Problem Statement 2, Objective 4: Application Health Checker.
#
# Checks whether one or more applications are UP or DOWN based on their HTTP
# status codes. A target counts as UP only when it answers within the timeout
# with an expected status code (2xx/3xx by default) and, if requested, its
# body contains an expected string. Connection failures, timeouts, TLS errors
# and 4xx/5xx responses all count as DOWN. Each target is retried before it is
# declared DOWN, so a single dropped packet does not raise a false alarm.
#
# Usage:
#   ./app-health-checker.sh [options] <url> [<url> ...]
#   ./app-health-checker.sh [options] -f urls.txt
#
# Options:
#   -f, --file <path>          Read target URLs from a file (one per line, # comments allowed)
#   -t, --timeout <seconds>    Per-request timeout                   (default: 5)
#   -r, --retries <count>      Attempts before declaring DOWN         (default: 3)
#   -w, --retry-wait <secs>    Wait between attempts                  (default: 2)
#   -s, --expect-status <re>   Regex of status codes counted as UP    (default: ^[23][0-9][0-9]$)
#   -b, --expect-body <text>   Also require this text in the response body
#   -k, --insecure             Skip TLS certificate verification
#       --cacert <path>        Trust this CA bundle (e.g. the Wisecow local CA)
#   -l, --log-file <path>      Log file path                          (default: ./app-health.log)
#   -i, --interval <seconds>   Repeat forever, sleeping <seconds> between rounds
#   -h, --help                 Show this help and exit
#
# Exit status (single-run mode):
#   0  every target is UP
#   1  at least one target is DOWN
#   2  usage / environment error
#
# Examples:
#   ./app-health-checker.sh https://example.com
#   ./app-health-checker.sh --cacert wisecow-ca.crt -b "cowsay" https://wisecow.local:8443/

set -uo pipefail

TIMEOUT=5
RETRIES=3
RETRY_WAIT=2
EXPECT_STATUS='^[23][0-9][0-9]$'
EXPECT_BODY=""
INSECURE=0
CACERT=""
LOG_FILE="./app-health.log"
INTERVAL=0
URL_FILE=""
TARGETS=()

usage() {
    sed -n '2,/^set -uo/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'
}

timestamp() { date '+%Y-%m-%d %H:%M:%S%z'; }

log() {
    local level="$1"; shift
    local line
    line="$(timestamp) [${level}] $*"
    echo "$line" >> "$LOG_FILE"
    if [[ -t 1 ]]; then
        case "$level" in
            DOWN) printf '\033[1;31m%s\033[0m\n' "$line" ;;
            UP)   printf '\033[1;32m%s\033[0m\n' "$line" ;;
            *)    printf '%s\n' "$line" ;;
        esac
    else
        printf '%s\n' "$line"
    fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -f|--file)          URL_FILE="${2:?missing value for $1}"; shift 2 ;;
        -t|--timeout)       TIMEOUT="${2:?missing value for $1}"; shift 2 ;;
        -r|--retries)       RETRIES="${2:?missing value for $1}"; shift 2 ;;
        -w|--retry-wait)    RETRY_WAIT="${2:?missing value for $1}"; shift 2 ;;
        -s|--expect-status) EXPECT_STATUS="${2:?missing value for $1}"; shift 2 ;;
        -b|--expect-body)   EXPECT_BODY="${2:?missing value for $1}"; shift 2 ;;
        -k|--insecure)      INSECURE=1; shift ;;
        --cacert)           CACERT="${2:?missing value for $1}"; shift 2 ;;
        -l|--log-file)      LOG_FILE="${2:?missing value for $1}"; shift 2 ;;
        -i|--interval)      INTERVAL="${2:?missing value for $1}"; shift 2 ;;
        -h|--help)          usage; exit 0 ;;
        -*)                 echo "Unknown option: $1" >&2; exit 2 ;;
        *)                  TARGETS+=("$1"); shift ;;
    esac
done

command -v curl >/dev/null 2>&1 || { echo "Required command not found: curl" >&2; exit 2; }

if [[ -n "$URL_FILE" ]]; then
    [[ -r "$URL_FILE" ]] || { echo "Cannot read URL file: $URL_FILE" >&2; exit 2; }
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="$(echo "$line" | xargs)"
        [[ -n "$line" ]] && TARGETS+=("$line")
    done < "$URL_FILE"
fi

if [[ ${#TARGETS[@]} -eq 0 ]]; then
    echo "No target URLs given." >&2
    usage
    exit 2
fi

if [[ -n "$CACERT" && ! -r "$CACERT" ]]; then
    echo "Cannot read CA bundle: $CACERT" >&2
    exit 2
fi

mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
touch "$LOG_FILE" 2>/dev/null || { echo "Cannot write to log file: $LOG_FILE" >&2; exit 2; }

# check_once <url> -> prints "<http_code> <time_total> <curl_exit> <body_ok>"
check_once() {
    local url="$1" body_file curl_args out code time_total rc body_ok
    body_file="$(mktemp)"
    curl_args=(--silent --show-error --location --max-time "$TIMEOUT"
               --output "$body_file" --write-out '%{http_code} %{time_total}')
    [[ "$INSECURE" -eq 1 ]] && curl_args+=(--insecure)
    [[ -n "$CACERT" ]] && curl_args+=(--cacert "$CACERT")

    out="$(curl "${curl_args[@]}" "$url" 2>/dev/null)"
    rc=$?
    code="${out%% *}"
    time_total="${out##* }"
    [[ -z "$code" ]] && code="000"
    [[ -z "$time_total" || "$time_total" == "$out" && "$rc" -ne 0 ]] && time_total="0"

    body_ok=1
    if [[ -n "$EXPECT_BODY" ]] && ! grep -qF -- "$EXPECT_BODY" "$body_file"; then
        body_ok=0
    fi
    rm -f "$body_file"
    echo "$code $time_total $rc $body_ok"
}

curl_reason() {
    case "$1" in
        6)  echo "could not resolve host" ;;
        7)  echo "connection refused" ;;
        28) echo "timed out after ${TIMEOUT}s" ;;
        35) echo "TLS handshake failed" ;;
        60) echo "TLS certificate not trusted" ;;
        *)  echo "curl error $1" ;;
    esac
}

# check_target <url> -> returns 0 if UP, 1 if DOWN
check_target() {
    local url="$1" attempt=1 result code time_total rc body_ok reason=""
    while [[ "$attempt" -le "$RETRIES" ]]; do
        result="$(check_once "$url")"
        read -r code time_total rc body_ok <<< "$result"

        if [[ "$rc" -eq 0 && "$code" =~ $EXPECT_STATUS && "$body_ok" -eq 1 ]]; then
            log UP "$url | HTTP $code | ${time_total}s | attempt ${attempt}/${RETRIES}"
            return 0
        fi

        if [[ "$rc" -ne 0 ]]; then
            reason="$(curl_reason "$rc")"
        elif [[ ! "$code" =~ $EXPECT_STATUS ]]; then
            reason="unexpected HTTP $code"
        else
            reason="HTTP $code but body missing \"$EXPECT_BODY\""
        fi

        if [[ "$attempt" -lt "$RETRIES" ]]; then
            log INFO "$url | attempt ${attempt}/${RETRIES} failed (${reason}), retrying in ${RETRY_WAIT}s"
            sleep "$RETRY_WAIT"
        fi
        attempt=$((attempt + 1))
    done

    log DOWN "$url | ${reason} | failed ${RETRIES}/${RETRIES} attempts"
    return 1
}

run_round() {
    local down=0 up=0 url
    for url in "${TARGETS[@]}"; do
        if check_target "$url"; then
            up=$((up + 1))
        else
            down=$((down + 1))
        fi
    done
    log INFO "Summary: ${up} up, ${down} down, ${#TARGETS[@]} checked"
    [[ "$down" -eq 0 ]]
}

if [[ "$INTERVAL" -gt 0 ]]; then
    log INFO "Starting continuous checks every ${INTERVAL}s (Ctrl+C to stop)"
    while true; do
        run_round || true
        sleep "$INTERVAL"
    done
else
    run_round
    exit $?
fi
