#!/usr/bin/env bash
#
# Test suite for the Problem Statement 2 scripts. Runs locally and in CI.
# Starts a mock HTTP server, then asserts exit codes and log output for
# every UP/DOWN scenario plus the system monitor's OK and alert paths.

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
PORT=18080
DEAD_PORT=18099
BASE="http://127.0.0.1:${PORT}"
TMP="$(mktemp -d)"
PASS=0
FAIL=0

cleanup() { [[ -n "${SERVER_PID:-}" ]] && kill "$SERVER_PID" 2>/dev/null; rm -rf "$TMP"; }
trap cleanup EXIT

python3 "$HERE/mock_server.py" "$PORT" &
SERVER_PID=$!
for _ in $(seq 1 20); do
    curl -s -o /dev/null "$BASE/" && break
    sleep 0.25
done

# expect <name> <expected_exit> <expected_log_regex> -- <command...>
expect() {
    local name="$1" want_rc="$2" want_re="$3"; shift 4
    local out rc
    out="$("$@" 2>&1)"
    rc=$?
    if [[ "$rc" -eq "$want_rc" ]] && grep -qE -- "$want_re" <<< "$out"; then
        echo "PASS  $name"
        PASS=$((PASS + 1))
    else
        echo "FAIL  $name (exit $rc, wanted $want_rc; pattern '$want_re')"
        printf '      %s\n' "$out"
        FAIL=$((FAIL + 1))
    fi
}

CHK=("$ROOT/app-health-checker.sh" -r 2 -w 0 -t 1 -l "$TMP/app.log")
MON=("$ROOT/system-health-monitor.sh" -l "$TMP/sys.log")

echo "== app-health-checker.sh =="
expect "200 is UP"                 0 '\[UP\].*HTTP 200'                    -- "${CHK[@]}" "$BASE/healthy"
expect "301 followed to 200 is UP" 0 '\[UP\].*HTTP 200'                    -- "${CHK[@]}" "$BASE/redirect"
expect "body check passes"         0 '\[UP\]'                              -- "${CHK[@]}" -b cowsay "$BASE/healthy"
expect "body check fails is DOWN"  1 '\[DOWN\].*body missing "cowsay"'     -- "${CHK[@]}" -b cowsay "$BASE/"
expect "500 is DOWN"               1 '\[DOWN\].*unexpected HTTP 500'       -- "${CHK[@]}" "$BASE/error"
expect "404 is DOWN"               1 '\[DOWN\].*unexpected HTTP 404'       -- "${CHK[@]}" "$BASE/notfound"
expect "timeout is DOWN"           1 '\[DOWN\].*timed out'                 -- "${CHK[@]}" "$BASE/slow"
expect "refused is DOWN"           1 '\[DOWN\].*connection refused'        -- "${CHK[@]}" "http://127.0.0.1:${DEAD_PORT}/"
expect "unresolvable is DOWN"      1 '\[DOWN\].*resolve host'              -- "${CHK[@]}" "http://no-such-host.invalid/"
expect "custom status regex"       0 '\[UP\].*HTTP 404'                    -- "${CHK[@]}" -s '^404$' "$BASE/notfound"
expect "mixed targets exit 1"      1 'Summary: 1 up, 1 down'               -- "${CHK[@]}" "$BASE/healthy" "$BASE/error"
printf '# comment line\n%s/healthy\n\n%s/redirect  # trailing comment\n' "$BASE" "$BASE" > "$TMP/urls.txt"
expect "URL file is parsed"        0 'Summary: 2 up, 0 down'               -- "${CHK[@]}" -f "$TMP/urls.txt"
expect "no targets is usage error" 2 'No target URLs'                      -- "$ROOT/app-health-checker.sh"
expect "unknown flag is error"     2 'Unknown option'                      -- "$ROOT/app-health-checker.sh" --bogus
expect "results are logged"        0 'UP'                                  -- cat "$TMP/app.log"

echo "== system-health-monitor.sh =="
expect "healthy host exits 0"      0 '\[OK\] Memory usage'                 -- "${MON[@]}" -c 101 -m 101 -d 101 -p 1000000
expect "breach exits 1 with CRIT"  1 '\[CRIT\] One or more thresholds'     -- "${MON[@]}" -m 0 -d 0
expect "cpu alert fires"           1 '\[WARN\] CPU usage [0-9]+% >= threshold 0%' -- "${MON[@]}" -c 0
expect "disk alert names path"     1 '\[WARN\] Disk usage [0-9]+% on /'    -- "${MON[@]}" -d 0
expect "process alert fires"       1 '\[WARN\] Running processes'          -- "${MON[@]}" -p 1
expect "quiet hides OK lines"      0 '^$'                                  -- bash -c "'$ROOT/system-health-monitor.sh' -q -l '$TMP/q.log' -c 101 -m 101 -d 101 -p 1000000 | grep -c OK | sed 's/^0$//'"
expect "unknown flag is error"     2 'Unknown option'                      -- "$ROOT/system-health-monitor.sh" --bogus
expect "alerts are logged"         0 'WARN'                                -- cat "$TMP/sys.log"

echo
echo "Result: ${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]]
