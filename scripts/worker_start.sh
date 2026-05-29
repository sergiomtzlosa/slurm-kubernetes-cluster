#!/usr/bin/env bash
# ============================================================
# worker_start.sh — entrypoint for each slurmd worker node
# Runs as root; slurmd drops to SlurmUser=slurm internally.
# ============================================================
set -euo pipefail

MUNGED=/usr/sbin/munged
SLURMD=/usr/sbin/slurmd

echo "[worker:${HOSTNAME}] Setting up munge directories..."
mkdir -p /var/run/munge /var/log/munge
# /etc/munge is the shared volume — chown may fail if already correct, that's fine
chown munge:munge /var/run/munge /var/log/munge
chown -R munge:munge /etc/munge 2>/dev/null || true
chmod 700 /etc/munge 2>/dev/null || true
chmod 400 /etc/munge/munge.key 2>/dev/null || true

echo "[worker:${HOSTNAME}] Verifying munge key exists..."
if [ ! -f /etc/munge/munge.key ]; then
    echo "[worker:${HOSTNAME}] ERROR: /etc/munge/munge.key not found — is the munge-key volume mounted?"
    exit 1
fi

echo "[worker:${HOSTNAME}] Starting Munge authentication daemon..."
su -s /bin/bash munge -c "$MUNGED --foreground" &
MUNGE_PID=$!
sleep 2

if ! kill -0 $MUNGE_PID 2>/dev/null; then
    echo "[worker:${HOSTNAME}] ERROR: munged failed to start"
    exit 1
fi
echo "[worker:${HOSTNAME}] Munge is running (pid $MUNGE_PID)"

echo "[worker:${HOSTNAME}] Waiting for control node (port 6817)..."
# Supports both Docker Compose (hostname: control) and Kubernetes
# (StatefulSet pod: control-0.control-headless.<namespace>.svc.cluster.local).
# CONTROL_HOST can be overridden via an environment variable.
CONTROL_HOST="${CONTROL_HOST:-control-0.control-headless.slurm.svc.cluster.local}"
until nc -z "$CONTROL_HOST" 6817 2>/dev/null; do
    echo "[worker:${HOSTNAME}] ${CONTROL_HOST}:6817 not ready — retrying in 3s..."
    sleep 3
done
echo "[worker:${HOSTNAME}] Control node is up."

echo "[worker:${HOSTNAME}] Ensuring spool and log directories exist..."
mkdir -p /var/spool/slurm/d /var/log/slurm /var/run/slurm
chown -R slurm:slurm /var/spool/slurm /var/log/slurm /var/run/slurm

echo "[worker:${HOSTNAME}] Fixing data directory permissions..."
mkdir -p "${INPUT_PATH}" "${OUTPUT_PATH}"
chmod 755  "${INPUT_PATH}"
chmod 1777 "${OUTPUT_PATH}"
# Ensure all scripts in input are executable regardless of source UID
find "${INPUT_PATH}" -type f -name "*.sh" -exec chmod a+x {} \;

echo "[worker:${HOSTNAME}] INPUT  path : ${INPUT_PATH}"
echo "[worker:${HOSTNAME}] OUTPUT path : ${OUTPUT_PATH}"

echo "[worker:${HOSTNAME}] Starting slurmd (hostname: $(hostname))..."
exec $SLURMD -D -N "${HOSTNAME}" -f /etc/slurm/slurm.conf
