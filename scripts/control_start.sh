#!/usr/bin/env bash
# ============================================================
# control_start.sh — entrypoint for the slurmctld control node
# Runs as root; slurmctld drops to SlurmUser=slurm internally.
# ============================================================
set -euo pipefail

MUNGED=/usr/sbin/munged
SLURMCTLD=/usr/sbin/slurmctld

echo "[control] Fixing munge directory permissions..."
mkdir -p /etc/munge /var/run/munge /var/log/munge
chown -R munge:munge /etc/munge /var/run/munge /var/log/munge
chmod 700 /etc/munge
chmod 400 /etc/munge/munge.key

echo "[control] Starting Munge authentication daemon..."
# munged must run as the munge user
su -s /bin/bash munge -c "$MUNGED --foreground" &
MUNGE_PID=$!
sleep 2

if ! kill -0 $MUNGE_PID 2>/dev/null; then
    echo "[control] ERROR: munged failed to start"
    exit 1
fi
echo "[control] Munge is running (pid $MUNGE_PID)"

echo "[control] Ensuring spool and log directories exist..."
mkdir -p /var/spool/slurm/ctld /var/log/slurm /var/run/slurm
chown -R slurm:slurm /var/spool/slurm /var/log/slurm /var/run/slurm

echo "[control] Fixing data directory permissions..."
# /data/input  — world-readable + executable so any user can read job scripts
# /data/output — sticky 1777 so any user (root, slurm, job user) can write
#                output files but cannot delete other users' files
mkdir -p "${INPUT_PATH}" "${OUTPUT_PATH}"
chmod 755  "${INPUT_PATH}"
chmod 1777 "${OUTPUT_PATH}"
# Fix ownership of any files already present (e.g. copied via kubectl cp
# which preserves the macOS host UID/GID)
chown -R root:root "${INPUT_PATH}"
chmod -R a+r "${INPUT_PATH}"
find "${INPUT_PATH}" -type f -name "*.sh" -exec chmod a+x {} \;

echo "[control] INPUT  path : ${INPUT_PATH}"
echo "[control] OUTPUT path : ${OUTPUT_PATH}"
ls -lh "${INPUT_PATH}"  2>/dev/null || echo "[control] INPUT dir is empty or not mounted"
ls -lh "${OUTPUT_PATH}" 2>/dev/null || echo "[control] OUTPUT dir is empty or not mounted"

echo "[control] Starting slurmctld (hostname: $(hostname))..."
# Run as root — slurmctld drops to SlurmUser=slurm after binding privileged ports
exec $SLURMCTLD -D -v -f /etc/slurm/slurm.conf
