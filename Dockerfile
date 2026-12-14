# syntax=docker/dockerfile:1.7

# Both bases are pinned by tag AND digest (the digest is what is actually pulled;
# the tag is kept for humans/Dependabot). Refresh via Dependabot "docker" ecosystem.
ARG NODE_IMAGE=node:22.12.0-alpine3.21@sha256:51eff88af6dff26f59316b6e356188ffa2c422bd3c3b76f2556a2e7e89d080bd
ARG RUNTIME_IMAGE=gcr.io/distroless/nodejs22-debian12:nonroot@sha256:13593b7570658e8477de39e2f4a1dd25db2f836d68a0ba771251572d23bb4f8e

# ---- build stage: install production dependencies only -----------------------
FROM ${NODE_IMAGE} AS build
WORKDIR /app
COPY app/package.json app/package-lock.json ./
RUN --mount=type=cache,target=/root/.npm npm ci --omit=dev --no-audit --no-fund
COPY app/src ./src
COPY app/healthcheck.js ./

# ---- runtime stage: distroless, no shell, no package manager, non-root --------
FROM ${RUNTIME_IMAGE}
ARG APP_VERSION=1.0.0
ARG VCS_REF=unknown
ARG BUILD_DATE=unknown
LABEL org.opencontainers.image.title="devops-task" \
      org.opencontainers.image.description="Small observable web service for the DevOps assessment" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.source="https://github.com/zishan07cse/assignment" \
      org.opencontainers.image.licenses="MIT"

WORKDIR /app
COPY --from=build --chown=nonroot:nonroot /app /app

ENV NODE_ENV=production \
    PORT=8080 \
    LOG_LEVEL=info \
    APP_ENV=production \
    APP_VERSION=${APP_VERSION}

# distroless "nonroot" = uid/gid 65532; stated explicitly so scanners/k8s can verify.
USER 65532:65532
EXPOSE 8080

HEALTHCHECK --interval=15s --timeout=3s --start-period=5s --retries=3 \
  CMD ["/nodejs/bin/node", "/app/healthcheck.js"]

# Exec form: node is PID 1 and receives SIGTERM directly (handled in server.js).
ENTRYPOINT ["/nodejs/bin/node"]
CMD ["src/server.js"]
