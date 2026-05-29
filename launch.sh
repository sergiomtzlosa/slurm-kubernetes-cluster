#!/usr/bin/env bash
# ==============================================================================
# launch.sh — Slurm Kubernetes cluster manager (minikube)
#
# Usage:
#   ./launch.sh <command> [options]
#
# Commands:
#   up        Build images and deploy the full cluster
#   down      Delete all cluster resources (keeps minikube running)
#   recreate  Delete everything then redeploy from scratch
#   status    Show current pod and node state
#   help      Show this help message
#
# Environment variables (all commands):
#   MINIKUBE_CPUS    CPUs to allocate to minikube   (default: 4)
#   MINIKUBE_MEMORY  Memory in MB for minikube       (default: 4096)
#   WORKERS          Number of worker pods           (default: 3)
#   SKIP_BUILD       Set to 1 to skip image builds   (default: unset)
# ==============================================================================
set -euo pipefail

# ── Colours ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
RESET='\033[0m'

# ── Helpers ───────────────────────────────────────────────────────────────────
info()    { echo -e "${CYAN}[INFO]${RESET}  $*"; }
success() { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
error()   { echo -e "${RED}[ERROR]${RESET} $*" >&2; }
die()     { error "$*"; exit 1; }

step() {
  echo ""
  echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
  echo -e "${BOLD}  $*${RESET}"
  echo -e "${BOLD}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
}

# ── Config ────────────────────────────────────────────────────────────────────
MINIKUBE_CPUS="${MINIKUBE_CPUS:-4}"
MINIKUBE_MEMORY="${MINIKUBE_MEMORY:-4096}"
WORKERS="${WORKERS:-3}"
NAMESPACE="slurm"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Banner ────────────────────────────────────────────────────────────────────
print_banner() {
  echo ""
  echo -e "${BOLD}${CYAN}"
  echo "  ███████╗██╗     ██╗   ██╗██████╗ ███╗   ███╗"
  echo "  ██╔════╝██║     ██║   ██║██╔══██╗████╗ ████║"
  echo "  ███████╗██║     ██║   ██║██████╔╝██╔████╔██║"
  echo "  ╚════██║██║     ██║   ██║██╔══██╗██║╚██╔╝██║"
  echo "  ███████║███████╗╚██████╔╝██║  ██║██║ ╚═╝ ██║"
  echo "  ╚══════╝╚══════╝ ╚═════╝ ╚═╝  ╚═╝╚═╝     ╚═╝"
  echo -e "${RESET}"
  echo -e "  ${BOLD}Kubernetes Cluster — minikube manager${RESET}"
  echo ""
}

# ── Help ──────────────────────────────────────────────────────────────────────
cmd_help() {
  print_banner
  echo -e "  ${BOLD}Usage:${RESET}  ./launch.sh <command> [options]"
  echo ""
  echo -e "  ${BOLD}Commands:${RESET}"
  echo -e "    ${GREEN}up${RESET}          Build images and deploy the full cluster"
  echo -e "    ${RED}down${RESET}        Delete all cluster resources (keeps minikube and PVCs)"
  echo -e "    ${RED}down --all${RESET}  Delete resources AND PVCs (destroys all job data)"
  echo -e "    ${YELLOW}recreate${RESET}    Tear everything down then redeploy from scratch"
  echo -e "    ${CYAN}status${RESET}      Show current pod, node, and job queue state"
  echo -e "    ${CYAN}help${RESET}        Show this help message"
  echo ""
  echo -e "  ${BOLD}Environment variables:${RESET}"
  echo -e "    MINIKUBE_CPUS    CPUs to allocate to minikube   ${CYAN}(default: 4)${RESET}"
  echo -e "    MINIKUBE_MEMORY  Memory in MB for minikube       ${CYAN}(default: 4096)${RESET}"
  echo -e "    WORKERS          Number of worker pods           ${CYAN}(default: 3)${RESET}"
  echo -e "    SKIP_BUILD       Set to 1 to skip image builds   ${CYAN}(default: unset)${RESET}"
  echo ""
  echo -e "  ${BOLD}Examples:${RESET}"
  echo "    ./launch.sh up"
  echo "    ./launch.sh up SKIP_BUILD=1"
  echo "    ./launch.sh down"
  echo "    ./launch.sh down --all"
  echo "    ./launch.sh recreate"
  echo "    ./launch.sh status"
  echo "    MINIKUBE_CPUS=6 MINIKUBE_MEMORY=8192 ./launch.sh up"
  echo ""
}

# ==============================================================================
# SHARED FUNCTIONS
# ==============================================================================

check_prerequisites() {
  step "Checking prerequisites"
  for tool in minikube kubectl docker; do
    if command -v "$tool" &>/dev/null; then
      success "$tool found ($(command -v "$tool"))"
    else
      die "$tool is not installed or not in PATH. Please install it and re-run."
    fi
  done
}

wait_for_api_server() {
  # Phase 1 — wait for the API server to accept connections
  info "Waiting for Kubernetes API server to accept connections..."
  local timeout=120
  local elapsed=0
  until kubectl cluster-info &>/dev/null; do
    if [[ "$elapsed" -ge "$timeout" ]]; then
      die "API server did not become ready within ${timeout}s. Run 'minikube status' to diagnose."
    fi
    echo -e "  ${YELLOW}API server not ready yet — retrying in 5s (${elapsed}s elapsed)...${RESET}"
    sleep 5
    elapsed=$((elapsed + 5))
  done
  success "API server is accepting connections"

  # Phase 2 — wait for the minikube node itself to be Ready.
  # This is a stronger signal: it means the kubelet, CNI, and core system
  # pods are up, so addon enablement won't race against a half-started cluster.
  info "Waiting for minikube node to be Ready..."
  kubectl wait node/minikube \
    --for=condition=Ready \
    --timeout=120s
  success "minikube node is Ready — safe to enable addons"
}

start_minikube() {
  step "Starting minikube"

  local mk_host mk_apiserver
  mk_host=$(minikube status --format='{{.Host}}' 2>/dev/null || echo "Nonexistent")
  mk_apiserver=$(minikube status --format='{{.APIServer}}' 2>/dev/null || echo "Nonexistent")

  if [[ "$mk_host" == "Running" && "$mk_apiserver" == "Running" ]]; then
    # Cluster is fully up — reuse it as-is
    success "minikube is already running — reusing existing cluster"
    wait_for_api_server
    return 0
  fi

  if [[ "$mk_host" != "Nonexistent" && "$mk_host" != "" ]]; then
    # A stale profile exists (Stopped, Paused, etc.).
    # Resuming a stopped minikube re-applies built-in addons (dashboard,
    # storage-provisioner) before the API server is ready, causing
    # "connection refused" errors. Delete and recreate for a clean start.
    warn "Found a stopped/stale minikube profile (Host=${mk_host}) — deleting it for a clean start..."
    minikube delete
    success "Stale profile deleted"
  fi

  info "Starting minikube with ${MINIKUBE_CPUS} CPUs and ${MINIKUBE_MEMORY}MB RAM..."
  # --wait=all  : block until the API server, node, and system pods are all
  #              healthy before returning. Prevents our addon step from racing
  #              against a half-started cluster.
  minikube start \
    --cpus="${MINIKUBE_CPUS}" \
    --memory="${MINIKUBE_MEMORY}" \
    --driver=docker \
    --wait=all
  success "minikube started"

  wait_for_api_server
}

enable_addon() {
  local addon="$1"
  local status
  status=$(minikube addons list -o json 2>/dev/null \
    | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('${addon}',{}).get('Status','disabled'))" \
    2>/dev/null || echo "unknown")

  if [[ "$status" == "enabled" ]]; then
    success "addon '${addon}' already enabled"
    return 0
  fi

  local attempt=1
  while [[ "$attempt" -le 3 ]]; do
    info "Enabling addon '${addon}' (attempt ${attempt}/3)..."
    if minikube addons enable "${addon}" 2>&1; then
      success "addon '${addon}' enabled"
      return 0
    fi
    warn "Attempt ${attempt} failed — waiting 10s before retry..."
    sleep 10
    attempt=$((attempt + 1))
  done
  die "Failed to enable addon '${addon}' after 3 attempts."
}

enable_addons() {
  step "Enabling minikube addons"
  # volumesnapshots must come before csi-hostpath-driver (it's a dependency)
  enable_addon "volumesnapshots"
  enable_addon "csi-hostpath-driver"

  # The csi-hostpath-driver addon creates a StorageClass named 'csi-hostpath-sc'
  # (not 'csi-hostpath' as older docs suggest). Patch pvcs.yaml to use that name.
  local pvcs_file="${SCRIPT_DIR}/k8s/pvcs.yaml"
  if grep -q 'storageClassName: csi-hostpath-sc' "$pvcs_file"; then
    success "pvcs.yaml already uses csi-hostpath-sc storage class"
  else
    info "Patching k8s/pvcs.yaml to use 'csi-hostpath-sc' storage class..."
    python3 - "$pvcs_file" <<'PYEOF'
import sys, re
path = sys.argv[1]
with open(path) as f:
    content = f.read()
# Replace any existing storageClassName line (commented or active) with the correct value
patched = re.sub(r'#?\s*storageClassName:.*', 'storageClassName: csi-hostpath-sc', content)
with open(path, 'w') as f:
    f.write(patched)
print(f"Patched {path}")
PYEOF
    success "pvcs.yaml patched"
  fi
}

patch_cpu_count() {
  step "Detecting minikube CPU count"
  local nproc
  nproc=$(minikube ssh -- nproc 2>/dev/null | tr -d '[:space:]')

  if [[ -z "$nproc" || ! "$nproc" =~ ^[0-9]+$ ]]; then
    warn "Could not detect CPU count from minikube — defaulting to 2"
    nproc=2
  fi
  info "minikube reports ${nproc} CPU(s)"

  local configmap_file="${SCRIPT_DIR}/k8s/configmap.yaml"
  local current_cpus
  current_cpus=$(grep -oP 'CPUs=\K[0-9]+' "$configmap_file" | head -1 || echo "0")

  if [[ "$current_cpus" == "$nproc" ]]; then
    success "slurm.conf already set to CPUs=${nproc}"
  else
    warn "slurm.conf has CPUs=${current_cpus}, minikube has ${nproc} — patching..."
    python3 - "$configmap_file" "$nproc" <<'PYEOF'
import sys, re
path, nproc = sys.argv[1], sys.argv[2]
with open(path) as f:
    content = f.read()
patched = re.sub(r'(CPUs=)\d+',            f'\\g<1>{nproc}', content)
patched = re.sub(r'(CoresPerSocket=)\d+',  f'\\g<1>{nproc}', patched)
with open(path, 'w') as f:
    f.write(patched)
print(f"Patched {path}: CPUs={nproc}, CoresPerSocket={nproc}")
PYEOF
    success "slurm.conf patched to CPUs=${nproc}"
  fi
}

build_images() {
  step "Building Docker images"

  info "Pointing shell at minikube's Docker daemon..."
  eval "$(minikube docker-env)"
  success "Docker now targets minikube (DOCKER_HOST=${DOCKER_HOST:-local})"

  if [[ "${SKIP_BUILD:-0}" == "1" ]]; then
    warn "SKIP_BUILD=1 — skipping image builds"
  else
    info "Building slurm-control:latest..."
    docker build --file "${SCRIPT_DIR}/control/Dockerfile" \
                 --tag  slurm-control:latest "${SCRIPT_DIR}"
    success "slurm-control:latest built"

    info "Building slurm-worker:latest..."
    docker build --file "${SCRIPT_DIR}/worker/Dockerfile" \
                 --tag  slurm-worker:latest "${SCRIPT_DIR}"
    success "slurm-worker:latest built"
  fi

  docker images --format '{{.Repository}}:{{.Tag}}' | grep -q 'slurm-control:latest' \
    || die "slurm-control:latest not found in minikube's Docker"
  docker images --format '{{.Repository}}:{{.Tag}}' | grep -q 'slurm-worker:latest' \
    || die "slurm-worker:latest not found in minikube's Docker"
  success "Both images are visible to minikube"
}

generate_munge_secret() {
  step "Generating munge authentication key"
  kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -

  local key_file
  key_file=$(mktemp)
  info "Generating 1024-byte random munge key..."
  dd if=/dev/urandom bs=1 count=1024 2>/dev/null > "$key_file"

  kubectl create secret generic munge-key \
    --namespace="$NAMESPACE" \
    --from-file=munge.key="$key_file" \
    --dry-run=client -o yaml | kubectl apply -f -

  rm -f "$key_file"
  success "munge-key Secret created in namespace '${NAMESPACE}'"
}

apply_manifests() {
  step "Applying Kubernetes manifests"
  info "Running: kubectl apply -k ${SCRIPT_DIR}/k8s/"
  kubectl apply -k "${SCRIPT_DIR}/k8s/"
  success "All manifests applied"
}

wait_for_pods() {
  step "Waiting for pods to be Ready"
  local expected=$((1 + WORKERS))
  local timeout=300
  local interval=10
  local elapsed=0

  info "Waiting for ${expected} pods to reach Running state (timeout: ${timeout}s)..."
  echo ""

  while true; do
    local ready_count
    ready_count=$(kubectl get pods -n "$NAMESPACE" --no-headers 2>/dev/null \
      | awk '$3=="Running" && $2 ~ /^[0-9]+\/[0-9]+$/ {
          split($2,a,"/"); if(a[1]==a[2]) count++
        } END { print count+0 }')

    kubectl get pods -n "$NAMESPACE" --no-headers 2>/dev/null \
      | awk '{printf "  %-20s %-8s %-12s %s\n", $1, $2, $3, $5}' || true

    if [[ "$ready_count" -ge "$expected" ]]; then
      echo ""
      success "All ${expected} pods are Running and Ready"
      return 0
    fi

    if [[ "$elapsed" -ge "$timeout" ]]; then
      echo ""
      error "Timed out after ${timeout}s waiting for pods."
      echo ""
      kubectl get pods -n "$NAMESPACE" 2>/dev/null || true
      echo ""
      echo "  Diagnose with:"
      echo "    kubectl describe pods -n ${NAMESPACE}"
      echo "    kubectl logs -n ${NAMESPACE} control-0"
      exit 1
    fi

    echo -e "  ${YELLOW}${ready_count}/${expected} ready — waiting ${interval}s (${elapsed}s elapsed)...${RESET}"
    sleep "$interval"
    elapsed=$((elapsed + interval))
    echo ""
  done
}

verify_cluster() {
  step "Verifying Slurm cluster"
  info "Waiting up to 60s for slurmctld to respond to sinfo..."
  local elapsed=0
  local ok=0
  while [[ "$elapsed" -lt 60 ]]; do
    if kubectl exec -n "$NAMESPACE" control-0 -- sinfo -h &>/dev/null; then
      ok=1; break
    fi
    sleep 5; elapsed=$((elapsed + 5))
  done

  echo ""
  if [[ "$ok" == "1" ]]; then
    echo -e "${BOLD}  sinfo output:${RESET}"
    kubectl exec -n "$NAMESPACE" control-0 -- sinfo 2>/dev/null \
      | awk '{print "  " $0}'
    echo ""
    success "Slurm cluster is healthy"
  else
    warn "sinfo did not respond within 60s — cluster may still be initialising"
    warn "Try: kubectl exec -n ${NAMESPACE} control-0 -- sinfo"
  fi
}

stage_example_job() {
  step "Staging example job"
  local src="${SCRIPT_DIR}/data/input/example_job.sh"
  if [[ ! -f "$src" ]]; then
    warn "example_job.sh not found at ${src} — skipping"
    return 0
  fi

  info "Copying example_job.sh into control-0:/data/input/..."
  kubectl cp "$src" "${NAMESPACE}/control-0:/data/input/example_job.sh"

  # kubectl cp preserves the macOS host UID/GID — fix ownership and permissions
  # so slurmd can read and execute the script regardless of which user runs it.
  kubectl exec -n "$NAMESPACE" control-0 -- bash -c \
    'chown root:root /data/input/example_job.sh && chmod 755 /data/input/example_job.sh'

  success "example_job.sh is ready at /data/input/example_job.sh"
}

print_next_steps() {
  echo ""
  echo -e "${BOLD}${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
  echo -e "${BOLD}${GREEN}  Cluster is up and ready!${RESET}"
  echo -e "${BOLD}${GREEN}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${RESET}"
  echo ""
  echo -e "  ${BOLD}Shell into the control node:${RESET}"
  echo "    kubectl exec -it -n slurm control-0 -- bash"
  echo ""
  echo -e "  ${BOLD}Submit the example job (already staged):${RESET}"
  echo "    kubectl exec -n slurm control-0 -- sbatch /data/input/example_job.sh"
  echo ""
  echo -e "  ${BOLD}Copy your own job script and submit:${RESET}"
  echo "    kubectl cp myjob.sh slurm/control-0:/data/input/myjob.sh"
  echo "    kubectl exec -n slurm control-0 -- sbatch /data/input/myjob.sh"
  echo ""
  echo -e "  ${BOLD}Read job output:${RESET}"
  echo "    kubectl exec -n slurm control-0 -- cat /data/output/hello-1.out"
  echo ""
  echo -e "  ${BOLD}Watch the job queue:${RESET}"
  echo "    kubectl exec -n slurm control-0 -- squeue"
  echo ""
  echo -e "  ${BOLD}Watch pod status:${RESET}"
  echo "    kubectl get pods -n slurm -w"
  echo ""
  echo -e "  ${BOLD}Tear down:${RESET}"
  echo "    ./launch.sh down          # keeps PVCs (job data safe)"
  echo "    ./launch.sh down --all    # removes PVCs too"
  echo ""
}

# ==============================================================================
# COMMANDS
# ==============================================================================

cmd_up() {
  print_banner
  echo -e "  minikube CPUs: ${MINIKUBE_CPUS}  |  memory: ${MINIKUBE_MEMORY}MB  |  workers: ${WORKERS}"
  echo ""

  check_prerequisites
  start_minikube
  enable_addons
  patch_cpu_count
  build_images
  generate_munge_secret
  apply_manifests
  wait_for_pods
  verify_cluster
  stage_example_job
  print_next_steps
}

cmd_down() {
  local delete_pvcs=0
  [[ "${1:-}" == "--all" ]] && delete_pvcs=1

  print_banner
  step "Tearing down Slurm cluster"

  if ! kubectl get namespace "$NAMESPACE" &>/dev/null; then
    warn "Namespace '${NAMESPACE}' does not exist — nothing to delete"
    return 0
  fi

  info "Deleting Kubernetes resources (namespace: ${NAMESPACE})..."
  kubectl delete -k "${SCRIPT_DIR}/k8s/" --ignore-not-found=true
  success "Manifests deleted"

  if [[ "$delete_pvcs" == "1" ]]; then
    info "Deleting PersistentVolumeClaims (all job data will be lost)..."
    kubectl delete pvc --all -n "$NAMESPACE" --ignore-not-found=true
    success "PVCs deleted"
    info "Deleting namespace '${NAMESPACE}'..."
    kubectl delete namespace "$NAMESPACE" --ignore-not-found=true
    success "Namespace deleted"
  else
    warn "PVCs kept — job data is preserved"
    warn "Run './launch.sh down --all' to also remove PVCs and all job data"
  fi

  echo ""
  success "Cluster torn down"
  echo ""
}

cmd_recreate() {
  print_banner
  echo -e "  minikube CPUs: ${MINIKUBE_CPUS}  |  memory: ${MINIKUBE_MEMORY}MB  |  workers: ${WORKERS}"
  echo ""

  step "Recreating cluster — tearing down first"

  if kubectl get namespace "$NAMESPACE" &>/dev/null; then
    info "Deleting existing resources and PVCs..."
    kubectl delete -k "${SCRIPT_DIR}/k8s/" --ignore-not-found=true
    kubectl delete pvc --all -n "$NAMESPACE" --ignore-not-found=true
    kubectl delete namespace "$NAMESPACE" --ignore-not-found=true

    # Wait for namespace to be fully gone before redeploying
    info "Waiting for namespace '${NAMESPACE}' to be fully removed..."
    local elapsed=0
    while kubectl get namespace "$NAMESPACE" &>/dev/null; do
      if [[ "$elapsed" -ge 60 ]]; then
        die "Namespace '${NAMESPACE}' did not terminate within 60s"
      fi
      echo -e "  ${YELLOW}Namespace still terminating — waiting 5s...${RESET}"
      sleep 5
      elapsed=$((elapsed + 5))
    done
    success "Namespace removed"
  else
    info "No existing deployment found — proceeding with fresh install"
  fi

  # Now deploy fresh
  check_prerequisites
  start_minikube
  enable_addons
  patch_cpu_count
  build_images
  generate_munge_secret
  apply_manifests
  wait_for_pods
  verify_cluster
  stage_example_job
  print_next_steps
}

cmd_status() {
  print_banner
  step "Cluster status"

  if ! kubectl get namespace "$NAMESPACE" &>/dev/null; then
    warn "Namespace '${NAMESPACE}' not found — cluster is not deployed"
    echo ""
    echo "  Deploy with:  ./launch.sh up"
    echo ""
    return 0
  fi

  echo -e "${BOLD}  Pods:${RESET}"
  kubectl get pods -n "$NAMESPACE" 2>/dev/null \
    | awk '{printf "  %s\n", $0}' || warn "Could not retrieve pods"

  echo ""
  echo -e "${BOLD}  PersistentVolumeClaims:${RESET}"
  kubectl get pvc -n "$NAMESPACE" 2>/dev/null \
    | awk '{printf "  %s\n", $0}' || warn "Could not retrieve PVCs"

  echo ""
  echo -e "${BOLD}  Slurm node state (sinfo):${RESET}"
  if kubectl exec -n "$NAMESPACE" control-0 -- sinfo 2>/dev/null \
      | awk '{printf "  %s\n", $0}'; then
    :
  else
    warn "Could not reach control-0 — cluster may still be starting"
  fi

  echo ""
  echo -e "${BOLD}  Job queue (squeue):${RESET}"
  if kubectl exec -n "$NAMESPACE" control-0 -- squeue 2>/dev/null \
      | awk '{printf "  %s\n", $0}'; then
    :
  else
    warn "Could not reach control-0 — cluster may still be starting"
  fi

  echo ""
}

# ==============================================================================
# ENTRYPOINT — parse command
# ==============================================================================

COMMAND="${1:-}"

case "$COMMAND" in
  up)       cmd_up ;;
  down)     cmd_down "${2:-}" ;;
  recreate) cmd_recreate ;;
  status)   cmd_status ;;
  help|--help|-h) cmd_help ;;
  "")
    # No argument — show help and exit with a non-zero code so it's clear
    # the user needs to provide a command
    cmd_help
    exit 1
    ;;
  *)
    print_banner
    error "Unknown command: '${COMMAND}'"
    echo ""
    echo "  Run './launch.sh help' to see available commands."
    echo ""
    exit 1
    ;;
esac
