#!/usr/bin/env bash
#
# k8s-demo.sh - end-to-end local Kubernetes demo on kind:
#   cluster -> ingress-nginx + metrics-server -> deploy v1.0.0 -> zero-downtime update to
#   v1.0.1 (with continuous traffic) -> kubectl rollout undo. Output is saved to
#   docs/evidence/k8s-rollout.txt so it can be pasted into the README.
#
# Requires: docker, kind, kubectl. Run from the repository root.
set -euo pipefail

CLUSTER=devops-task
NS=devops-task
EVIDENCE=docs/evidence/k8s-rollout.txt
INGRESS_URL=https://raw.githubusercontent.com/kubernetes/ingress-nginx/controller-v1.12.0/deploy/static/provider/kind/deploy.yaml
METRICS_URL=https://github.com/kubernetes-sigs/metrics-server/releases/download/v0.7.2/components.yaml

for bin in docker kind kubectl; do
  command -v "$bin" >/dev/null || { echo "missing dependency: $bin" >&2; exit 1; }
done
mkdir -p "$(dirname "$EVIDENCE")"
: > "$EVIDENCE"
say() { printf '\n$ %s\n' "$*" | tee -a "$EVIDENCE"; }
run() { say "$*"; "$@" 2>&1 | tee -a "$EVIDENCE"; }

if ! kind get clusters | grep -qx "$CLUSTER"; then
  run kind create cluster --name "$CLUSTER" --config k8s/kind-config.yaml
  kubectl apply -f "$INGRESS_URL" >/dev/null
  kubectl apply -f "$METRICS_URL" >/dev/null
  # kind kubelets use self-signed certs
  kubectl -n kube-system patch deployment metrics-server --type=json \
    -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]' >/dev/null
  kubectl -n ingress-nginx wait --for=condition=ready pod -l app.kubernetes.io/component=controller --timeout=180s >/dev/null
fi

# Secret values are generated locally and never committed (k8s/secret.env is git-ignored).
if [[ ! -f k8s/secret.env ]]; then
  echo "EXAMPLE_API_TOKEN=$(head -c 24 /dev/urandom | base64 | tr -d '/+=\n')" > k8s/secret.env
fi

build_and_load() { # $1 = version
  docker build -q --build-arg "APP_VERSION=$1" -t "devops-task:$1" . >/dev/null
  kind load docker-image "devops-task:$1" --name "$CLUSTER" >/dev/null
}

build_and_load 1.0.0
build_and_load 1.0.1

(cd k8s && kubectl kustomize . | kubectl apply -f - >/dev/null)
run kubectl -n "$NS" rollout status deployment/devops-task --timeout=120s
run kubectl -n "$NS" get deploy,pods,svc,ingress,hpa

# Continuous traffic from inside the cluster; any non-200 is counted as downtime.
kubectl -n "$NS" delete pod loadgen --ignore-not-found >/dev/null
kubectl -n "$NS" run loadgen --image=curlimages/curl:8.11.1 --restart=Never --command -- \
  sh -c 'while true; do curl -s -o /dev/null -w "%{http_code}\n" --max-time 2 http://devops-task/ || echo 000; sleep 0.1; done' >/dev/null
kubectl -n "$NS" wait --for=condition=ready pod/loadgen --timeout=60s >/dev/null
sleep 3

say "kubectl -n $NS set image deployment/devops-task app=devops-task:1.0.1   # rolling update"
kubectl -n "$NS" set image deployment/devops-task app=devops-task:1.0.1
run kubectl -n "$NS" rollout status deployment/devops-task --timeout=180s
run kubectl -n "$NS" rollout history deployment/devops-task

run kubectl -n "$NS" rollout undo deployment/devops-task
run kubectl -n "$NS" rollout status deployment/devops-task --timeout=180s
run kubectl -n "$NS" get pods -o wide

say "traffic summary during update + rollback (HTTP status : count)"
kubectl -n "$NS" logs loadgen | sort | uniq -c | tee -a "$EVIDENCE"
kubectl -n "$NS" delete pod loadgen --wait=false >/dev/null
echo; echo "Evidence written to $EVIDENCE"
