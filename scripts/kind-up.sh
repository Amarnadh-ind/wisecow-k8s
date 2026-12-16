#!/usr/bin/env bash
# One command to a working local environment:
#   kind cluster -> platform (Envoy Gateway, cert-manager) -> build -> deploy -> test
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLUSTER="${CLUSTER:-wisecow}"
IMAGE="wisecow:local"

for bin in docker kind kubectl helm; do
  command -v "$bin" >/dev/null || { echo "missing dependency: $bin" >&2; exit 1; }
done

if ! kind get clusters | grep -qx "$CLUSTER"; then
  kind create cluster --name "$CLUSTER" --config "${ROOT}/kind-config.yaml" --wait 120s
fi
kubectl config use-context "kind-${CLUSTER}" >/dev/null

bash "${ROOT}/scripts/setup-platform.sh"

docker build -t "$IMAGE" "$ROOT"
kind load docker-image "$IMAGE" --name "$CLUSTER"

bash "${ROOT}/scripts/deploy.sh" local
bash "${ROOT}/scripts/smoke-test.sh"
