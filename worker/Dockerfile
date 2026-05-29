# ============================================================
# SLURM WORKER NODE (slurmd)
# Base: Debian 12 slim — same base as control for consistency
# Works on both amd64 and arm64 (Apple Silicon)
# Role: Executes jobs dispatched by slurmctld
# One Dockerfile, 3 named containers in docker-compose
# ============================================================

FROM debian:12-slim

LABEL maintainer="cluster-admin"
LABEL role="slurm-worker-node"

ENV DEBIAN_FRONTEND=noninteractive

# ── System packages ──────────────────────────────────────────
# slurmd         : the Slurm worker daemon
# slurm-client   : CLI tools available inside jobs (srun, squeue, etc.)
# python3        : run Python job scripts
# openmpi-bin    : MPI support for parallel jobs
# tini / gosu    : init + privilege drop
RUN apt-get update && apt-get install -y --no-install-recommends \
    bash \
    curl \
    tini \
    gosu \
    munge \
    slurmd \
    slurm-client \
    python3 \
    python3-pip \
    openmpi-bin \
    libopenmpi-dev \
    coreutils \
    netcat-openbsd \
    openssl \
    procps \
 && rm -rf /var/lib/apt/lists/*

# ── Same Slurm user/group as control node ───────────────────
# Debian's slurmd package already creates the slurm user/group.
# Pin to the same UID/GID as the control node so shared volumes work.
RUN usermod -u 64030 slurm && groupmod -g 64030 slurm && \
    mkdir -p /home/slurm && chown slurm:slurm /home/slurm

# ── Directory layout ─────────────────────────────────────────
RUN mkdir -p \
    /etc/slurm \
    /var/spool/slurm/d \
    /var/log/slurm \
    /var/run/slurm \
    /data/input \
    /data/output \
 && chown -R slurm:slurm \
    /etc/slurm \
    /var/spool/slurm \
    /var/log/slurm \
    /var/run/slurm \
    /data

# ── Munge placeholder ────────────────────────────────────────
# The real key is injected at runtime via the munge-key volume.
# Debian's munge package pre-creates the munge user/dirs — just fix perms.
RUN mkdir -p /etc/munge /var/run/munge /var/log/munge \
 && chown -R munge:munge /etc/munge /var/run/munge /var/log/munge \
 && chmod 700 /etc/munge

# ── Copy config & entrypoint ─────────────────────────────────
COPY config/slurm.conf       /etc/slurm/slurm.conf
COPY config/cgroup.conf      /etc/slurm/cgroup.conf
COPY scripts/worker_start.sh /usr/local/bin/worker_start.sh
RUN chmod +x /usr/local/bin/worker_start.sh \
 && chown slurm:slurm /etc/slurm/slurm.conf /etc/slurm/cgroup.conf

# ── Environment variables ────────────────────────────────────
ENV SLURM_CONF=/etc/slurm/slurm.conf
ENV INPUT_PATH=/data/input
ENV OUTPUT_PATH=/data/output
ENV SLURM_LOG=/var/log/slurm

# ── Exposed ports ────────────────────────────────────────────
# 6818 : slurmd worker daemon
EXPOSE 6818

# ── Health check ─────────────────────────────────────────────
HEALTHCHECK --interval=20s --timeout=5s --start-period=40s --retries=3 \
    CMD pgrep slurmd > /dev/null || exit 1

ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["/usr/local/bin/worker_start.sh"]
