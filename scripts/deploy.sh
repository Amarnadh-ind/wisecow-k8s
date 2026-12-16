#!/usr/bin/env bash
# Deploys Wisecow with kustomize and waits until it is actually serving.
#
# Usage: scripts/deploy.sh <local|production>
#
# Optional environment (used by CI for production):
#   IMAGE        full image reference, ideally pinned by digest
#                e.g. ghcr.io/acme/wisecow@sha256:abc...
#   WISECOW_HOST public hostname (replaces wisecow.example.com)
#   ACME_EMAIL   Let's Encrypt account e-mail (replaces admin@example.com)
#
# On a failed rollout the Deployment is rolled back automatically.
set -euo pipefail

OVERLAY="${1:?usage: deploy.sh <local|production>}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIR="${ROOT}/k8s/overlays/${OVERLAY}"
NS=wisecow
[[ -d "$DIR" ]] || { echo "unknown overlay: $OVERLAY" >&2; exit 1; }

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }

# Retry helper: cert-manager's webhook can need a few seconds after install.
retry() {
  local n=0
  until "$@"; do
    n=$((n + 1))
    if ((n >= 5)); then return 1; fi
    echo "  retrying in $((n * 5))s ($n/5)..."
    sleep $((n * 5))
  done
}

if [[ -n "${IMAGE:-}" ]]; then
  log "Pinning image to ${IMAGE}"
  command -v yq >/dev/null || { echo "IMAGE is set but yq (mikefarah v4) is not installed" >&2; exit 1; }
  ref="${IMAGE%@*}"
  last="${ref##*/}" # only the last path segment can carry a tag (registry may have :port)
  if [[ "$last" == *:* ]]; then name="${ref%:*}"; tag="${last##*:}"; else name="$ref"; tag=latest; fi
  if [[ "$IMAGE" == *@sha256:* ]]; then
    NAME="$name" DIGEST="${IMAGE#*@}" yq -i \
      '(.images[] | select(.name == "wisecow")) |= {"name": "wisecow", "newName": env(NAME), "digest": env(DIGEST)}' \
      "${DIR}/kustomization.yaml"
  else
    NAME="$name" TAG="$tag" yq -i \
      '(.images[] | select(.name == "wisecow")) |= {"name": "wisecow", "newName": env(NAME), "newTag": env(TAG)}' \
      "${DIR}/kustomization.yaml"
  fi
fi

if [[ -n "${WISECOW_HOST:-}" ]]; then
  log "Using hostname ${WISECOW_HOST}"
  sed -i "s/wisecow\.example\.com/${WISECOW_HOST}/g" "${DIR}/kustomization.yaml"
fi
if [[ -n "${ACME_EMAIL:-}" && -f "${DIR}/letsencrypt-issuers.yaml" ]]; then
  sed -i "s/admin@example\.com/${ACME_EMAIL}/g" "${DIR}/letsencrypt-issuers.yaml"
fi

# Namespace first: a server-side dry run of namespaced objects fails on the
# very first deploy if their namespace does not exist yet.
kubectl apply -f "${ROOT}/k8s/base/namespace.yaml"

log "Validating rendered manifests against the cluster (server-side dry run)"
retry kubectl apply -k "$DIR" --dry-run=server >/dev/null

log "Applying overlay '${OVERLAY}'"
retry kubectl apply -k "$DIR"

log "Waiting for rollout"
if ! kubectl -n "$NS" rollout status deployment/wisecow --timeout=180s; then
  echo "Rollout failed - rolling back" >&2
  kubectl -n "$NS" rollout undo deployment/wisecow || true
  kubectl -n "$NS" rollout status deployment/wisecow --timeout=120s || true
  exit 1
fi

log "Waiting for Gateway to be programmed"
kubectl -n "$NS" wait gateway/wisecow --for=condition=Programmed --timeout=300s

log "Waiting for TLS certificate"
if ! kubectl -n "$NS" wait certificate/wisecow-tls --for=condition=Ready --timeout=300s; then
  if [[ "$OVERLAY" == "local" ]]; then
    kubectl -n "$NS" describe certificate wisecow-tls >&2
    exit 1
  fi
  # Production: the very first ACME order cannot succeed until DNS points at
  # the gateway's load balancer, so report instead of failing the deploy.
  addr="$(kubectl -n "$NS" get gateway wisecow -o jsonpath='{.status.addresses[0].value}')"
  echo "::warning::Certificate not ready yet. Point DNS for ${WISECOW_HOST:-your host} at ${addr:-<pending>}" \
       "then check: kubectl -n ${NS} describe certificate wisecow-tls"
fi

kubectl -n "$NS" get deploy,pods,svc,gateway,httproute,certificate -o wide
log "Deployed"
