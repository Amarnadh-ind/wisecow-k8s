# syntax=docker/dockerfile:1.7
#
# Wisecow container image.
# - Small Debian base (cowsay needs perl, so distroless/alpine-musl are not a fit)
# - Runs as an unprivileged, fixed UID (works with runAsNonRoot + PSA "restricted")
# - tini is PID 1: forwards SIGTERM to the whole process group (-g), so pods
#   stop in ~2s instead of waiting 30s for SIGKILL
# - Root filesystem can be read-only; the app only writes its FIFO to $TMPDIR

ARG DEBIAN_TAG=trixie-slim
FROM debian:${DEBIAN_TAG}

LABEL org.opencontainers.image.title="wisecow" \
      org.opencontainers.image.description="Cow wisdom web server: fortune | cowsay over netcat" \
      org.opencontainers.image.licenses="Apache-2.0"

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# hadolint ignore=DL3008
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      cowsay \
      fortune-mod \
      fortunes-min \
      netcat-openbsd \
      tini \
 && rm -rf /var/lib/apt/lists/* \
 && groupadd --system --gid 10001 wisecow \
 && useradd --system --no-log-init --uid 10001 --gid wisecow \
      --home-dir /nonexistent --no-create-home --shell /usr/sbin/nologin wisecow

WORKDIR /app
COPY --chown=root:root --chmod=0755 wisecow.sh /app/wisecow.sh

# fortune and cowsay live in /usr/games on Debian.
ENV PATH="/usr/games:${PATH}" \
    LANG=C.UTF-8 \
    SRVPORT=4499 \
    TMPDIR=/tmp

USER 10001:10001
EXPOSE 4499

# Used by `docker run`; Kubernetes uses its own probes (see k8s/base/deployment.yaml).
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
  CMD ["/bin/bash", "-c", "nc -z 127.0.0.1 \"${SRVPORT}\""]

ENTRYPOINT ["/usr/bin/tini", "-g", "--"]
CMD ["/app/wisecow.sh"]
