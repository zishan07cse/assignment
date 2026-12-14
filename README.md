# DevOps Task – build, ship, deploy and monitor a small web service

A Node.js service taken from source to a containerised, scanned, signed, deployed and observable
state: Docker + Compose, GitHub Actions (with security gates), Terraform on AWS (EC2 behind SSM),
Kubernetes (kind), a full Prometheus/Grafana/Loki/Alloy/Node Exporter/cAdvisor stack, and a Bash
health-check script.

> **Honesty note – what has and has not been executed.** The code, configs and docs were authored
> on a Windows machine that had Node.js and Git only (no Docker, Terraform, kind, kubectl or
> ShellCheck, and no AWS/GitHub access). What *was* run: ESLint, the unit tests (9 passing, 100 %
> line coverage), the server itself (`/`, `/health`, `/metrics`, JSON logs, `healthcheck.js`),
> `bash -n` on every script, and a YAML/JSON parse of every manifest/config. Everything else is
> written to be run by you and is listed in [Verification status](#verification-status-and-evidence-you-still-need-to-capture).

## Contents

1. [Repository layout](#repository-layout)
2. [Prerequisites](#prerequisites)
3. [Run locally (app + observability)](#run-locally-app--observability)
4. [Tests, lint and the health script](#tests-lint-and-the-health-script)
5. [CI/CD](#cicd-github-actions)
6. [Terraform / AWS](#terraform--aws)
7. [Kubernetes](#kubernetes-kind)
8. [Observability](#observability)
9. [Architecture](#architecture)
10. [Design decisions](#design-decisions)
11. [Deployment & rollback strategy](#deployment--rollback-strategy)
12. [Security considerations](#security-considerations)
13. [Cost estimate](#rough-monthly-aws-cost-estimate)
14. [What I would improve](#what-i-would-improve-with-more-time)
15. [AI usage](#use-of-ai-tools)
16. [Verification status](#verification-status-and-evidence-you-still-need-to-capture)

## Repository layout

```
app/                    Node.js service (src/, test/, healthcheck.js, eslint config)
Dockerfile              multi-stage, distroless, non-root, HEALTHCHECK, OCI labels
docker-compose.yml      app on :8080 (healthcheck, restart policy, resource limits)
docker-compose.monitoring.yml   Prometheus, Grafana, Loki, Alloy, Node Exporter, cAdvisor
observability/          prometheus/ loki/ alloy/ grafana/{provisioning,dashboards}
.github/workflows/      pr.yml, main.yml, deploy.yml (reusable)
terraform/              per-environment EC2 stack  +  bootstrap/ (state bucket, ECR, GitHub OIDC)
k8s/                    kustomize manifests + kind config
scripts/                system_health.sh, deploy.sh (host-side), k8s-demo.sh, gen-dashboards.js
systemd/                timer + service (and a cron alternative) for system_health.sh
```

## Prerequisites

| Task | Needs |
|---|---|
| App tests/lint | Node.js ≥ 22, npm |
| Compose stacks | Docker Engine/Desktop with Compose v2 |
| Kubernetes demo | `kind`, `kubectl` (≥ 1.30), Docker |
| Terraform | Terraform ≥ 1.10, AWS credentials (SSO/profile) with admin-ish rights for the one-off bootstrap |
| Health script | Linux with Bash ≥ 4, `procps`, `coreutils` (`curl` only for the optional webhook) |
| Linting (optional locally) | `hadolint`, `shellcheck` |

## Run locally (app + observability)

```bash
# 1. app only  ->  http://localhost:8080
docker compose up --build -d
curl localhost:8080/            # {"message":"Hello from DevOps Task!","status":"running","version":"1.0.0"}
curl localhost:8080/health
curl localhost:8080/metrics | head

# 2. app + full monitoring stack
cp .env.example .env            # then edit GRAFANA_ADMIN_PASSWORD (compose refuses to start without it)
docker compose -f docker-compose.yml -f docker-compose.monitoring.yml up --build -d
```

Open **Grafana at http://localhost:3000** (user/password from `.env`). Dashboards are in the
*DevOps Task* folder: **Application**, **Host (Node Exporter)**, **Containers (cAdvisor)**.
Generate traffic and a failure to see the dashboards move:

```bash
for i in $(seq 1 200); do curl -s localhost:8080/ >/dev/null; done
for i in $(seq 1 60);  do curl -s localhost:8080/boom >/dev/null; done   # injected 500s (demo flag only)
```

Only Grafana (and the app on :8080) publish host ports; Prometheus, Loki, Alloy, Node Exporter and
cAdvisor are reachable only on the compose network. To inspect Prometheus temporarily:
`docker compose exec prometheus wget -qO- localhost:9090/-/ready`.

Stop everything: `docker compose -f docker-compose.yml -f docker-compose.monitoring.yml down -v`.

> Docker Desktop (Windows/macOS) runs containers in a VM, so Node Exporter/cAdvisor describe that VM,
> not the physical laptop. On a Linux host they describe the host.

## Tests, lint and the health script

```bash
cd app
npm ci
npm run lint
npm test            # node:test + built-in coverage report
```

Latest local result: 9 tests passing; coverage 100 % lines / 95 % branches / 92 % functions.

```bash
scripts/system_health.sh --help
scripts/system_health.sh                       # text line, appended to ./health_log.txt
scripts/system_health.sh --json --cpu 80 --mem 80 --disk 70 --log /tmp/health.log
echo $?                                        # 0 healthy, 1 warning, 2 critical (64 = usage error)
HEALTH_WEBHOOK_URL=https://discord.com/api/webhooks/... scripts/system_health.sh   # bonus: alert on warn/crit
```

* Collects CPU (1 s `/proc/stat` delta), memory (`MemAvailable`), every real filesystem (`df`, pseudo-fs excluded), load average vs core count and the top 5 processes by memory.
* Warning thresholds `--cpu/--mem/--disk` (defaults 90/85/80) and critical thresholds `--crit-cpu/--crit-mem/--crit-disk` (98/95/95). `[WARNING]`/`[CRITICAL]` lines go to stderr.
* Rotation: when the log exceeds `--max-size` KB (default 1024) it is rotated to `.1 … .N` (`--keep`, default 5).
* `set -euo pipefail`, input validation, no `jq` dependency. **Run `shellcheck scripts/*.sh`** – it is enforced in CI but was not available where this was written.
* Schedule every 5 minutes: `systemd/system-health.{service,timer}` (preferred; hardened, writes to `/var/log/system_health/`) or `systemd/system-health.cron`.

```bash
sudo install -m0755 scripts/system_health.sh /usr/local/bin/
sudo cp systemd/system-health.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now system-health.timer
systemctl list-timers system-health.timer
```

## CI/CD (GitHub Actions)

| Workflow | Trigger | What it does |
|---|---|---|
| `pr.yml` | pull request → `main` | ESLint, unit tests + coverage table in the job summary; Hadolint + ShellCheck; build image, print its size, **Trivy fails the PR on any CRITICAL** (fixed-only), HIGH reported informationally |
| `main.yml` | push to `main` | semantic version → OIDC to AWS → build **linux/amd64 + linux/arm64** with GHA layer cache → push to **ECR** tagged `MAJOR.MINOR.<run_number>` and `sha-<7>` → SBOM + provenance attestations → **Cosign keyless signature** → deploy staging → deploy production (approval) |
| `deploy.yml` | reusable | assumes the AWS role via OIDC, runs `deploy.sh` on the instance through **SSM** (no SSH), waits, fails the job if the host reports failure |

**Secrets and variables** – there are *no* long-lived secrets. Configure in *Settings → Secrets and variables → Actions → Variables*:

| Variable | Example | Source |
|---|---|---|
| `AWS_REGION` | `us-east-1` | your choice |
| `ECR_REPOSITORY` | `devops-task` | `terraform/bootstrap` output |
| `AWS_ROLE_TO_ASSUME` | `arn:aws:iam::123456789012:role/devops-task-github-actions` | `terraform/bootstrap` output `github_actions_role_arn` |

Create GitHub **Environments** `staging` and `production`; add *required reviewers* to `production`
(that is the manual approval gate). The role trust policy only accepts tokens from this repository's
`main` branch or its environments. The only credential material is the short-lived OIDC token.

**Tagging** – `1.0.<run_number>` (MAJOR.MINOR from `app/package.json`, PATCH monotonically increasing) plus the
immutable `sha-<commit>`. ECR is configured with *immutable tags*; `latest` is never used or deployed.

**Rollback in the pipeline** – `/usr/local/bin/deploy.sh` (installed by Terraform user-data, source in
`scripts/deploy.sh`) records the last healthy image, starts the new container, polls
`http://127.0.0.1/health` for ~60 s, and on failure restarts the previous image and exits non-zero so
the workflow fails. Smoke test + rollback therefore live next to the thing being deployed and work even
if the runner loses connectivity mid-deploy.

Branch protection (recommended): require `pr.yml` jobs, block force-pushes, require 1 review.

## Terraform / AWS

```
terraform/bootstrap   one-off: S3 state bucket (versioned, encrypted, private), ECR repo (immutable tags,
                      scan-on-push, lifecycle), GitHub OIDC provider + least-privilege CI role. Local state.
terraform/            per-environment stack: SG, IAM role/instance profile, CloudWatch log group, EC2 (AL2023)
  envs/*.tfvars       staging / production variable sets
  envs/*.backend.hcl  per-environment remote-state location
```

```bash
# once per account
cd terraform/bootstrap
terraform init
terraform apply -var github_repository=zishan07cse/assignment
#   -> note outputs: state_bucket, ecr_repository_url, github_actions_role_arn

# per environment (edit <account-id> in envs/*.backend.hcl first)
cd ..
terraform init  -backend-config=envs/staging.backend.hcl
terraform plan  -var-file=envs/staging.tfvars
terraform apply -var-file=envs/staging.tfvars

# production uses its own state file: re-init with -reconfigure
terraform init -reconfigure -backend-config=envs/production.backend.hcl
terraform plan -var-file=envs/production.tfvars

# destroy after testing
terraform destroy -var-file=envs/staging.tfvars
```

* **EC2 in the default VPC**, IMDSv2 required, encrypted gp3 root volume.
* **Security group**: inbound only TCP 80 (CIDRs configurable); **no SSH** – shell access is SSM Session Manager.
* **IAM instance profile**: `AmazonSSMManagedInstanceCore` (so CI can run commands), ECR *pull* on the single repo, `logs:CreateLogStream/PutLogEvents` on the single log group. No access keys exist anywhere.
* **User data** installs Docker and the deploy helper; the first container is started by the first CI deploy (keeps registry credentials and image names out of user data).
* **Logs**: the container uses Docker's `awslogs` driver into `/devops-task/<env>/app`, retention 7 d (staging) / 30 d (production) via `log_retention_days`.
* **Remote state**: S3 backend with `use_lockfile = true` (S3-native locking, Terraform ≥ 1.10 – no DynamoDB table to manage) and a separate key per environment.
* One codebase, two environments through `-var-file` + `-backend-config`.

After the first `terraform apply`, push to `main` – the pipeline deploys, and `curl $(terraform output -raw app_url)/health` should answer.

## Kubernetes (kind)

Manifests (Kustomize) in `k8s/`: Namespace (Pod Security `restricted`), ConfigMap, Deployment, Service,
Ingress, HPA, and a `secretGenerator`.

* Deployment: 2 replicas, `RollingUpdate` with `maxUnavailable: 0, maxSurge: 1`, startup/readiness/liveness probes on `/health`, requests `50m/64Mi`, limits `250m/128Mi`, `runAsNonRoot` (uid 65532), `readOnlyRootFilesystem`, all capabilities dropped, no privilege escalation, `seccomp: RuntimeDefault`, no service-account token mounted, `preStop` sleep so endpoints deregister before SIGTERM.
* HPA (`autoscaling/v2`): CPU 70 % of the request, 2–6 replicas (needs metrics-server; the demo script installs it).
* **Secrets**: nothing sensitive is committed. `kustomization.yaml` generates the Secret from `k8s/secret.env`, which is git-ignored (`secret.env.example` documents the format). Changing a value changes the generated Secret's name hash and therefore rolls the pods. In production use External Secrets/Sealed Secrets instead (see EKS section).

One-shot demo (creates the kind cluster, installs ingress-nginx + metrics-server, deploys 1.0.0, performs
a rolling update to 1.0.1 **under continuous traffic**, then `kubectl rollout undo`, and saves the transcript to
`docs/evidence/k8s-rollout.txt`):

```bash
scripts/k8s-demo.sh
curl http://devops-task.localtest.me:8081/        # via ingress (localtest.me -> 127.0.0.1)
kubectl -n devops-task port-forward svc/devops-task 8082:80   # port-forward alternative
```

The commands the script runs, for reference:

```bash
kubectl -n devops-task set image deployment/devops-task app=devops-task:1.0.1
kubectl -n devops-task rollout status deployment/devops-task
kubectl -n devops-task rollout history deployment/devops-task
kubectl -n devops-task rollout undo deployment/devops-task
kubectl -n devops-task rollout status deployment/devops-task
```

Zero-downtime is shown by a `loadgen` pod that curls the Service every 100 ms for the whole update and
rollback; the script prints a histogram of HTTP status codes (expected: only `200`). **The output
has not been captured yet – run the script and paste `docs/evidence/k8s-rollout.txt` here.**

### How this changes on EKS in production

| Concern | Local (kind) | EKS |
|---|---|---|
| Ingress | ingress-nginx on a host port | AWS Load Balancer Controller → ALB (TLS via ACM, WAF), or ingress-nginx behind an NLB; external-dns for records |
| Secrets | kustomize `secretGenerator` from an ignored file | External Secrets Operator (or Secrets Store CSI) syncing AWS Secrets Manager/SSM; KMS envelope encryption of etcd |
| AWS access | none | **IRSA / EKS Pod Identity**: one IAM role per ServiceAccount, no node-wide permissions |
| Capacity | one node | managed node groups + **Karpenter** (or Cluster Autoscaler) so HPA scale-out can add nodes; PodDisruptionBudget + topology spread across AZs |
| Images | `kind load` | ECR with pull via node role; Kyverno/Cosign policy to admit only signed images |
| Observability | compose stack | `kube-prometheus-stack` + Alloy/Loki, or Amazon Managed Prometheus/Grafana |
| Network | open | NetworkPolicies (default deny), private subnets, VPC endpoints |
| Delivery | `kubectl set image` | GitOps (Argo CD/Flux) or Helm via the pipeline, progressive delivery with Argo Rollouts |

## Observability

```
app  ──/metrics──►┐
node-exporter ───►├─► Prometheus (15 d / 2 GB retention, rules) ─► Grafana ◄─ Loki (7 d retention) ◄─ Alloy ◄─ Docker socket (all container logs)
cAdvisor ────────►┘
```

* **Metrics** – Prometheus scrapes the app, Node Exporter, cAdvisor (and itself) every 15 s; retention is explicit: `--storage.tsdb.retention.time=15d` and `--storage.tsdb.retention.size=2GB`.
* **Logs** – Alloy discovers *all* containers through Docker service discovery and tails them into Loki; Loki retention is `168h` enforced by the compactor.
* **Parsing & label choices** – for the app's JSON lines Alloy extracts `level, path, method, status`.
  * `level` is a **label** (4 values) – the most common filter (`{compose_service="app", level="error"}`).
  * `path`, `method`, `status` are **structured metadata**, not labels: still filterable in LogQL (`| path="/boom"`) but they do not create new streams, which is what keeps Loki's index small. Labels are limited to `container`, `compose_service`, `compose_project`, `level`.
  * The app itself collapses unknown URLs into a single `route="unmatched"` metric label so scanners cannot explode Prometheus cardinality.
* **Grafana as code** – data sources and the dashboard provider are in `observability/grafana/provisioning/`; dashboards are JSON in `observability/grafana/dashboards/` (generated by `scripts/gen-dashboards.js`, editing in the UI is disabled). Credentials come from `GRAFANA_ADMIN_USER/PASSWORD` in `.env`.
* **Dashboards**: *Application* (request rate, error rate, p50/p95/p99, status codes **plus two Loki log panels in the same view**), *Host* (CPU, memory, disk, network, load, disk I/O), *Containers* (CPU, memory, **memory vs limit %**, network, logs).

### Alert rules (`observability/prometheus/alerts.yml`)

| Alert | Expression (short) | `for` | Why this threshold |
|---|---|---|---|
| `AppInstanceDown` | `up{job="app"} == 0` | 1 m | Four missed 15 s scrapes: a restart or deploy blip (a few seconds) will not page, a real outage will within ~1–2 min. |
| `HighErrorRate` | 5xx ratio > 5 % **and** > 0.1 req/s | 5 m | 5 % is well above normal noise for a simple API yet low enough to catch partial failure; the traffic floor stops one failed request at 3 a.m. from firing; 5 m rides out single bad scrapes/deploys. |
| `HighLatencyP95` | p95 > 500 ms | 10 m | Latency degrades gradually; a long window avoids flapping on transient GC/cold-start spikes. Warning, not page. |
| `HostDiskUsageHigh` | any real filesystem > 80 % | 10 m | 80 % leaves time to act (log rotation, resize) – disk fills slowly, so no urgency in the `for`. |
| `HostMemoryHigh` | memory used (non-available) > 90 % | 10 m | `MemAvailable` already discounts reclaimable cache, so 90 % genuinely means pressure. |
| `ContainerMemoryNearLimit` | working set / limit > 90 % | 5 m | Working-set (what the OOM killer sees) vs the configured limit; 5 m filters peaks yet leaves headroom before an OOM kill (the app's limit is only 128 MB). |

Alertmanager routing (Slack/Discord) is *not* included – alerts are visible in Prometheus/Grafana; it is the first item under "improve".

### Host access granted to the exporters (and why)

| Component | Mounts / privileges | Reason |
|---|---|---|
| Node Exporter | `/` → `/host` **read-only**, `--path.rootfs=/host`, `pid: host` | read the host's real filesystems/disks instead of the container's; PID namespace for accurate process stats. No `privileged`, no extra capabilities. |
| cAdvisor | `privileged: true`, `/dev/kmsg`, ro mounts of `/`, `/var/run`, `/sys`, `/var/lib/docker`, `/dev/disk` | reads cgroup accounting and Docker's metadata for per-container CPU/memory/network; `/dev/kmsg` for OOM events. cAdvisor genuinely needs this on Docker; it is the broadest privilege in the stack. |
| Alloy | `/var/run/docker.sock` **read-only** | Docker service discovery + log tailing. Read-only mount does not stop API writes through the socket, so treat Alloy as trusted; the production alternative is a Docker socket proxy or the `json-file` log path. |
| Prometheus, Loki, Grafana | named volumes only | no host access. |

All images are pinned to exact versions (`prometheus v3.0.1`, `grafana 11.4.0`, `loki 3.3.2`, `alloy v1.5.1`, `node-exporter v1.8.2`, `cadvisor v0.49.1`).

### Walkthrough: "An error spike appears on the Application dashboard. How do you find the cause?"

1. **Scope it (Application dashboard, metrics).** *Error rate (5xx %)* tells how bad; *Error rate by route* shows which route is failing; *Responses by status code* shows whether it is 500s or timeouts; *p95/p99* shows if latency rose first. Note the exact start time – drag-select it to zoom every panel.
2. **Correlate with a change.** The *App version* stat and `app_info` show whether a new version rolled out at that moment (`kubectl rollout history` / the SSM deploy log in Actions confirm). If yes, roll back first, investigate second.
3. **Read the logs in the same view.** The *App error logs* panel (Loki, `level="error"`) is bound to the same time range. Narrow with LogQL: `{compose_service="app", level="error"} | path="/boom"` or `| status="500"`; the message and `duration_ms` fields identify the failing code path.
4. **Rule out the platform.** *Containers* dashboard: is the app near its memory limit (OOM restarts) or CPU-throttled? *Host* dashboard: disk full, memory pressure, saturated network, high load?
5. **Dependencies/other containers.** In *Containers* → logs panel, remove the service filter to see neighbours (e.g. Alloy/Loki errors, a restart storm).
6. **Confirm the fix** – the error-rate stat returns below 1 %, the `HighErrorRate` alert resolves, and the error-log panel goes quiet.

## Architecture

```mermaid
flowchart LR
  dev[Developer] -->|PR| gh[GitHub]
  gh --> pr["PR checks: lint, unit tests + coverage,<br/>hadolint, shellcheck, build, Trivy (fail on CRITICAL)"]
  pr -->|merge to main| main["main workflow: buildx amd64+arm64<br/>tags: 1.0.N + sha-xxxxxxx, SBOM, Cosign"]
  main -->|OIDC, no static keys| ecr[(Amazon ECR)]
  main -->|OIDC| ssm[AWS SSM Run Command]
  ssm --> ec2["EC2 (staging / production)<br/>deploy.sh: pull → run → smoke /health → rollback on failure"]
  ecr -->|pull via instance role| ec2
  ec2 -->|awslogs driver| cwl[(CloudWatch Logs, retention)]
  tf[Terraform + S3 state/lock] -.provisions.-> ec2
  tf -.provisions.-> ecr

  subgraph k8s["Local Kubernetes (kind)"]
    ing[Ingress] --> svc[Service] --> pods["Deployment x2 + HPA<br/>probes /health"]
  end
  ecr -. image .-> pods

  subgraph obs["Observability (docker compose)"]
    app[app :8080 /metrics] --> prom[Prometheus]
    ne[Node Exporter] --> prom
    cad[cAdvisor] --> prom
    docker[(Docker socket)] --> alloy[Grafana Alloy] --> loki[Loki]
    prom --> graf[Grafana :3000]
    loki --> graf
    prom -->|rules| alerts[Alert rules]
  end
```

## Design decisions

* **Node.js with zero runtime dependencies.** Metrics, logging and routing are ~150 lines of standard library. Smaller image, nothing to patch in `npm audit`, and every line is explainable. Cost: I reimplemented the Prometheus text format (counters/histogram only); in a larger service I would use `prom-client`.
* **Distroless vs Alpine.** Final image is `gcr.io/distroless/nodejs22-debian12:nonroot`: no shell, package manager or busybox, so far fewer CVEs and no `curl | sh` post-exploitation tools; non-root by default; glibc (no musl surprises). Alpine is slightly smaller but ships a shell and apk. Cost: no `docker exec sh` (use `docker debug`/ephemeral containers) and HEALTHCHECK must be a Node script (`healthcheck.js`). The *build* stage is Alpine.
* **Image pinning**: both bases are pinned by tag **and** digest (digests resolved from the registries when this was written); Dependabot (docker ecosystem) is the intended way to move them.
* **Image size**: **not measured here (no Docker daemon).** The PR workflow prints the exact size in the job summary; expect on the order of 150 MB uncompressed (the distroless Node runtime dominates; the app layer is a few hundred kB). *Record the real number here after the first build:* `Image size: ___ MiB`.
* **EC2 vs ECS vs EKS.** For one small stateless service, EC2 + Docker is the cheapest and simplest thing that satisfies "Terraform + SSM deploy + rollback" (~$10–20/month, no control-plane fee). ECS/Fargate would remove host patching and give rolling deploys/circuit-breaker rollback natively and is my choice for production at modest scale; EKS ($73/month control plane + nodes) only pays off with many services or Kubernetes-specific needs. Kubernetes is demonstrated locally as asked.
* **Registry = ECR** with GitHub OIDC: IAM-native auth for both CI (push) and instances (pull), immutable tags, scan-on-push, and nothing to rotate.
* **SSM instead of SSH** for deployments: no inbound port 22, no keys to store, every command is IAM-authorised and audit-logged in CloudTrail.
* **Rollback logic on the host** (not in the runner) so it is atomic with the deploy and survives runner/network failures; the pipeline still goes red.
* **Tagging**: `MAJOR.MINOR.run_number` is human-readable and monotonic; `sha-<commit>` is traceable. Production deploys the exact version tag built for that commit (immutable in ECR); `latest` is never used. Staging → production promotion reuses the *same* image.
* **Secrets strategy**: CI has none (OIDC); instances have none (instance profile); Kubernetes Secret values live in an ignored file / external secret store; Grafana's password comes from `.env`.
* **S3-native state locking** instead of DynamoDB: one less resource and permission; requires Terraform ≥ 1.10.
* **Log labels**: see Observability – only low-cardinality labels; everything else is structured metadata or parsed at query time.
* **Alloy → Loki via the Docker socket** (rather than the Loki Docker log driver plugin) so it works for *every* container with no per-container config and no plugin install.
* **Two metrics for errors**: `http_errors_total` (explicitly required) and the `status` label on `http_requests_total`; the alert uses the former, dashboards use both.

## Deployment & rollback strategy

**Release path.** PR (lint, test, scan gates) → merge → image built once, signed, pushed with an immutable version tag → automatic deploy to **staging** → smoke test on the host → **manual approval** on the `production` GitHub Environment → same image deployed to production → smoke test. Each deploy is serialised (`concurrency`), never cancelled mid-flight.

**Rollback.**
1. *Automatic*: if `/health` is not green within ~60 s, `deploy.sh` restarts the previous image and exits non-zero (workflow fails, you are notified).
2. *Manual (EC2)*: re-run the deploy with an older tag – `aws ssm send-command … "/usr/local/bin/deploy.sh <account>.dkr.ecr.<region>.amazonaws.com/devops-task:1.0.<N-1>"` (tags are immutable, so what you roll back to is exactly what ran before) – or re-run the previous successful workflow run.
3. *Kubernetes*: `kubectl rollout undo deployment/devops-task` (history retained: `revisionHistoryLimit: 5`).
4. *Infrastructure*: Terraform state is versioned in S3; revert the commit and re-apply.

## Security considerations

* **Secrets** – none in git (`.env`, `k8s/secret.env`, tfstate are ignored); CI uses OIDC; EC2 uses an instance profile; documented required variables are non-secret identifiers.
* **Image scanning & supply chain** – Trivy gate (CRITICAL fails the PR), ECR scan-on-push, SBOM + provenance attestations, Cosign keyless signature, base images pinned by digest, Hadolint on the Dockerfile. Actions are pinned to major versions; pinning to full commit SHAs is on the improvement list.
* **Container hardening** – distroless, uid 65532, read-only root FS, all capabilities dropped, `no-new-privileges`, memory/CPU limits (compose, Docker run on EC2 and Kubernetes), Pod Security `restricted`.
* **IAM** – CI role: ECR push to one repo, `ssm:SendCommand` only on instances tagged `Role=app` and only with `AWS-RunShellScript`; trust restricted to this repo's `main`/environments. Instance role: SSM core, ECR pull on one repo, log writes on one log group. No static keys, IMDSv2 only.
* **Network exposure** – EC2 SG opens only port 80 (restrict CIDRs per environment); no SSH. Compose: only Grafana (3000) and the app publish ports; the rest sits on the internal network. Known gap: port 80 is plain HTTP – put an ALB/CloudFront with ACM TLS in front for real traffic.
* **Fault endpoint** – `/boom` exists only when `ENABLE_FAULT_ENDPOINT=true` (compose demo); it is off in the image, on EC2 and in Kubernetes.
* **Data at rest** – S3 state bucket encrypted, versioned, public access blocked; EBS encrypted.

## Rough monthly AWS cost estimate

us-east-1, on-demand, 730 h/month, rough list prices (check the AWS calculator):

| Item | Staging | Production |
|---|---|---|
| EC2 (`t3.micro` / `t3.small`) | ~$7.60 | ~$15.20 |
| EBS gp3 (8 / 16 GB) | ~$0.65 | ~$1.30 |
| Public IPv4 address | ~$3.65 | ~$3.65 |
| CloudWatch Logs (ingest ~1–2 GB + storage) | ~$0.50 | ~$1.00 |
| ECR storage (shared, ~1 GB) | ~$0.10 | – |
| S3 state, SSM, OIDC, IAM | ~$0 | ~$0 |
| Data transfer out (low traffic) | ~$1 | ~$2 |
| **Total** | **≈ $13** | **≈ $23** |

≈ **$35–40/month** for both; staging can be stopped out-of-hours. Free Tier (12 months) covers most of `t3.micro`. Adding an ALB (~$17–25), NAT gateway (~$33+) or managed monitoring would be the first significant increases; EKS would add $73/month for the control plane alone.

## What I would improve with more time

1. Alertmanager with Slack/Discord routing, plus runbook links in alert annotations.
2. Run `terraform validate/plan`, Checkov/tfsec in CI; module-ise the stack; ALB + ACM TLS; VPC endpoints so the instance needs no public IP; Auto Scaling Group / ECS Fargate for rolling, health-checked deploys.
3. Pin GitHub Actions by commit SHA, add Dependabot for Actions/npm/Docker, enforce branch protection through code.
4. Helm chart with staging/production values, Argo CD, PodDisruptionBudget, NetworkPolicies; `kube-prometheus-stack` on the cluster.
5. OpenTelemetry tracing → Tempo; `prom-client` and exemplars linking latency spikes to traces.
6. Ansible playbook for host hardening and deploying `system_health.sh`; ship its JSON into Loki.
7. Integration/smoke tests against the built container in PR CI (`docker compose up` + curl), and automatic Terraform plan comments on PRs.
8. Real dashboards-as-code reviews: Grafana alert rules instead of only Prometheus rules, SLO burn-rate alerts.

## Use of AI tools

This submission was drafted with the help of an AI coding assistant (Claude Code): it produced the first
version of the application, workflows, Terraform, manifests, observability config, health script and this
README from the assessment brief, and ran the parts that could run locally (lint, unit tests, a manual
run of the server, YAML/JSON/bash syntax checks). **Everything must be reviewed and understood by the
submitter before it is handed in** – in particular the IAM policies, the rollback logic in
`scripts/deploy.sh`, the Alloy pipeline and the alert thresholds – and anything you change should be
re-tested. Items that could not be executed are listed below rather than claimed as done.

## Verification status and evidence you still need to capture

| Item | Status |
|---|---|
| App endpoints, JSON logs, metrics, `healthcheck.js` | ✅ run locally (Node 26 on Windows) |
| ESLint, 9 unit tests + coverage | ✅ passing |
| YAML/JSON parse of every workflow, manifest and config; `bash -n` on all scripts | ✅ |
| `docker build`, image size, Compose stacks, dashboards rendering with data | ⬜ run it; **fill in the image size** and add screenshots |
| Hadolint / ShellCheck / Trivy | ⬜ will run in CI on the first PR (ShellCheck/Hadolint not available at authoring time – fix any findings) |
| `system_health.sh` on Linux | ⬜ only syntax/argument handling checked; run it on a Linux host |
| Terraform `fmt/validate/plan/apply`, destroy | ⬜ not run (no Terraform/AWS access). Run and save the plan/apply logs or screenshots under `docs/evidence/` |
| GitHub Actions runs, EC2 deploy + rollback evidence | ⬜ needs a GitHub repo + AWS; attach workflow logs/screenshots under `docs/evidence/` |
| kind demo (rolling update + `rollout undo`) | ⬜ run `scripts/k8s-demo.sh`; output goes to `docs/evidence/k8s-rollout.txt` |
| Dashboard screenshots (3) + error-spike walkthrough screenshots | ⬜ add under `docs/screenshots/` and link them here |
| Public GitHub repo link | ⬜ `git remote add origin … && git push -u origin main` (repo placeholders already set to zishan07cse/assignment) |
