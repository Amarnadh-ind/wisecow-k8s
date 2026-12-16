# Wisecow - common tasks. Run `make help`.
SHELL := /bin/bash
CLUSTER ?= wisecow
IMAGE   ?= wisecow:local

.DEFAULT_GOAL := help

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk -F':.*?## ' '{printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

lint: ## Lint shell, Dockerfile, YAML and rendered manifests
	shellcheck wisecow.sh scripts/*.sh
	docker run --rm -v "$$PWD:/w" -w /w hadolint/hadolint hadolint Dockerfile
	yamllint -s .
	kubectl kustomize k8s/overlays/local >/dev/null
	kubectl kustomize k8s/overlays/production >/dev/null

run: ## Build and run the container locally on :4499
	docker build -t $(IMAGE) .
	docker run --rm -it -p 4499:4499 --read-only --tmpfs /tmp --cap-drop ALL $(IMAGE)

up: ## Create kind cluster, install platform, build, deploy and test (one shot)
	CLUSTER=$(CLUSTER) bash scripts/kind-up.sh

redeploy: ## Rebuild the image and roll it out to kind
	docker build -t $(IMAGE) .
	kind load docker-image $(IMAGE) --name $(CLUSTER)
	kubectl -n wisecow rollout restart deployment/wisecow
	kubectl -n wisecow rollout status deployment/wisecow

test: ## Run the end-to-end smoke test against the cluster
	bash scripts/smoke-test.sh

open: ## Port-forward the gateway: https://wisecow.local:8443 (add it to /etc/hosts)
	@svc=$$(kubectl -n envoy-gateway-system get svc -l gateway.envoyproxy.io/owning-gateway-name=wisecow -o name); \
	echo "Trust the CA:  kubectl -n wisecow get secret wisecow-tls -o jsonpath='{.data.ca\.crt}' | base64 -d > wisecow-ca.crt"; \
	echo "Then:          curl --cacert wisecow-ca.crt --resolve wisecow.local:8443:127.0.0.1 https://wisecow.local:8443/"; \
	kubectl -n envoy-gateway-system port-forward $$svc 8443:443 8080:80

security: ## Apply the KubeArmor runtime policies (requires KubeArmor)
	kubectl apply -f k8s/security/kubearmor-policy.yaml

down: ## Delete the kind cluster
	kind delete cluster --name $(CLUSTER)

.PHONY: help lint run up redeploy test open security down
