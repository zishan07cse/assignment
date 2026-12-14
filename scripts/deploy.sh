#!/usr/bin/env bash
#
# deploy.sh - runs ON the EC2 host (installed by Terraform user_data, invoked by CI via SSM).
# Pulls the given image, replaces the running container, smoke-tests /health and
# automatically rolls back to the previously deployed image if the check fails.
#
# Usage: deploy.sh <full-image-reference>
# Exit:  0 deployed, 1 failed (and rolled back when a previous image existed)
set -euo pipefail

IMAGE=${1:?usage: deploy.sh <image>}

# Written by Terraform user_data: REGION, REGISTRY, LOG_GROUP, APP_ENV, APP_PORT, HOST_PORT, LOG_LEVEL
# shellcheck source=/dev/null
source /etc/app/deploy.env

STATE_DIR=/var/lib/app
STATE_FILE="$STATE_DIR/current_image"
NAME=app
mkdir -p "$STATE_DIR"

log() { printf '%s deploy: %s\n' "$(date -u +%FT%TZ)" "$*"; }

run_container() {
  local image=$1
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker run -d --name "$NAME" \
    --restart unless-stopped \
    -p "$HOST_PORT:$APP_PORT" \
    --read-only --cap-drop ALL --security-opt no-new-privileges \
    --memory 256m --cpus 0.5 \
    -e PORT="$APP_PORT" -e APP_ENV="$APP_ENV" -e LOG_LEVEL="$LOG_LEVEL" \
    --log-driver awslogs \
    --log-opt awslogs-region="$REGION" \
    --log-opt awslogs-group="$LOG_GROUP" \
    --log-opt tag="$NAME" \
    "$image" >/dev/null
}

smoke_test() {
  local i
  for i in $(seq 1 20); do
    if curl -fsS --max-time 3 "http://127.0.0.1:$HOST_PORT/health" >/dev/null 2>&1; then
      log "smoke test passed (attempt $i)"
      return 0
    fi
    sleep 3
  done
  log "smoke test FAILED after 20 attempts"
  return 1
}

PREVIOUS=""
[[ -f "$STATE_FILE" ]] && PREVIOUS=$(cat "$STATE_FILE")

log "logging in to $REGISTRY"
aws ecr get-login-password --region "$REGION" | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null

log "pulling $IMAGE"
docker pull "$IMAGE" >/dev/null

log "starting $IMAGE (previous: ${PREVIOUS:-none})"
run_container "$IMAGE"

if smoke_test; then
  echo "$IMAGE" > "$STATE_FILE"
  docker image prune -f >/dev/null 2>&1 || true
  log "deployed $IMAGE"
  exit 0
fi

docker logs --tail 30 "$NAME" 2>&1 || true
if [[ -n "$PREVIOUS" ]]; then
  log "ROLLING BACK to $PREVIOUS"
  run_container "$PREVIOUS"
  smoke_test || log "rollback target is also unhealthy - manual intervention required"
else
  log "no previous image to roll back to; stopping failed container"
  docker rm -f "$NAME" >/dev/null 2>&1 || true
fi
exit 1
