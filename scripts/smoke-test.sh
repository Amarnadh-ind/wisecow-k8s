#!/usr/bin/env bash
# End-to-end checks for a running Wisecow deployment.
#
#   scripts/smoke-test.sh                       # kind/local: port-forwards to the gateway
#   scripts/smoke-test.sh https://wisecow.acme.io   # production: tests the public URL
#
# Checks: verified TLS chain, HTTP 200 + cow, security headers, HTTP->HTTPS
# redirect, negotiated TLS version, burst of requests (gateway retry policy),
# and (local) pod hardening + NetworkPolicy isolation.
set -uo pipefail

NS=wisecow
HOST=wisecow.local
BURST="${BURST:-40}"
MIN_SUCCESS_PCT="${MIN_SUCCESS_PCT:-95}"
FAILED=0
WORK="$(mktemp -d)"
PF_PID=""

cleanup() {
  [[ -n "$PF_PID" ]] && kill "$PF_PID" 2>/dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT

pass() { printf '  \033[32mPASS\033[0m %s\n' "$*"; }
fail() { printf '  \033[31mFAIL\033[0m %s\n' "$*"; FAILED=1; }
info() { printf '  \033[36mINFO\033[0m %s\n' "$*"; }
step() { printf '\n\033[1m%s\033[0m\n' "$*"; }

if [[ $# -eq 0 ]]; then
  MODE=local
  svc="$(kubectl -n envoy-gateway-system get svc \
    -l "gateway.envoyproxy.io/owning-gateway-namespace=${NS},gateway.envoyproxy.io/owning-gateway-name=wisecow" \
    -o jsonpath='{.items[0].metadata.name}')"
  [[ -n "$svc" ]] || { echo "gateway service not found" >&2; exit 1; }
  kubectl -n envoy-gateway-system port-forward "svc/${svc}" 8443:443 8080:80 >"${WORK}/pf.log" 2>&1 &
  PF_PID=$!
  for _ in $(seq 1 30); do
    (exec 3<>/dev/tcp/127.0.0.1/8443) 2>/dev/null && break
    sleep 1
  done
  # Trust only our private CA (no `curl -k` anywhere).
  kubectl -n "$NS" get secret wisecow-tls -o jsonpath='{.data.ca\.crt}' | base64 -d >"${WORK}/ca.crt"
  HTTPS=(curl -sS --max-time 10 --cacert "${WORK}/ca.crt" --connect-to "${HOST}:443:127.0.0.1:8443")
  HTTP=(curl -sS --max-time 10 --connect-to "${HOST}:80:127.0.0.1:8080")
  TLS_TARGET=127.0.0.1:8443
  CA_ARGS=(-CAfile "${WORK}/ca.crt")
else
  MODE=remote
  HOST="${1#https://}"; HOST="${HOST%%/*}"
  HTTPS=(curl -sS --max-time 10)
  HTTP=(curl -sS --max-time 10)
  TLS_TARGET="${HOST}:443"
  CA_ARGS=()
fi

step "1. HTTPS request with full certificate verification"
code="$("${HTTPS[@]}" -D "${WORK}/headers" -o "${WORK}/body" -w '%{http_code}' "https://${HOST}/")"
if [[ "$code" == 200 ]]; then pass "HTTPS 200 from https://${HOST}/ (chain verified)"; else fail "expected 200, got '${code}'"; fi
if grep -q '(oo)' "${WORK}/body"; then pass "response contains the cow"; else fail "no cow in response body"; fi
sed -n '1,14p' "${WORK}/body" | sed 's/^/        /'

step "2. Security headers"
for h in strict-transport-security x-content-type-options; do
  if grep -qi "^${h}:" "${WORK}/headers"; then pass "$(grep -i "^${h}:" "${WORK}/headers" | tr -d '\r')"; else fail "missing header ${h}"; fi
done

step "3. Plain HTTP is redirected to HTTPS"
read -r rcode rurl < <("${HTTP[@]}" -o /dev/null -w '%{http_code} %{redirect_url}' "http://${HOST}/")
if [[ "$rcode" == 301 && "$rurl" == https://* ]]; then pass "301 -> ${rurl}"; else fail "expected 301 to https, got '${rcode} ${rurl}'"; fi

step "4. TLS handshake details"
tls="$(openssl s_client -connect "$TLS_TARGET" -servername "$HOST" "${CA_ARGS[@]}" -brief </dev/null 2>&1)"
proto="$(grep -m1 'Protocol version' <<<"$tls" | awk -F': ' '{print $2}')"
verify="$(grep -m1 'Verification' <<<"$tls" | awk -F': ' '{print $2}')"
if [[ "$proto" == TLSv1.2 || "$proto" == TLSv1.3 ]]; then pass "negotiated ${proto}"; else fail "unexpected protocol '${proto}'"; fi
if [[ "$verify" == OK ]]; then pass "certificate verification: OK"; else fail "certificate verification: '${verify}'"; fi
# SECLEVEL=0 lets *our* client offer TLS 1.1, so a failure here is the
# server's refusal and not OpenSSL's own client-side policy.
if openssl s_client -connect "$TLS_TARGET" -servername "$HOST" -tls1_1 -cipher 'DEFAULT:@SECLEVEL=0' </dev/null >/dev/null 2>&1; then
  fail "server accepted a TLS 1.1 handshake"
else
  pass "server refuses TLS 1.1"
fi

step "5. Burst of ${BURST} back-to-back requests (single-connection app + gateway retries)"
ok=0
for _ in $(seq 1 "$BURST"); do
  [[ "$("${HTTPS[@]}" -o /dev/null -w '%{http_code}' "https://${HOST}/")" == 200 ]] && ok=$((ok + 1))
done
pct=$((ok * 100 / BURST))
if ((pct >= MIN_SUCCESS_PCT)); then pass "${ok}/${BURST} succeeded (${pct}%)"; else fail "${ok}/${BURST} succeeded (${pct}% < ${MIN_SUCCESS_PCT}%)"; fi

if [[ "$MODE" == local ]]; then
  step "6. Pod hardening"
  uid="$(kubectl -n "$NS" exec deploy/wisecow -- id -u 2>/dev/null)"
  if [[ "$uid" == 10001 ]]; then pass "container runs as UID ${uid} (non-root)"; else fail "container UID is '${uid}'"; fi
  # Read the mount flags (a `touch` test would fail for a non-root user anyway).
  # shellcheck disable=SC2016 # awk program is meant for the container
  rootfs="$(kubectl -n "$NS" exec deploy/wisecow -- awk '$2=="/"{print $4}' /proc/mounts 2>/dev/null)"
  if [[ "$rootfs" == ro,* ]]; then pass "root filesystem mounted read-only (${rootfs%%,*})"; else fail "root filesystem flags: '${rootfs}'"; fi
  caps="$(kubectl -n "$NS" exec deploy/wisecow -- sh -c "grep CapBnd /proc/1/status" 2>/dev/null | awk '{print $2}')"
  if [[ "$caps" == 0000000000000000 ]]; then pass "capability bounding set empty (CapBnd=${caps}, drop: ALL)"; else fail "CapBnd=${caps}"; fi

  step "7. NetworkPolicy: only the gateway may reach the app"
  # Positive control first (the gateway must be reachable from the probe pod),
  # so a probe that never started cannot be mistaken for "blocked".
  np="$(kubectl run np-probe -n default --rm -i --restart=Never --quiet \
    --image=curlimages/curl:8.11.1 --command -- sh -c "
      curl -s -m 5 -o /dev/null -w 'control=%{http_code}\n' http://${svc}.envoy-gateway-system.svc.cluster.local/
      curl -s -m 5 -o /dev/null -w 'target=%{http_code}\n'  http://wisecow.${NS}.svc.cluster.local/
      true" 2>/dev/null)"
  control="$(sed -n 's/^control=//p' <<<"$np")"
  target="$(sed -n 's/^target=//p' <<<"$np")"
  if [[ -z "$control" || "$control" == 000 ]]; then
    fail "probe pod could not reach the gateway (control='${control}'); test inconclusive"
  elif [[ "$target" == 000 ]]; then
    pass "gateway reachable (HTTP ${control}), direct access to the app blocked"
  else
    fail "a pod in 'default' reached the app directly (HTTP ${target})"
  fi
fi

echo
if ((FAILED)); then
  printf '\033[31mSmoke test FAILED\033[0m\n'
  exit 1
fi
printf '\033[32mAll smoke tests passed\033[0m\n'
