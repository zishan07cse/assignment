# Submission Report – DevOps Engineer Assessment

This document maps **every requirement of the assessment brief** to where it is implemented in this
repository, explains how each part works, and states honestly what has been verified and what has not.
The main README holds the run instructions; this file is the detailed explanation and status record.

Repository: https://github.com/zishan07cse/assignment

---

## 1. Summary status

| Area | Written | Verified by execution |
|---|---|---|
| Step 1 – App & containerization | Yes | App, lint and unit tests run locally; Docker build **not yet run** |
| Step 2 – CI/CD | Yes | YAML syntax only; first real run happens on GitHub |
| Step 3 – Terraform | Yes | Not run (`validate`/`plan`/`apply` pending) |
| Step 4 – Kubernetes | Yes | YAML syntax only; kind demo script **not yet run** |
| Step 5 – Observability | Yes | Config/JSON syntax only; stack **not yet started** |
| Step 6 – Health script | Yes | `bash -n` and argument handling only; Linux run pending |
| Step 7 – Documentation | Yes | n/a |

**Not yet done (needs real tooling/accounts):** Docker image size measurement, dashboard screenshots,
rolling-update/rollback output, Terraform plan/apply evidence, GitHub Actions run evidence, EC2
deploy/rollback evidence, ShellCheck/Hadolint/Trivy results. Bonus items not built: Alertmanager,
Helm chart, OpenTelemetry/Tempo, Ansible, kube-prometheus-stack.

Executed and passing: ESLint; 9 unit tests (100 % line, ~95 % branch coverage); manual run of the
server (`/`, `/health`, `/metrics`, JSON logs, `healthcheck.js`); `bash -n` on every script; YAML and
JSON parsing of every config.

---

## 2. Requirement-by-requirement mapping

### Step 1 – Application & containerization

| Requirement | Where / how |
|---|---|
| `GET /` returns message/status/version | `app/src/app.js`; version from `APP_VERSION` or `package.json` |
| `GET /health` liveness/readiness | `app/src/app.js`; returns 200, switches to 503 once SIGTERM is received so traffic drains |
| `GET /metrics` Prometheus: request count, error count, latency histogram | `app/src/metrics.js`: `http_requests_total`, `http_errors_total`, `http_request_duration_seconds` (histogram) plus `app_info`, process memory |
| Config from env vars | `app/src/config.js`: `PORT`, `LOG_LEVEL`, `APP_ENV`, `APP_VERSION`, `SHUTDOWN_TIMEOUT_MS`, `ENABLE_FAULT_ENDPOINT` |
| JSON logs to stdout | `app/src/logger.js`; one JSON object per line |
| Graceful SIGTERM | `app/src/server.js`: flips health to 503, stops accepting connections, closes idle ones, force-exits after a timeout |
| Unit tests | `app/test/app.test.js` (9 tests: endpoints, metrics, 404 label collapsing, 405, logging, config, logger) |
| Multi-stage, minimal image | `Dockerfile`: Alpine build stage → `gcr.io/distroless/nodejs22-debian12:nonroot` runtime |
| Pinned base image | Both bases pinned by tag **and** sha256 digest |
| Non-root | `USER 65532:65532` |
| HEALTHCHECK, OCI labels, `.dockerignore` | In `Dockerfile` (HEALTHCHECK runs `healthcheck.js` because distroless has no curl/shell); `.dockerignore` excludes tests, infra, docs, secrets |
| Final image size in README | **Pending** – needs a Docker build; CI prints the size in the job summary |
| `docker-compose.yml` on 8080 with healthcheck, restart policy, limits | `docker-compose.yml` (also read-only FS, caps dropped, `no-new-privileges`) |

Design note: the app has **zero runtime dependencies** (own Prometheus text-format code). This keeps the
image small and removes the npm supply-chain surface. Route labels are restricted to known paths, with
everything else grouped as `unmatched`, to bound metric cardinality.

### Step 2 – CI/CD (GitHub Actions)

| Requirement | Where / how |
|---|---|
| PR: lint, tests, coverage | `.github/workflows/pr.yml` job `lint-test`; coverage table written to the job summary |
| PR: Hadolint + ShellCheck | job `lint-docker-shell` |
| PR: build + Trivy, fail on CRITICAL | job `build-scan` (`severity: CRITICAL`, `exit-code: 1`; HIGH reported only) |
| Main: multi-arch amd64+arm64 with layer cache | `main.yml` – buildx + QEMU, `cache-from/to: type=gha` |
| Tags: commit SHA + semantic version, not only `latest` | `MAJOR.MINOR` from `app/package.json` + run number (e.g. `1.0.42`) and `sha-<7 chars>`; ECR tags are immutable; `latest` is never used |
| Push to registry, OIDC for AWS | Amazon ECR via `aws-actions/configure-aws-credentials` with GitHub OIDC; no access keys |
| Deploy to EC2 via SSM/SSH, smoke test `/health`, auto rollback | `deploy.yml` (reusable) runs `scripts/deploy.sh` on the instance through SSM `send-command`; the script pulls, replaces the container, polls `/health`, and on failure restarts the previous image and exits non-zero so the workflow fails |
| No hardcoded secrets; document variables | None used. Required **repository variables**: `AWS_REGION`, `ECR_REPOSITORY`, `AWS_ROLE_TO_ASSUME`; GitHub Environments `staging` and `production` (required reviewers on production). Documented in README |
| Bonus: signing + SBOM | Cosign keyless signing by digest, BuildKit SBOM and provenance attestations |

