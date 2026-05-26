# team-gitops

> **Evidence notice:** This GitHub repository is a mirror of the GitOps repository originally hosted on a private **Gitea** instance running on a team virtual machine (`130.15.5.206`) as part of **CISC-814 (DevOps and MLOps) — Queen's University, Summer 2026**. All ArgoCD sync loops, Argo Rollouts canary deployments, Prometheus scraping, and Grafana dashboards ran against a live **k3d** Kubernetes cluster on that local infrastructure. This repo exists as a public record of the GitOps manifests and monitoring configuration.

---

## Table of Contents

- [Project Overview](#project-overview)
- [System Architecture](#system-architecture)
- [Repository Structure](#repository-structure)
- [Infrastructure Prerequisites](#infrastructure-prerequisites)
- [Part B — Task Breakdown](#part-b--task-breakdown)
  - [Task 1 — Kubernetes Base Manifests](#task-1--kubernetes-base-manifests)
  - [Task 2 — Kustomize Overlays](#task-2--kustomize-overlays)
  - [Task 3 — ArgoCD Application & Sync Loop](#task-3--argocd-application--sync-loop)
  - [Task 4 — Canary Deployment with Argo Rollouts](#task-4--canary-deployment-with-argo-rollouts)
  - [Task 5 — Prometheus Metrics & ServiceMonitor](#task-5--prometheus-metrics--servicemonitor)
  - [Task 6 — Grafana Dashboard](#task-6--grafana-dashboard)
- [Canary Rollout Strategy](#canary-rollout-strategy)
- [Grafana Dashboard Panels](#grafana-dashboard-panels)
- [Key Design Decisions](#key-design-decisions)
- [Challenges & Solutions](#challenges--solutions)
- [Team](#team)

---

## Project Overview

This repository contains all Kubernetes manifests, Kustomize overlays, ArgoCD configuration, and monitoring definitions for the `ml-sentiment-app` — a FastAPI + TextBlob sentiment analysis microservice. It follows the **two-repository GitOps pattern**: application source code and CI live in [`ml-sentiment-app`](https://github.com/<org>/ml-sentiment-app), while all deployment state lives here.

The live cluster always reflects the desired state declared in this repository. ArgoCD continuously polls the `main` branch and applies any delta between declared and actual cluster state — no manual `kubectl apply` is required after initial setup.

---

## System Architecture

```
CI produces image → Local Registry (registry.local:5000)
                              │
          Developer manually updates newTag SHA in
          overlays/production/kustomization.yaml
                              │
                              ▼
              ┌─────────────────────────────┐
              │   Gitea: team-gitops repo   │  ◀── this repo (mirrored on GitHub)
              │   (main branch)             │
              └─────────────────────────────┘
                              │  ArgoCD polls every ~3 min
                              │  (or immediately on webhook)
                              ▼
                        ┌──────────┐
                        │  ArgoCD  │  auto-sync · self-heal · prune
                        └──────────┘
                              │  kubectl apply (Kustomize overlay)
                              ▼
              ┌───────────────────────────────────────┐
              │         k3d Kubernetes Cluster         │
              │         k3d-cisc814-team1              │
              │                                       │
              │  ┌────────────┐  ┌─────────────────┐  │
              │  │  ConfigMap │  │ Argo Rollout     │  │
              │  │  (config)  │  │ (canary strategy)│  │
              │  └────────────┘  └─────────────────┘  │
              │                         │              │
              │         ┌───────────────┴────────┐     │
              │         ▼                        ▼     │
              │  ┌─────────────┐      ┌──────────────┐ │
              │  │  Stable Svc │      │  Canary Svc  │ │
              │  │  (80% traffic)     │  (20%→100%)  │ │
              │  └─────────────┘      └──────────────┘ │
              │                                       │
              │  ┌────────────────────────────────┐   │
              │  │  Prometheus + ServiceMonitor    │   │
              │  │  scrapes /metrics every 15s     │   │
              │  └────────────────────────────────┘   │
              │                                       │
              │  ┌────────────────────────────────┐   │
              │  │  Grafana  (dashboard as code)   │   │
              │  │  provisioned via ConfigMap      │   │
              │  └────────────────────────────────┘   │
              └───────────────────────────────────────┘
```

---

## Repository Structure

```
team-gitops/
├── apps/
│   └── ml-sentiment-app/
│       ├── base/
│       │   ├── kustomization.yaml      # Common labels + resource list
│       │   ├── configmap.yaml          # APP_ENV, LOG_LEVEL, PORT
│       │   ├── deployment.yaml         # Reference only (superseded by rollout.yaml)
│       │   ├── rollout.yaml            # Argo Rollout — canary strategy
│       │   ├── service.yaml            # ClusterIP — stable traffic
│       │   └── canary-service.yaml     # ClusterIP — canary traffic
│       └── overlays/
│           └── production/
│               └── kustomization.yaml  # Replica count, resource limits, image SHA tag
├── monitoring/
│   ├── servicemonitor.yaml             # Prometheus ServiceMonitor CRD
│   ├── grafana-dashboard.json          # Exported Grafana dashboard JSON
│   └── grafana-dashboard-configmap.yaml # Dashboard provisioned as Kubernetes ConfigMap
└── argocd-application.yaml             # ArgoCD Application manifest
```

---

## Infrastructure Prerequisites

This GitOps repo targets a k3d cluster with the following components pre-installed (all provisioned automatically via `manage-cluster.sh create <team>`):

| Component | Namespace | Purpose |
|-----------|-----------|---------|
| k3d | — | Local Kubernetes cluster manager |
| ArgoCD | `argocd` | GitOps continuous delivery controller |
| Argo Rollouts | `argo-rollouts` | Progressive canary delivery |
| kube-prometheus-stack | `monitoring` | Prometheus Operator + Grafana |
| Local Docker Registry | host `localhost:5001` / in-cluster `registry.local:5000` | Image storage |

**Cluster setup (local infrastructure only):**

```bash
# Create the cluster
bash manage-cluster.sh create team1

# Set kubectl context
kubectl config use-context k3d-cisc814-team1

# Verify components
bash manage-cluster.sh ensure-components team1
```

---

## Part B — Task Breakdown

### Task 1 — Kubernetes Base Manifests

Three base manifests define the foundational workload:

**`base/configmap.yaml`** — externalises runtime configuration from the container image:

```yaml
data:
  APP_ENV: "production"
  LOG_LEVEL: "info"
  PORT: "8000"
```

**`base/deployment.yaml`** — specifies 2 replicas, resource requests (`100m` CPU / `128Mi` memory) and limits (`500m` CPU / `512Mi` memory), and HTTP liveness + readiness probes pointing to `/health`.

> Note: `deployment.yaml` is kept for reference but is **replaced by `rollout.yaml`** in `base/kustomization.yaml` (Task 4).

**`base/service.yaml`** — exposes the app via `ClusterIP` on port `80`, forwarding to container port `8000`.

**Verify locally:**

```bash
kubectl apply -f apps/ml-sentiment-app/base/configmap.yaml \
              -f apps/ml-sentiment-app/base/deployment.yaml \
              -f apps/ml-sentiment-app/base/service.yaml

kubectl wait --for=condition=Ready pods -l app=ml-sentiment-app --timeout=120s

kubectl port-forward svc/ml-sentiment-app 8080:80
curl http://localhost:8080/health
curl -X POST http://localhost:8080/predict \
  -H "Content-Type: application/json" \
  -d '{"text": "Excellent!"}'
```

---

### Task 2 — Kustomize Overlays

**`base/kustomization.yaml`** injects two common labels into all managed resources:

```yaml
commonLabels:
  app.kubernetes.io/name: ml-sentiment-app
  app.kubernetes.io/part-of: cisc814
```

**`overlays/production/kustomization.yaml`** overrides:
- Replica count
- Resource limits (via JSON 6902 patch)
- Image tag (`newTag: <git-sha>`) — updated manually after each CI build to record the promoted revision

**Apply the production overlay:**

```bash
kubectl apply -k apps/ml-sentiment-app/overlays/production
```

> The `newTag` value in `overlays/production/kustomization.yaml` is the only line that changes between deployments. It is read directly from the CI workflow log to prevent transcription errors.

---

### Task 3 — ArgoCD Application & Sync Loop

**`argocd-application.yaml`** (at repo root) points ArgoCD at this repository:

```yaml
spec:
  source:
    repoURL: http://cisc814-gitea:3000/<org>/team-gitops.git
    targetRevision: main
    path: apps/ml-sentiment-app/overlays/production
  destination:
    server: https://kubernetes.default.svc
    namespace: default
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
```

**Apply once to bootstrap:**

```bash
kubectl apply -f argocd-application.yaml
```

After this, all subsequent changes are applied by ArgoCD automatically upon detecting a commit to `main`. The sync loop was validated by pushing a minor manifest change and observing the ArgoCD web UI transition from `OutOfSync` → `Synced` within seconds.

---

### Task 4 — Canary Deployment with Argo Rollouts

The standard `Deployment` is replaced by an **Argo Rollout** (`base/rollout.yaml`) with a canary strategy. Two Services are required:

| Service | File | Role |
|---------|------|------|
| `ml-sentiment-app` | `base/service.yaml` | Stable — receives majority traffic |
| `ml-sentiment-app-canary` | `base/canary-service.yaml` | Canary — receives new-version traffic |

`base/kustomization.yaml` lists `rollout.yaml` (not `deployment.yaml`) as the active resource.

**Monitor a live rollout:**

```bash
# Watch progression through all canary steps
kubectl argo rollouts get rollout ml-sentiment-app --watch

# Open the Argo Rollouts dashboard (check manage-cluster.sh info for URL)
```

See [Canary Rollout Strategy](#canary-rollout-strategy) for the full step table.

---

### Task 5 — Prometheus Metrics & ServiceMonitor

**`monitoring/servicemonitor.yaml`** instructs the Prometheus operator to scrape `/metrics` every 15 seconds:

```yaml
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: ml-sentiment-app
  endpoints:
    - port: http
      path: /metrics
      interval: 15s
```

> The `matchLabels` must exactly match the labels on `base/service.yaml` — a mismatch will silently prevent scrape discovery. This was a real challenge encountered during implementation (see [Challenges & Solutions](#challenges--solutions)).

**Verify scrape target:**

```bash
kubectl port-forward svc/kube-prometheus-stack-prometheus -n monitoring 9090:9090
# Open http://localhost:9090 → Status → Targets → look for ml-sentiment-app
```

---

### Task 6 — Grafana Dashboard

The Grafana dashboard is provisioned as code via a Kubernetes ConfigMap:

**`monitoring/grafana-dashboard-configmap.yaml`:**

```yaml
metadata:
  namespace: monitoring
  labels:
    grafana_dashboard: "1"   # Grafana sidecar auto-provisions any ConfigMap with this label
data:
  ml-sentiment-app.json: |
    <exported dashboard JSON>
```

The raw dashboard JSON is also committed to `monitoring/grafana-dashboard.json` for readability. After pushing this ConfigMap, the dashboard appears in Grafana automatically — no manual UI import required.

See [Grafana Dashboard Panels](#grafana-dashboard-panels) for the PromQL queries used.

---

## Canary Rollout Strategy

The rollout progresses through five weight steps with 30-second pauses between each, allowing Prometheus metrics and Grafana data to be reviewed before further promotion.

| Step | Canary Weight | Stable Weight | Pause |
|------|--------------|---------------|-------|
| 1 | 20% | 80% | 30s |
| 2 | 40% | 60% | 30s |
| 3 | 60% | 40% | 30s |
| 4 | 80% | 20% | 30s |
| 5 | 100% | 0% | Full promotion |

At step 5 the canary ReplicaSet becomes the new stable ReplicaSet and the old stable ReplicaSet is scaled down. If a regression is detected at any step, a rollback can be triggered before 100% of traffic is affected — significantly reducing deployment blast radius.

---

## Grafana Dashboard Panels

The dashboard (`monitoring/grafana-dashboard.json`) contains four panels:

| Panel | PromQL | Description |
|-------|--------|-------------|
| **Request Rate** | `rate(prediction_requests_total[5m])` | Per-second prediction throughput over 5-minute window |
| **Error Rate (5xx)** | `rate(prediction_requests_total{status=~"5.."}[5m])` | Rate of server-side errors |
| **Prediction Latency** | `histogram_quantile(0.50\|0.95\|0.99, rate(prediction_request_duration_seconds_bucket[5m]))` | p50 / p95 / p99 latency |
| **Pod Resource Usage** | `rate(container_cpu_usage_seconds_total{pod=~"ml-sentiment-app.*"}[5m])` + `container_memory_usage_bytes{pod=~"ml-sentiment-app.*"}` | CPU and memory per pod |

---

## Key Design Decisions

**Two-repository pattern** — Application source and deployment manifests are in separate repositories. This ensures application logic changes and deployment configuration changes are independently auditable, reviewable, and have separate access controls.

**Manual SHA promotion gate** — After CI builds a new image, a team member manually updates `newTag` in `overlays/production/kustomization.yaml` with the commit SHA. This deliberate manual step creates an explicit audit record of which image version was promoted to production, rather than automatically deploying every commit.

**Kustomize `commonLabels`** — Labels are injected once in `base/kustomization.yaml` and propagated to all resources automatically, eliminating label drift across manifests. Note: these labels are also injected into the Rollout's pod template selector, which is immutable after creation — careful planning before initial deployment is required.

**Dashboard as code** — The Grafana dashboard is version-controlled in the GitOps repository and provisioned via ConfigMap, making it reproducible across cluster recreations and consistent with GitOps principles.

---

## Challenges & Solutions

**Mypy third-party stubs** — `textblob` and `prometheus_client` lack official stub packages, causing import errors. Resolved by adding both to the `ignore_missing_imports` override list in `pyproject.toml` in the app repo.

**ServiceMonitor label mismatch** — Initial label selector mismatches between the ServiceMonitor and the Service caused the app to not appear as a Prometheus scrape target. Resolved by aligning `app.kubernetes.io/name` labels across `base/service.yaml` and `monitoring/servicemonitor.yaml`.

**Kustomize `commonLabels` + Argo Rollouts immutability** — `commonLabels` injects into the Rollout's pod template selector, which is immutable once created. Redeployments after label changes required deleting and recreating the Rollout. Mitigated by finalising the label structure before initial deployment.

**SHA copy accuracy** — Manual SHA updates risk transcription errors. Mitigated by reading the SHA directly from the CI workflow log output and using copy-paste.

---

## Team

**Group 1 — CISC-814, Queen's University, Summer 2026**  
**VM:** `130.15.5.206` · **Cluster:** `k3d-cisc814-team1`

| Member | Primary Responsibilities |
|--------|-------------------------|
| Mohamed Mahmoud | CI pipeline coordination, SBOM generation, ruff/mypy/pytest stages, Gitea Actions setup, architecture diagram |
| Ahmed Rayyan | Repository setup, branch protection, Kubernetes base manifests, kubectl validation, endpoint testing |
| Kerolos Zaka | CI/CD automation, ArgoCD manifest, GitOps sync loop validation, Argo Rollouts canary deployment |
| Kirollos Rasn | Dockerfile multi-stage build, Docker CI integration, Prometheus instrumentation, ServiceMonitor, Grafana dashboard |

---

*Part of CISC-814 Assignment 1 — see also the [application + CI repository](https://github.com/<org>/ml-sentiment-app).*
