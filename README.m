# Jidoka-Based Self-Healing Container Platform

[![CI](https://github.com/surbhisinha2000/jidoka-self-healing-platform-SRE-PROJECT/actions/workflows/ci.yml/badge.svg)](https://github.com/surbhisinha2000/jidoka-self-healing-platform-SRE-PROJECT/actions/workflows/ci.yml)

A self-healing Kubernetes platform built on **k3s, Docker, Helm, Ansible, Prometheus, Alertmanager, Grafana and Jenkins**.
Prometheus detects known failure modes, Alertmanager routes them to a **Python remediator**, and the remediator
applies a bounded fix automatically. When the same fault keeps coming back, it **stops and calls a human**.

> **Jidoka** (自働化) is the Toyota Production System principle of *"automation with a human touch"*: a machine
> detects an abnormality, fixes what it safely can, and **stops the line** instead of repeating a failing fix.
> This project applies that principle to container operations.

---

## Architecture

```mermaid
flowchart LR
    subgraph k3s["k3s cluster"]
        APP["jidoka-app<br/>3 replicas<br/>/health /ready /metrics /chaos"]
        LG["loadgen"] -->|traffic| APP
        KSM["kube-state-metrics"]
        PROM["Prometheus<br/>10s scrape / eval<br/>Jidoka rules"]
        AM["Alertmanager"]
        REM["Remediator (Python)<br/>guard: cooldown + stop-the-line"]
        GRAF["Grafana dashboard"]
        APP -->|metrics| PROM
        KSM -->|pod / node state| PROM
        PROM -->|alerts with remediation label| AM
        AM -->|webhook| REM
        REM -->|delete pod / restart / scale / patch memory| APP
        REM -->|metrics| PROM
        PROM --> GRAF
    end
    REM -->|escalation| HUMAN["Human on call<br/>(Slack webhook)"]
    JENKINS["Jenkins<br/>test - scan - deploy - rollback"] -->|helm upgrade --atomic| k3s
    ANSIBLE["Ansible<br/>bare VM to platform"] -->|provisions| k3s
```

### Failure modes and how they are handled

| # | Failure | Detected by (PrometheusRule) | Automatic action | Why this fix |
|---|---------|------------------------------|------------------|--------------|
| 1 | Pod deleted / evicted | Deployment controller | Kubernetes ReplicaSet (baseline) | Built-in reconciliation |
| 2 | Crash loop | `JidokaPodCrashLooping` | `delete_pod` | Fresh pod resets the CrashLoopBackOff timer |
| 3 | Out of memory | `JidokaContainerOOMKilled` | `increase_memory` (+50%, capped at 512Mi) | Corrects an under-provisioned limit |
| 4 | Stuck, not ready (liveness OK) | `JidokaPodNotReady` | `delete_pod` | Kubernetes never restarts a pod that only fails readiness |
| 5 | Error-rate spike (>5% 5xx) | `JidokaHighErrorRate` | `rollout_restart` | Replaces every pod with zero downtime |
| 6 | Node cordoned / NotReady, pods Pending | `JidokaNodeUnschedulable`, `JidokaPodPending`, `JidokaNodeNotReady` | **escalate** (no auto-fix) | Node-level decisions belong to a human |
| + | High p95 latency | `JidokaHighLatency` | `scale_up` (+1, max 6) | More capacity |

### Safety guard (the "human touch")

Every automated fix goes through `remediator/policy.py`:

* **Cooldown:** at most one fix per target every 60s, which prevents restart storms from flapping alerts.
* **Stop the line:** after 3 fixes on the same target within 10 minutes, automation for that target halts and
  the remediator escalates. A human resumes it with `POST /release`.
* **Blast radius:** only namespaces in `ALLOWED_NAMESPACES` are touched. RBAC grants only the verbs the actions need.
* **Dry-run mode** (`config.dryRun=true`) logs what would happen without changing anything.

---

## Repository layout

```
.
├── app/                    # Demo Flask service: probes, Prometheus metrics, chaos endpoints
├── remediator/             # Alertmanager webhook - actions.py, policy.py (guard), server.py
├── helm/
│   ├── jidoka-app/         # Deployment, Service, PDB, ServiceMonitor, PrometheusRule, loadgen
│   └── remediator/         # Deployment, RBAC, ServiceMonitor, Grafana dashboard ConfigMap
├── monitoring/             # kube-prometheus-stack values (Alertmanager -> remediator route)
├── ansible/                # Roles: common, docker, registry, k3s, helm, monitoring, platform
├── chaos/chaos_runner.py   # Injects the 6 failures, measures MTTR, writes a report
├── Jenkinsfile             # Lint, test, build, Trivy + Bandit scan, deploy, smoke test, rollback
├── .github/workflows/ci.yml
└── Makefile
```

---

## Quick start

### 1. Provision everything with Ansible (about 10 minutes)

Target: one Ubuntu 22.04/24.04 VM with 2 vCPU and 4 GB RAM.

```bash
# edit ansible/inventory/hosts.ini with your VM's IP and user
export GRAFANA_ADMIN_PASSWORD='choose-a-strong-one'
make provision
```

The playbook installs Docker, a local registry, k3s, Helm and kube-prometheus-stack. It then builds both images
and deploys the remediator and the demo app. `profile_tasks` prints the time each task took.

To provision the machine you are on: `cd ansible && ansible-playbook site.yml -i "localhost," -c local`

### 2. Open Grafana

`http://<vm-ip>:30300` → user `admin`, password from `GRAFANA_ADMIN_PASSWORD` → dashboard **Jidoka Self-Healing Platform**.

### 3. Break things

```bash
python3 chaos/chaos_runner.py                    # all 6 scenarios (~15 min)
python3 chaos/chaos_runner.py -s readiness errors
```

Watch the remediator decide in real time:

```bash
kubectl -n jidoka-system logs deploy/remediator -f
```

---

## Local development

```bash
make venv lint test      # flake8, bandit, pytest (app + remediator)
make helm-lint
make build push TAG=dev
make deploy TAG=dev      # against the current kube context
```

Remediator endpoints:

| Endpoint | Purpose |
|----------|---------|
| `POST /alerts` | Alertmanager webhook |
| `GET /status` | Targets where the line is stopped |
| `POST /release` `{"key": "..."}` | Human resumes automation for a target |
| `GET /metrics` | `jidoka_remediations_total`, `jidoka_remediation_duration_seconds`, `jidoka_escalations_total`, `jidoka_line_stopped` |

---

## CI/CD (Jenkins)

`Jenkinsfile` stages:

1. **Version**: image tag = `<build>-<git sha>`
2. **Lint & Unit Test**: flake8, pytest (JUnit reports), `helm lint`
3. **Build Images**
4. **Security Scan** (parallel): Trivy image scan (fails on fixable HIGH/CRITICAL), Trivy IaC scan of charts and Dockerfiles, Bandit SAST
5. **Push** to the registry
6. **Deploy**: `helm upgrade --atomic` (Helm rolls back automatically if the release never becomes ready)
7. **Smoke Test**: rollout status, then an in-cluster curl that checks the new version is serving
8. **Chaos Suite** (optional `RUN_CHAOS` parameter)
9. **post/failure**: `helm rollback` to the recorded previous revisions if anything fails after the deploy started

Jenkins needs a *Secret file* credential with the ID `k3s-kubeconfig`, plus `docker`, `helm`, `kubectl`, `trivy` and `python3` on the agent.

GitHub Actions (`.github/workflows/ci.yml`) runs lint, tests, Helm lint and template rendering, and image builds on every push.

---

## Results

Run `make chaos`. The runner writes `chaos/results/results-<timestamp>.md` with this table. Paste your own numbers here:

| Scenario | Expected handling | Recovered | MTTR (s) |
|---|---|---|---|
| pod-delete | ReplicaSet | | |
| crash-loop | delete_pod | | |
| oom | increase_memory | | |
| readiness | delete_pod | | |
| errors | rollout_restart | | |
| node-cordon | escalate to human | no (by design) | – |

**How MTTR is measured:** from the moment the fault is confirmed until the Deployment is fully available
*and* 30 requests through the Service all return HTTP 200.

**Detection budget:** 10s scrape + 10s rule evaluation + the rule's `for:` + 5s Alertmanager `group_wait`.
That is why scrape and evaluation intervals are tuned down from the 30s/1m defaults.

---

## Design notes and limitations

* The guard state is in memory, so the remediator runs as a single replica. Production would keep the state in
  a ConfigMap, Redis or a Lease and run with leader election.
* `increase_memory` patches the live Deployment, so the next `helm upgrade` resets it. That is deliberate, because the
  change should be reviewed and committed to `values.yaml`. Repeated OOMs hit the 512Mi cap and escalate.
* Chaos endpoints are enabled by the chart for test clusters only (`chaos.enabled`).
* Node failures are never auto-remediated. Cordoning, draining and replacing nodes have a large blast radius.

## Tech stack

k3s · Docker · Helm 3 · Ansible · Prometheus · Alertmanager · Grafana · kube-state-metrics · Python 3.12 (Flask, kubernetes-client, prometheus-client) · Jenkins · Trivy · Bandit · GitHub Actions
