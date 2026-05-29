#!/usr/bin/env bash
# ============================================================
# gen-munge-secret.sh
#
# Generates a munge.key and creates the Kubernetes Secret
# directly (bypasses the placeholder in munge-secret.yaml).
#
# Usage:
#   chmod +x k8s/gen-munge-secret.sh
#   ./k8s/gen-munge-secret.sh
#
# The secret is created in the 'slurm' namespace.
# Run this ONCE before applying the rest of the manifests.
# ============================================================
set -euo pipefail

NAMESPACE=slurm
SECRET_NAME=munge-key
KEY_FILE=$(mktemp)

echo "[gen-munge-secret] Generating 1024-byte munge key..."
dd if=/dev/urandom bs=1 count=1024 2>/dev/null > "$KEY_FILE"

echo "[gen-munge-secret] Creating namespace '${NAMESPACE}' if it doesn't exist..."
kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -

echo "[gen-munge-secret] Creating/updating Secret '${SECRET_NAME}'..."
kubectl create secret generic "$SECRET_NAME" \
  --namespace="$NAMESPACE" \
  --from-file=munge.key="$KEY_FILE" \
  --dry-run=client -o yaml | kubectl apply -f -

rm -f "$KEY_FILE"
echo "[gen-munge-secret] Done. Secret '${SECRET_NAME}' is ready in namespace '${NAMESPACE}'."
