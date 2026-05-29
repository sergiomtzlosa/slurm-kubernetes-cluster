# ============================================================
# SLURM CONTROL NODE (slurmctld)
# Base: Debian 12 slim — ~80MB, has Slurm + Munge in apt repos
# Works on both amd64 and arm64 (Apple Silicon)
# Role: Job scheduler, resource manager, cluster brain
# ============================================================

FROM debian:12-slim

LABEL maintainer="cluster-admin"
LABEL role="slurm-control-node"

# Avoid interactive prompts during apt installs
ENV DEBIAN_FRONTEND=noninteractive

# ── System packages ──────────────────────────────────────────
# munge          : authentication daemon (required by Slurm for node trust)
# slurmctld      : the Slurm control daemon
# slurm-client   : CLI tools — sinfo, squeue, sbatch, srun, scancel, sacct
# gosu           : step-down from root to slurm user cleanly in entrypoint
# tini           : tiny init — reaps zombie processes inside containers
# netcat-openbsd : used in worker healthcheck (nc -z)
RUN apt-get update && apt-get install -y --no-install-recommends \
    bash \
    curl \
    tini \
    gosu \
    munge \
    slurmctld \
    slurm-client \
    netcat-openbsd \
    openssl \
    procps \
 && rm -rf /var/lib/apt/lists/*

# ── Shared Slurm user/group ──────────────────────────────────
# Debian's slurmctld package already creates the slurm user/group.
# We just pin them to a known UID/GID (64030 is Debian's default)
# so all nodes agree — no groupadd/useradd needed.
RUN usermod -u 64030 slurm && groupmod -g 64030 slurm && \
    mkdir -p /home/slurm && chown slurm:slurm /home/slurm

# ── Directory layout ─────────────────────────────────────────
# /etc/slurm        : config files (slurm.conf)
# /var/spool/slurm  : Slurm state / job spool (persisted via volume)
# /var/log/slurm    : daemon logs
# /data/input       : INPUT  — job scripts / datasets fed into the cluster
# /data/output      : OUTPUT — results written back by jobs
RUN mkdir -p \
    /etc/slurm \
    /var/spool/slurm/ctld \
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

# ── Munge setup ──────────────────────────────────────────────
# Generate a key at build time; in production override via volume.
# Workers receive this key through the munge-key named volume.
# Debian's munge package pre-creates the munge user/dirs — just fix perms.
RUN mkdir -p /etc/munge /var/run/munge /var/log/munge \
 && dd if=/dev/urandom bs=1 count=1024 2>/dev/null > /etc/munge/munge.key \
 && chown -R munge:munge /etc/munge /var/run/munge /var/log/munge \
 && chmod 700 /etc/munge \
 && chmod 400 /etc/munge/munge.key

# ── Copy config & entrypoint ─────────────────────────────────
COPY config/slurm.conf        /etc/slurm/slurm.conf
COPY config/cgroup.conf       /etc/slurm/cgroup.conf
COPY scripts/control_start.sh /usr/local/bin/control_start.sh
RUN chmod +x /usr/local/bin/control_start.sh \
 && chown slurm:slurm /etc/slurm/slurm.conf /etc/slurm/cgroup.conf

# ── Environment variables ────────────────────────────────────
ENV SLURM_CONF=/etc/slurm/slurm.conf
ENV INPUT_PATH=/data/input
ENV OUTPUT_PATH=/data/output
ENV SLURM_LOG=/var/log/slurm

# ── Exposed ports ────────────────────────────────────────────
# 6817 : slurmctld  (control daemon)
EXPOSE 6817

# ── Health check ─────────────────────────────────────────────
HEALTHCHECK --interval=20s --timeout=5s --start-period=40s --retries=5 \
    CMD sinfo -h 2>/dev/null || exit 1

# ── Entrypoint ───────────────────────────────────────────────
# tini as PID 1 ensures clean signal handling and zombie reaping
ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["/usr/local/bin/control_start.sh"]
