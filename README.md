# Wisecow on Kubernetes: containerised, TLS-secured, continuously delivered

[![CI/CD](https://github.com/Amarnadh-ind/wisecow-k8s/actions/workflows/ci-cd.yml/badge.svg)](https://github.com/Amarnadh-ind/wisecow-k8s/actions/workflows/ci-cd.yml)
[![Problem Statement 2](https://github.com/Amarnadh-ind/wisecow-k8s/actions/workflows/problem-statement-2.yml/badge.svg)](https://github.com/Amarnadh-ind/wisecow-k8s/actions/workflows/problem-statement-2.yml)

AccuKnox DevOps Trainee Practical Assessment: **Problem Statement 1** (this page) and **[Problem Statement 2](problem-statement-2/README.md)** (Bash automation scripts).
The [Wisecow](https://github.com/nyrahul/wisecow) app (`fortune | cowsay` served over `netcat`) packaged as a hardened container, deployed to Kubernetes behind a TLS-terminating **Gateway API** gateway, and shipped by a GitHub Actions pipeline that builds, scans, signs, tests on a real cluster and deploys.

```
$ curl https://wisecow.local/
<pre> _________________________________________
/ You will be successful in your work.    \
 -----------------------------------------
        \   ^__^
         \  (oo)\_______
            (__)\       )\/\
                ||----w |
                ||     ||</pre>
```

---

## Requirements → delivery

| Requirement | Where | What was done |
|---|---|---|
| Dockerfile | [`Dockerfile`](Dockerfile) | Non-root (UID 10001), read-only-root compatible, `tini` as PID 1, OCI labels, healthcheck, allow-list `.dockerignore` |
| K8s manifests | [`k8s/`](k8s) | Kustomize base + `local` / `production` overlays |
| Exposed as a Service | [`service.yaml`](k8s/base/service.yaml) | ClusterIP Service, published through a Gateway API `Gateway` + `HTTPRoute` |
| CI: build & push on commit | [`ci-cd.yml`](.github/workflows/ci-cd.yml) → `build` | Multi-arch (amd64/arm64) image to GHCR, SBOM + SLSA provenance, Trivy gate, cosign keyless signature |
| **Challenge:** continuous deployment | `ci-cd.yml` → `e2e`, `deploy` | Every commit is deployed to a fresh **kind** cluster and tested; `main` is deployed to your cluster pinned by **digest**, with automatic rollback |
| **Challenge:** TLS | [`gateway.yaml`](k8s/base/gateway.yaml), [`certificate.yaml`](k8s/base/certificate.yaml) | cert-manager certificates (private CA locally, Let's Encrypt in production), HTTP→HTTPS 301, HSTS, TLS ≥ 1.2 |
| Bonus: runtime zero-trust | [`k8s/security/`](k8s/security/kubearmor-policy.yaml) | KubeArmor least-privilege process allow-list, derived from a real `execve` trace |

### Problem Statement 2

Two of the four scripting objectives, in Bash, with their own tests and CI. Details and real output: **[problem-statement-2/README.md](problem-statement-2/README.md)**.

| Objective | Script | Highlights |
|---|---|---|
| 1. System health monitoring | [`system-health-monitor.sh`](problem-statement-2/system-health-monitor.sh) | CPU (from `/proc/stat` deltas), memory, disk, process count; configurable thresholds; WARN/CRIT alerts to console + log; names the top CPU consumers; cron-friendly exit codes; loop mode |
| 4. Application health checker | [`app-health-checker.sh`](problem-statement-2/app-health-checker.sh) | UP/DOWN from HTTP status codes; retries before alerting; timeout, DNS, TLS and refused-connection causes reported; optional body check; private-CA TLS; many targets from a file. CI proves it against the real Wisecow container |

---

## Architecture

```mermaid
flowchart LR
    user([Client]) -- "HTTPS :443<br/>(HTTP :80 → 301)" --> gw

    subgraph egs [ns: envoy-gateway-system]
        gw["Envoy proxy<br/>Gateway API · TLS termination<br/>HSTS · retry on connect-failure"]
    end

    subgraph cm [ns: cert-manager]
        certmgr["cert-manager<br/>issues & renews wisecow-tls"]
    end

    subgraph ns [ns: wisecow · PSA restricted · default-deny NetworkPolicy]
        svc["Service wisecow :80"] --> p1["Pod wisecow<br/>:4499"]
        svc --> p2["Pod wisecow<br/>:4499"]
        secret[("Secret<br/>wisecow-tls")]
    end

    gw -- "only allowed path<br/>(NetworkPolicy)" --> svc
    certmgr -. writes .-> secret
    gw -. reads cert .-> secret
```

```mermaid
flowchart LR
    push([git push / PR]) --> lint["lint<br/>shellcheck · hadolint · yamllint<br/>actionlint · kubeconform"]
    lint --> build["build<br/>Trivy gate · multi-arch push<br/>SBOM · provenance · cosign"]
    lint --> e2e["e2e on kind<br/>Envoy Gateway + cert-manager<br/>deploy · HTTPS + security tests"]
    build --> deploy{{"deploy (main / tags)<br/>digest-pinned · dry-run<br/>rollout · auto-rollback · smoke test"}}
    e2e --> deploy
```

---

## Quick start (local, about 5 minutes)

**Prerequisites:** Docker, [kind](https://kind.sigs.k8s.io/), kubectl, Helm.

```bash
make up      # kind cluster → Envoy Gateway + cert-manager → build → deploy → smoke test
make open    # port-forward the gateway; prints the curl command to try it
make down    # delete the cluster
```

`make up` ends with the same smoke test CI runs. Real output from an actual run:

```
1. HTTPS request with full certificate verification
  PASS HTTPS 200 from https://wisecow.local/ (chain verified)
  PASS response contains the cow
2. Security headers
  PASS strict-transport-security: max-age=31536000; includeSubDomains
  PASS x-content-type-options: nosniff
3. Plain HTTP is redirected to HTTPS
  PASS 301 -> https://wisecow.local/
4. TLS handshake details
  PASS negotiated TLSv1.3
  PASS certificate verification: OK
  PASS server refuses TLS 1.1
5. Burst of 40 back-to-back requests (single-connection app + gateway retries)
  PASS 40/40 succeeded (100%)
6. Pod hardening
  PASS container runs as UID 10001 (non-root)
  PASS root filesystem mounted read-only (ro)
  PASS capability bounding set empty (CapBnd=0000000000000000, drop: ALL)
7. NetworkPolicy: only the gateway may reach the app
  PASS gateway reachable (HTTP 404), direct access to the app blocked
```

Only want the container? `make run`, then open <http://localhost:4499>.

All targets: `make help`.

---

## CI/CD pipeline

One workflow, [`.github/workflows/ci-cd.yml`](.github/workflows/ci-cd.yml), four jobs:

| Job | Runs on | What it proves |
|---|---|---|
| **lint** | every push / PR | Shell, Dockerfile, YAML, workflow syntax and rendered manifests are valid |
| **build** | every push / PR (push only outside PRs) | Image builds; no fixable CRITICAL CVEs; multi-arch image pushed to `ghcr.io/<owner>/wisecow` with tags `sha-<commit>`, `main`, `latest`, semver; SBOM + provenance attached; signed with cosign (keyless OIDC) |
| **e2e** | every push / PR | The exact Dockerfile and manifests work on a **real 2-node Kubernetes cluster** (kind): TLS chain verifies, redirect and HSTS work, pods are hardened, NetworkPolicy isolates the app |
| **deploy** | `main` and `v*` tags | Deploys to your cluster **by image digest**: server-side dry run → apply → `rollout status` → **automatic `rollout undo` on failure** → public HTTPS smoke test |

A weekly scheduled run rebuilds the image, so Debian security fixes reach production without anyone touching the repo.

### Enabling deployment to your own cluster

The pipeline is green without any setup: if no cluster is configured, the `deploy` job still passes, but its deployment steps are skipped and the run summary says **"Production deploy skipped"**. The `e2e` job has already deployed and tested the exact same build on a real kind cluster. To deploy to a real cluster (GKE, EKS, AKS, k3s, ...):

1. **Settings → Environments → New environment** named `production` (add required reviewers for a manual approval gate, if wanted).
2. In that environment add:

   | Type | Name | Value |
   |---|---|---|
   | Secret | `KUBECONFIG_B64` | `base64 -w0 < kubeconfig` (a ServiceAccount kubeconfig scoped to the `wisecow` namespace is best) |
   | Variable | `WISECOW_HOST` | e.g. `wisecow.example.com` |
   | Variable | `ACME_EMAIL` | your e-mail for Let's Encrypt |
   | Variable | `MANAGE_PLATFORM` | `true` to let CD install/upgrade Envoy Gateway + cert-manager |

3. Make the GHCR package public (**Packages → wisecow → Package settings → Change visibility**) or add an `imagePullSecret`.
4. Push to `main`. Once the gateway has an external IP, point DNS for `WISECOW_HOST` at it; cert-manager then obtains the Let's Encrypt certificate automatically.

---

## TLS design

- **Termination:** Envoy Gateway terminates TLS on the `https` listener using the `wisecow-tls` Secret. Port 80 only redirects (301) and serves ACME HTTP-01 challenges.
- **Certificates:** cert-manager issues and renews them (90-day ECDSA P-256 certificates, renewed 30 days before expiry, private key rotated on every renewal).
  - `local` overlay: a private CA chain (self-signed bootstrap → CA → issuer). Tests verify against that CA; `curl -k` is never used.
  - `production` overlay: Let's Encrypt via HTTP-01 through the Gateway API (`letsencrypt-staging` for testing, `letsencrypt-prod`).
- **Hardening:** TLS 1.2 minimum (`ClientTrafficPolicy`), HSTS and `X-Content-Type-Options` on every response.
- **Inside the cluster:** traffic from the gateway to the pods is plain HTTP, but it is confined by NetworkPolicy to the gateway → app path. For encryption inside the cluster too, add a mesh with automatic mTLS (Istio ambient, Linkerd). That is a platform decision, so it is left out of this app's manifests.

> **Why Gateway API and not Ingress?** The community `ingress-nginx` controller was [retired in March 2026](https://kubernetes.io/blog/2025/11/11/ingress-nginx-retirement/): no more releases or security fixes. The Kubernetes project recommends migrating to Gateway API, so a new deployment should not start on Ingress. Envoy Gateway is a CNCF implementation, and cert-manager supports Gateway API natively.

---

## Security design (defence in depth)

| Layer | Control |
|---|---|
| **Supply chain** | All third-party actions pinned to commit SHAs (tags are mutable; see the [March 2026 trivy-action tag hijack](https://github.com/aquasecurity/trivy/security/advisories/GHSA-69fq-xp46-6x23)); Dependabot keeps them current; `permissions: {}` by default, each job requests only what it needs; checkout with `persist-credentials: false` |
| **Image** | Trivy gate on fixable CRITICAL CVEs; SARIF report to code scanning; SBOM + SLSA provenance; cosign keyless signature; deploys pinned by digest, not a mutable tag |
| **Container** | Non-root UID 10001, `readOnlyRootFilesystem`, all capabilities dropped, no privilege escalation, `seccompProfile: RuntimeDefault`, writable `/tmp` only (8 Mi, in memory), no ServiceAccount token mounted |
| **Namespace** | Pod Security Admission `restricted` (enforce), so a non-hardened pod is rejected |
| **Network** | Default-deny ingress **and** egress; only the gateway namespace may reach port 4499; the app needs no egress, not even DNS |
| **Runtime** | KubeArmor process allow-list (optional, below) |
| **Availability** | 2+ replicas spread across nodes, PDB `minAvailable: 1`, HPA 2-6 on CPU, zero-downtime rolling updates (`maxUnavailable: 0`), startup/readiness/liveness probes |

### Bonus: KubeArmor zero-trust policy

[`k8s/security/kubearmor-policy.yaml`](k8s/security/kubearmor-policy.yaml) applies least privilege at runtime. Only the binaries the app really executes may run; everything else (`kubectl exec` shells, `apt`, a binary dropped in `/tmp`) is blocked at the kernel's LSM layer. The list was not guessed: it comes from tracing every `execve()` while the app served requests (`strace -f -e trace=execve`).

```bash
karmor install                         # or the KubeArmor Helm chart
make security                          # kubectl apply -f k8s/security/kubearmor-policy.yaml
karmor logs -n wisecow --logFilter=all
kubectl -n wisecow exec deploy/wisecow -- sh   # → Permission denied
```

Recommended rollout: start with `action: Audit`, review the logs under real traffic, then switch to `Allow` (enforce).

---

## App changes (and one known limitation)

The app logic is unchanged. Four small edits to [`wisecow.sh`](wisecow.sh) make it container-friendly:

1. **`SRVPORT` from the environment** (default 4499).
2. **FIFO in a private temp dir** (`mktemp -d`), so the root filesystem can be read-only.
3. **Valid HTTP response:** `HTTP/1.1 200 OK` with `Content-Type` and `Connection: close`, CRLF-terminated. Upstream sent a status line without a reason phrase and no headers.
4. **Clean shutdown:** a SIGTERM/SIGINT trap and FIFO cleanup. Together with `tini -g` as PID 1, a pod now stops in about 2 s (measured) instead of waiting 30 s for SIGKILL.

**Known limitation:** the upstream server handles one connection at a time. Between requests it briefly stops listening (about 20 ms), so back-to-back requests to a single instance are refused. Rather than rewrite the developer's app, the platform absorbs this:

- the gateway **retries connection failures** (safe, since every request is an idempotent GET) on the same or another pod ([`traffic-policy.yaml`](k8s/base/traffic-policy.yaml));
- there are always **≥ 2 replicas**;
- probes are **tolerant** (TCP liveness, `failureThreshold: 3`), so a probe that collides with a user request never restarts a healthy pod.

The e2e burst test (40 back-to-back requests) verifies this on every commit. The long-term fix is a concurrent server (`socat ... fork`, or a few lines of Go/Python), to raise with the app owner.

---

## Design decisions

| Decision | Why |
|---|---|
| Gateway API + Envoy Gateway | Ingress-nginx is retired; Gateway API is the upstream standard, with typed policies instead of annotation strings |
| Kustomize, not Helm | One app with two environments: plain YAML plus overlays is easier to review than templates; `kubectl apply -k` needs no extra tool |
| GHCR | No extra registry credentials: CI authenticates with the built-in `GITHUB_TOKEN` |
| Deploy by digest | A tag can be re-pushed; a digest is the exact bytes that were scanned, signed and tested |
| Push-based CD from Actions | Fits the assessment brief. In production I would move to pull-based GitOps (Argo CD / Flux): no cluster credentials in CI, drift detection, `git revert` as rollback |
| e2e on kind for every PR | Validates CRDs against the real API server, not just a schema, and proves TLS and NetworkPolicy behaviour before merge |
| No `replicas` in the base Deployment | The HPA owns the replica count, so a CD `apply` never fights the autoscaler (the local overlay pins 2 and drops the HPA, since kind has no metrics-server) |

---

## Repository layout

```
.
├── wisecow.sh                    # the app (upstream + 4 container-friendly fixes)
├── Dockerfile / .dockerignore    # hardened image
├── Makefile                      # make up | open | test | run | security | down
├── kind-config.yaml              # 2-node local cluster
├── scripts/
│   ├── setup-platform.sh         # Envoy Gateway + cert-manager + GatewayClass (pinned versions)
│   ├── deploy.sh                 # kustomize deploy, dry run, rollout wait, auto-rollback
│   ├── kind-up.sh                # one-shot local environment
│   └── smoke-test.sh             # HTTPS, headers, redirect, TLS, burst, hardening, NetworkPolicy
├── problem-statement-2/           # Problem Statement 2: Bash scripts + tests (own README)
│   ├── system-health-monitor.sh  # objective 1: CPU / memory / disk / process thresholds
│   ├── app-health-checker.sh     # objective 4: HTTP UP/DOWN checker
│   └── tests/                    # 23-case suite + mock HTTP server
├── k8s/
│   ├── base/                     # Deployment, Service, Gateway, HTTPRoutes, Certificate, policies, HPA, PDB, NetworkPolicy
│   ├── overlays/local/           # private CA, ClusterIP gateway, 2 fixed replicas
│   ├── overlays/production/      # Let's Encrypt issuers, real hostname, ACME NetworkPolicy
│   ├── platform/                 # GatewayClass
│   └── security/                 # KubeArmor policies
└── .github/
    ├── workflows/ci-cd.yml       # lint → build/scan/sign/push + e2e → deploy
    ├── workflows/problem-statement-2.yml  # shellcheck → tests → live demo vs. real Wisecow
    └── dependabot.yml
```

---

## Troubleshooting

| Symptom | Check |
|---|---|
| Certificate not `Ready` | `kubectl -n wisecow describe certificate wisecow-tls`, then `kubectl get challenges -A` (production: DNS must point at the gateway IP) |
| Gateway not `Programmed` | `kubectl -n wisecow describe gateway wisecow`; `kubectl -n envoy-gateway-system logs deploy/envoy-gateway` |
| 503 from the gateway | `kubectl -n wisecow get endpoints wisecow`, then pod readiness and `kubectl -n wisecow logs deploy/wisecow` |
| `ImagePullBackOff` in production | GHCR package is private: make it public or add an `imagePullSecret` |
| Pods rejected on create | PSA `restricted` is enforced: `kubectl get events -n wisecow` names the missing setting |

---

Upstream app © [nyrahul/wisecow](https://github.com/nyrahul/wisecow), Apache-2.0.
