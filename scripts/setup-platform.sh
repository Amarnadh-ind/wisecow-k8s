#!/usr/bin/env bash
# Installs the cluster platform layer that Wisecow depends on:
#   1. Envoy Gateway (+ Gateway API CRDs)  - north/south traffic, TLS termination
#   2. cert-manager (Gateway API enabled)  - certificate issuance and renewal
#   3. The "envoy" GatewayClass
# Idempotent: safe to re-run. Versions are pinned and can be overridden.
set -euo pipefail

ENVOY_GATEWAY_VERSION="${ENVOY_GATEWAY_VERSION:-v1.10.1}"
CERT_MANAGER_VERSION="${CERT_MANAGER_VERSION:-v1.21.3}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }

for bin in kubectl helm; do
  command -v "$bin" >/dev/null || { echo "missing dependency: $bin" >&2; exit 1; }
done

# Readiness is checked with explicit `kubectl wait` calls (works the same on
# Helm 3 and Helm 4, whose --wait semantics differ).
#
# Gateway API CRDs must exist before cert-manager starts, because cert-manager
# only checks for them at startup.
log "Installing Envoy Gateway ${ENVOY_GATEWAY_VERSION} (includes Gateway API CRDs)"
helm upgrade --install eg oci://docker.io/envoyproxy/gateway-helm \
  --version "${ENVOY_GATEWAY_VERSION}" \
  --namespace envoy-gateway-system --create-namespace \
  --timeout 5m
kubectl -n envoy-gateway-system wait deployment/envoy-gateway \
  --for=condition=Available --timeout=5m

log "Installing cert-manager ${CERT_MANAGER_VERSION} with Gateway API support"
helm upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager \
  --version "${CERT_MANAGER_VERSION}" \
  --namespace cert-manager --create-namespace \
  --set crds.enabled=true \
  --set config.apiVersion=controller.config.cert-manager.io/v1alpha1 \
  --set config.kind=ControllerConfiguration \
  --set config.gatewayAPI.enabled=true \
  --timeout 5m
kubectl -n cert-manager wait deployment --all --for=condition=Available --timeout=5m

log "Creating GatewayClass 'envoy'"
kubectl apply -f "${ROOT}/k8s/platform/gatewayclass.yaml"
kubectl wait gatewayclass/envoy --for=condition=Accepted --timeout=2m

log "Platform ready"