Promotion model: staging deploys automatically, production deploys the **same image** after approval.

### Step 3 – Terraform

| Requirement | Where / how |
|---|---|
| EC2 in VPC, SG exposes only needed ports | `terraform/main.tf`: default VPC, SG allows only TCP 80 (CIDRs configurable), **no SSH** (SSM Session Manager) |
| Least-privilege instance profile, no static keys | Role with `AmazonSSMManagedInstanceCore`, ECR pull on the single repository, `logs:CreateLogStream/PutLogEvents` on the single log group; IMDSv2 required |
| User data installs Docker and runs the app | `terraform/user_data.sh.tftpl` installs Docker and the deploy helper; the first container is started by the first CI deploy (no registry credentials in user data) |
| Logs to CloudWatch with retention | Docker `awslogs` driver → `/devops-task/<env>/app`; `log_retention_days` variable |
| Remote state in S3 with locking | `terraform/versions.tf` S3 backend, `use_lockfile = true` (S3-native locking, Terraform ≥ 1.10); bucket created by `terraform/bootstrap` (versioned, encrypted, public access blocked) |
| Staging and production from the same code | `envs/staging.tfvars`, `envs/production.tfvars`, plus per-environment `*.backend.hcl` (separate state key) |
| Also provided | `terraform/bootstrap`: ECR repo (immutable tags, scan on push, lifecycle), GitHub OIDC provider, CI role restricted to this repo's `main` branch/environments with only ECR-push and tag-scoped `ssm:SendCommand` |
| Evidence of plan/apply | **Pending** (needs an AWS account) |

### Step 4 – Kubernetes

| Requirement | Where / how |
|---|---|
| Deployment ≥ 2 replicas, rolling update, probes on `/health` | `k8s/deployment.yaml`: 2 replicas, `maxUnavailable: 0`, `maxSurge: 1`, startup/readiness/liveness probes, `preStop` sleep for connection draining |
| CPU/memory requests and limits | `50m/64Mi` requests, `250m/128Mi` limits |
| Service + Ingress | `service.yaml`, `ingress.yaml` (nginx, host `devops-task.localtest.me`); port-forward alternative documented |
| ConfigMap + Secret without plaintext in git | `configmap.yaml`; Secret generated by kustomize `secretGenerator` from git-ignored `k8s/secret.env` (example file committed) |
| securityContext non-root, read-only root FS | `runAsNonRoot`, uid 65532, `readOnlyRootFilesystem`, caps dropped, seccomp `RuntimeDefault`; namespace enforces Pod Security `restricted` |
| HPA on CPU | `hpa.yaml` (`autoscaling/v2`, 70 %, 2–6 replicas) |
| Zero-downtime rolling update + `rollout undo` with output | `scripts/k8s-demo.sh` automates it with continuous traffic and saves output to `docs/evidence/k8s-rollout.txt`. **Output pending – script not yet run** |
| EKS production explanation | README section "How this changes on EKS in production" |

### Step 5 – Observability

| Requirement | Where / how |
|---|---|
| All six components | `docker-compose.monitoring.yml`: Prometheus, Grafana, Loki, Alloy, Node Exporter, cAdvisor (versions pinned) |
| Prometheus scrapes app, node-exporter, cAdvisor; explicit retention | `observability/prometheus/prometheus.yml`; `--storage.tsdb.retention.time=15d` and `.size=2GB` |
| Alloy collects all container logs via Docker discovery → Loki | `observability/alloy/config.alloy` (`discovery.docker` + `loki.source.docker`) |
| Parse JSON logs, low cardinality, explained | `level` is a label; `path`, `method`, `status` are structured metadata (filterable in LogQL, not indexed as labels). Labels limited to `container`, `compose_service`, `compose_project`, `level` |
| Loki retention | `observability/loki/loki-config.yaml`: `retention_period: 168h`, compactor retention enabled |
| Provisioned data sources and dashboards | `observability/grafana/provisioning/` + JSON in `observability/grafana/dashboards/` (generated by `scripts/gen-dashboards.js`) |
| ≥ 3 dashboards | **Application** (rate, errors, p50/p95/p99, status codes), **Host** (CPU, memory, disk, network, load, disk I/O), **Containers** (CPU, memory, **memory vs limit %**, network) |
| Loki logs panel beside metrics | Application dashboard has error-log and all-log panels in the same view; Containers dashboard has a log panel |
| ≥ 4 alert rules with reasoning | `observability/prometheus/alerts.yml`: `AppInstanceDown`, `HighErrorRate`, `HighLatencyP95`, `HostDiskUsageHigh`, `HostMemoryHigh`, `ContainerMemoryNearLimit`; thresholds and `for` durations justified in README |
| Grafana credentials from env | `GRAFANA_ADMIN_USER/PASSWORD` from `.env` (compose refuses to start if the password is unset) |
| Only Grafana exposed | Only `3000:3000` is published by the monitoring file; others are on the internal compose network |
| Pin versions; document mounts/privileges | Pinned; README table lists what Node Exporter, cAdvisor and Alloy mount and why |
| Screenshots + error-spike walkthrough | Walkthrough written in README. **Screenshots pending** (need the running stack) |

