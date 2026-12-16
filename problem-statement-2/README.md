# Problem Statement 2: Bash automation scripts

[![Problem Statement 2](https://github.com/Amarnadh-ind/wisecow-k8s/actions/workflows/problem-statement-2.yml/badge.svg)](https://github.com/Amarnadh-ind/wisecow-k8s/actions/workflows/problem-statement-2.yml)

Two of the four objectives, both in Bash:

| # | Objective | Script |
|---|---|---|
| 1 | **System Health Monitoring**: CPU, memory, disk and process count against thresholds, alerts to console and log file | [`system-health-monitor.sh`](system-health-monitor.sh) |
| 4 | **Application Health Checker**: decides whether an app is UP or DOWN from its HTTP status code | [`app-health-checker.sh`](app-health-checker.sh) |

Both scripts are built to run unattended (cron, systemd timers, CI). They have no dependencies beyond coreutils, `procps` and `curl`, use meaningful exit codes, and log every result with a timestamp. Both pass ShellCheck with no findings, and a [23-case test suite](tests/run-tests.sh) runs on every push.

---

## 1. System Health Monitoring Script

```bash
./system-health-monitor.sh                        # one check, default 80% thresholds
./system-health-monitor.sh -c 90 -m 85 -d 75      # custom CPU / memory / disk thresholds
./system-health-monitor.sh -i 60 -q               # every 60 s, log everything, print only alerts
./system-health-monitor.sh -l /var/log/health-monitor.log --disk-path /var
```

| What | How it is measured | Default threshold |
|---|---|---|
| CPU usage | Two `/proc/stat` samples 1 s apart (no `top`/`mpstat` needed, not fooled by a single spike in `top`'s first frame) | 80 % |
| Memory usage | `free`: (total − available) / total, so the page cache is not counted as "used" | 80 % |
| Disk usage | `df -P` on `/` (or `--disk-path`) | 80 % |
| Running processes | `ps -e` count, to catch fork bombs and runaway workers | 500 |

When a threshold is breached the script logs a `WARN` line for each metric and one `CRIT` summary line. A CPU alert also names the top 3 processes by CPU, so whoever is on call can see the cause straight away. The exit code is `0` when healthy, `1` on any breach and `2` on a usage error, so it plugs into cron mail, systemd `OnFailure=`, Nagios/Icinga or a CI gate.

**Healthy host** (real run):

```
$ ./system-health-monitor.sh
2026-12-16 09:50:10+0530 [OK] CPU usage 0% (threshold 80%)
2026-12-16 09:50:10+0530 [OK] Memory usage 4% (threshold 80%)
2026-12-16 09:50:10+0530 [OK] Disk usage 18% on / (threshold 80%)
2026-12-16 09:50:10+0530 [OK] Running processes 83 (threshold 500)
$ echo $?
0
```

**Real CPU spike** (two busy loops started to max out both cores, then a normal run of the script):

```
$ ./system-health-monitor.sh
2026-12-16 09:49:13+0530 [WARN] CPU usage 100% >= threshold 80% | top: sh(pid 1201, cpu 98.5%, mem 0.0%), sh(pid 1200, cpu 98.0%, mem 0.0%), claude(pid 413, cpu 0.7%, mem 1.5%)
2026-12-16 09:49:13+0530 [OK] Memory usage 4% (threshold 80%)
2026-12-16 09:49:13+0530 [OK] Disk usage 18% on / (threshold 80%)
2026-12-16 09:49:13+0530 [OK] Running processes 86 (threshold 500)
2026-12-16 09:49:13+0530 [CRIT] One or more thresholds breached on vm at 2026-12-16 09:49:13+0530
$ echo $?
1
```

**Scheduling.** Cron, every 5 minutes:

```cron
*/5 * * * * /opt/scripts/system-health-monitor.sh -q -l /var/log/health-monitor.log
```

Or in the foreground: `./system-health-monitor.sh -i 300`. In loop mode a breach never stops the script; it keeps monitoring.

---

## 2. Application Health Checker

```bash
./app-health-checker.sh https://example.com                       # one URL
./app-health-checker.sh -f urls.txt                               # many URLs from a file (# comments OK)
./app-health-checker.sh -b "<pre>" http://localhost:4499/         # also require content in the body
./app-health-checker.sh --cacert ca.crt https://wisecow.local:8443/   # private CA (Wisecow local TLS)
./app-health-checker.sh -i 30 https://example.com                 # check every 30 s, forever
```

**How a target is classified**

| Result | Verdict |
|---|---|
| HTTP 2xx or 3xx (redirects are followed) within the timeout | **UP** |
| HTTP 4xx / 5xx | **DOWN** (`unexpected HTTP 503`) |
| No answer within `--timeout` | **DOWN** (`timed out after 5s`) |
| Port closed / DNS failure / TLS failure | **DOWN** (`connection refused`, `could not resolve host`, `TLS certificate not trusted`) |
| 2xx but `--expect-body` text missing | **DOWN**: catches the classic "200 OK with an error page" |

A target is retried (`-r 3` attempts, `-w 2` s apart by default) before it is declared DOWN, so one dropped packet does not page anyone. The accepted status codes are a regex (`-s '^(200|204)$'`), so a strict health endpoint can be checked exactly. The exit code is `0` when all targets are UP, `1` when any is DOWN and `2` on a usage error.

**Against the real Wisecow app from Problem Statement 1** (real run, the app is `wisecow.sh` serving on port 4499):

```
$ ./app-health-checker.sh -b "<pre>" http://127.0.0.1:4499/
2026-12-16 09:50:48+0530 [UP] http://127.0.0.1:4499/ | HTTP 200 | 0.050566s | attempt 1/3
2026-12-16 09:50:48+0530 [INFO] Summary: 1 up, 0 down, 1 checked
$ echo $?
0

# ... Wisecow stopped ...

$ ./app-health-checker.sh -r 2 -w 1 -b "<pre>" http://127.0.0.1:4499/
2026-12-16 09:50:49+0530 [INFO] http://127.0.0.1:4499/ | attempt 1/2 failed (connection refused), retrying in 1s
2026-12-16 09:50:50+0530 [DOWN] http://127.0.0.1:4499/ | connection refused | failed 2/2 attempts
2026-12-16 09:50:50+0530 [INFO] Summary: 0 up, 1 down, 1 checked
$ echo $?
1
```

**Several targets in one run** (real run against the test server):

```
$ ./app-health-checker.sh -t 2 http://127.0.0.1:18080/healthy http://127.0.0.1:18080/error http://127.0.0.1:18099/
2026-12-16 09:50:01+0530 [UP] http://127.0.0.1:18080/healthy | HTTP 200 | 0.004866s | attempt 1/3
2026-12-16 09:50:01+0530 [INFO] http://127.0.0.1:18080/error | attempt 1/3 failed (unexpected HTTP 500), retrying in 2s
2026-12-16 09:50:03+0530 [INFO] http://127.0.0.1:18080/error | attempt 2/3 failed (unexpected HTTP 500), retrying in 2s
2026-12-16 09:50:05+0530 [DOWN] http://127.0.0.1:18080/error | unexpected HTTP 500 | failed 3/3 attempts
2026-12-16 09:50:05+0530 [INFO] http://127.0.0.1:18099/ | attempt 1/3 failed (connection refused), retrying in 2s
2026-12-16 09:50:07+0530 [INFO] http://127.0.0.1:18099/ | attempt 2/3 failed (connection refused), retrying in 2s
2026-12-16 09:50:09+0530 [DOWN] http://127.0.0.1:18099/ | connection refused | failed 3/3 attempts
2026-12-16 09:50:09+0530 [INFO] Summary: 1 up, 2 down, 3 checked
```

**Checking Wisecow on the local Kubernetes cluster over TLS.** After `make up`, with `make open` running in another terminal (it port-forwards the gateway to 8443) and `wisecow.local` in your hosts file, export the private CA and check through the gateway:

```bash
kubectl -n wisecow get secret wisecow-tls -o jsonpath='{.data.ca\.crt}' | base64 -d > /tmp/wisecow-ca.crt
./app-health-checker.sh --cacert /tmp/wisecow-ca.crt -b "<pre>" https://wisecow.local:8443/
```

---

## Tests and CI

[`tests/run-tests.sh`](tests/run-tests.sh) starts a small [mock HTTP server](tests/mock_server.py) with healthy, 404, 500, slow and redirecting endpoints. It then checks the exit code and log output of every scenario: 15 for the health checker and 8 for the system monitor (alert paths are forced with 0 % thresholds, so the tests give the same result on any machine).

```
$ ./tests/run-tests.sh
== app-health-checker.sh ==
PASS  200 is UP
PASS  301 followed to 200 is UP
PASS  body check passes
PASS  body check fails is DOWN
PASS  500 is DOWN
PASS  404 is DOWN
PASS  timeout is DOWN
PASS  refused is DOWN
PASS  unresolvable is DOWN
PASS  custom status regex
PASS  mixed targets exit 1
PASS  URL file is parsed
PASS  no targets is usage error
PASS  unknown flag is error
PASS  results are logged
== system-health-monitor.sh ==
PASS  healthy host exits 0
PASS  breach exits 1 with CRIT
PASS  cpu alert fires
PASS  disk alert names path
PASS  process alert fires
PASS  quiet hides OK lines
PASS  unknown flag is error
PASS  alerts are logged

Result: 23 passed, 0 failed
```

[`.github/workflows/problem-statement-2.yml`](../.github/workflows/problem-statement-2.yml) runs on every change to this folder: **ShellCheck → test suite → live demo**. The live demo job builds the actual Wisecow image, starts it read-only, and requires the checker to report UP. It then stops the container and requires the checker to report DOWN. Finally it runs the system monitor on the runner, and both logs are published in the run's summary page. The main `ci-cd.yml` pipeline ignores this folder, so changing a script does not rebuild or redeploy the app.