### Step 6 – `scripts/system_health.sh`

| Requirement | Implementation |
|---|---|
| CPU, memory, all filesystems, load, top 5 by memory | `/proc/stat` delta, `MemAvailable`, `df -P` (pseudo filesystems excluded), `/proc/loadavg` vs core count, `ps --sort=-%mem` |
| Timestamped append to `health_log.txt`, `--json` | Default log `./health_log.txt` (`--log` to change); JSON built without `jq` |
| Configurable thresholds, `[WARNING]` messages | `--cpu --mem --disk` (defaults 90/85/80) and `--crit-cpu --crit-mem --crit-disk` (98/95/95) |
| Exit codes 0/1/2 | 0 healthy, 1 warning, 2 critical (64 = usage error) |
| Log rotation | Size-based (`--max-size` KB, `--keep` N) |
| `set -euo pipefail`, ShellCheck-clean, `--help` | Implemented; ShellCheck run **pending** |
| Cron or systemd timer every 5 minutes | `systemd/system-health.service` + `.timer` (hardened) and `system-health.cron` |
| Bonus webhook | `HEALTH_WEBHOOK_URL` environment variable |

### Step 7 – README

All nine required items are present in `README.md`: prerequisites and run steps, test/script/Terraform/
Kubernetes instructions, Mermaid architecture diagram, design decisions, deployment and rollback
strategy, security considerations, cost estimate (about $35–40/month for staging + production),
improvements, and an AI-usage note.

---

## 3. Evaluation criteria – how the design addresses them

- **Containerization:** distroless, non-root, digest-pinned, no shell, healthcheck without extra tools, read-only FS.
- **CI/CD:** separate PR and main pipelines, security gates, caching, immutable tags, OIDC, staged promotion, host-side rollback.
- **IaC:** scoped IAM, reusable code for two environments, versioned encrypted state with locking.
- **Kubernetes:** correct probes, zero `maxUnavailable`, requests/limits, restricted security context, HPA.
- **Observability:** useful metrics, structured logs with low-cardinality labels, justified alerts, everything provisioned as code.
- **Scripting:** validation, exit codes, rotation, configurability, no external dependencies.
- **Git practices:** atomic commits with conventional messages (see `git log`). Work was committed directly to `main`; open a PR from a feature branch before submitting if you want to demonstrate the PR flow.
- **Documentation and judgment:** trade-offs recorded in the README Design Decisions section.

---

## 4. Known limitations and honest caveats

1. The authoring machine had only Node.js and Git. No Docker, Terraform, kubectl, kind, ShellCheck or
   AWS/GitHub access was available, so those parts are **unexecuted**. Expect to fix small issues on first run.
2. `system_health.sh` was only checked for syntax/argument handling; it requires Linux `/proc`.
3. Image size, screenshots, rollout output and all cloud evidence are placeholders to be filled in.
4. The deployed EC2 service serves plain HTTP on port 80 (no TLS) and uses a public IP; production would add an ALB with ACM, as noted in the README.
5. GitHub Actions are pinned to major versions, not commit SHAs.
6. The `/boom` fault endpoint is enabled only in the local compose demo.

## 5. Checklist before submitting

- [ ] `docker compose up --build` works; record image size in README
- [ ] Monitoring stack up; take screenshots of the three dashboards into `docs/screenshots/` and link them in README
- [ ] Run `scripts/k8s-demo.sh`; paste `docs/evidence/k8s-rollout.txt` into README
- [ ] `terraform fmt -check`, `validate`, `plan`; apply and destroy if an AWS account is available; save evidence in `docs/evidence/`
- [ ] Push to GitHub; confirm PR workflow is green (fix Hadolint/ShellCheck/Trivy findings)
- [ ] Set repository variables and Environments; capture a successful deploy run (or screenshots)
- [ ] Run `system_health.sh` on Linux; `shellcheck scripts/*.sh`
- [ ] Be ready to explain every file (see AI-usage note in the README)
