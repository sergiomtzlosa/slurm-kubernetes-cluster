# Slurm Kubernetes Cluster

A self-contained HPC cluster running on Kubernetes, designed for local development with **minikube**.

- **1 control node** — `slurmctld` (job scheduler + resource manager), pod `control-0`
- **3 worker nodes** — `slurmd` (job executors), pods `worker-0`, `worker-1`, `worker-2`
- **Base OS** — Debian 12 slim — works on `amd64` and `arm64` (Apple Silicon)
- **Slurm version** — 22.05.x
- **Auth** — Munge (shared key distributed via Kubernetes Secret)

For a file-by-file explanation of every resource in this project, see [FILE_REFERENCE.md](./FILE_REFERENCE.md).

---

## Table of Contents

1. [Project structure](#1-project-structure)
2. [How it works](#2-how-it-works)
3. [Requirements](#3-requirements)
4. [Build the images](#4-build-the-images)
5. [Deploy on minikube](#5-deploy-on-minikube)
6. [Cluster status commands](#6-cluster-status-commands)
7. [Submitting jobs](#7-submitting-jobs)
8. [Interactive jobs — srun](#8-interactive-jobs--srun)
9. [Monitoring and debugging](#9-monitoring-and-debugging)
10. [Teardown and cleanup](#10-teardown-and-cleanup)
11. [Common sbatch directives](#11-common-sbatch-directives)
12. [Slurm environment variables inside jobs](#12-slurm-environment-variables-inside-jobs)
13. [Tips and gotchas](#13-tips-and-gotchas)

---

## 1. Project structure

```
slurm-kubernetes-cluster/
├── control/
│   └── Dockerfile              # slurmctld image (control node)
├── worker/
│   └── Dockerfile              # slurmd image (shared by all 3 workers)
├── config/
│   ├── slurm.conf              # Slurm config — identical on every node
│   └── cgroup.conf             # disables cgroup enforcement inside containers
├── scripts/
│   ├── control_start.sh        # entrypoint for the control pod
│   └── worker_start.sh         # entrypoint for each worker pod
├── data/
│   ├── input/                  # job scripts and datasets
│   │   └── example_job.sh      # ready-to-run example batch job
│   └── output/                 # job results land here
├── k8s/
│   ├── namespace.yaml          # slurm namespace
│   ├── configmap.yaml          # slurm.conf + cgroup.conf as a ConfigMap
│   ├── munge-secret.yaml       # placeholder — use gen-munge-secret.sh instead
│   ├── pvcs.yaml               # PersistentVolumeClaims for data-input/output
│   ├── services.yaml           # headless services + optional ClusterIP
│   ├── control-statefulset.yaml
│   ├── worker-statefulset.yaml
│   ├── kustomization.yaml      # apply everything with kubectl apply -k k8s/
│   └── gen-munge-secret.sh     # generates and pushes the munge key Secret
├── launch.sh                   # one-shot script: builds, deploys, and verifies
└── FILE_REFERENCE.md           # purpose of every file in detail
```

---

## 2. How it works

```
┌─────────────────────────────────────────────────────────────────┐
│                     Kubernetes (slurm namespace)                │
│                                                                 │
│  ┌──────────────────┐      ┌──────────┐ ┌──────────┐ ┌───────┐ │
│  │    control-0     │◄────►│ worker-0 │ │ worker-1 │ │worker-2│ │
│  │   (slurmctld)    │      │ (slurmd) │ │ (slurmd) │ │(slurmd)│ │
│  │   port 6817      │      └──────────┘ └──────────┘ └───────┘ │
│  └──────────────────┘                                           │
│         │                          │                            │
│   slurm-state PVC           data-input / data-output PVCs       │
└─────────────────────────────────────────────────────────────────┘
```

- All pods live in the `slurm` namespace and resolve each other by stable DNS names provided by headless Services (`control-0.control-headless.slurm.svc.cluster.local`, `worker-0.worker-headless.slurm.svc.cluster.local`, etc.).
- The Munge key is stored in a Kubernetes Secret and injected into every pod by an init container, which sets the correct ownership before the main container starts.
- `slurm.conf` and `cgroup.conf` are mounted from a ConfigMap — no image rebuild needed to change Slurm config.
- `slurmctld` state (job queue, node states) persists across pod restarts via a PVC.
- Workers wait for `control-0:6817` to be reachable before starting `slurmd`.

**Boot sequence:**
```
kubectl apply -k k8s/
  → control-0 starts  →  init: munge key installed  →  munged starts
                      →  slurmctld starts  →  readiness probe passes
  → worker-{0,1,2} start  →  init: munge key installed  →  munged starts
                           →  wait for control-0:6817  →  slurmd registers
  → nodes go IDLE  →  cluster ready
```

---

## 3. Requirements

| Tool | Version | Install |
|------|---------|---------|
| Docker | 20+ | [docs.docker.com](https://docs.docker.com/get-docker/) |
| minikube | 1.30+ | [minikube.sigs.k8s.io](https://minikube.sigs.k8s.io/docs/start/) |
| kubectl | 1.27+ | [kubernetes.io/docs](https://kubernetes.io/docs/tasks/tools/) |

Works on macOS (Intel and Apple Silicon), Linux, and Windows with WSL2.

**CPU note:** `slurm.conf` declares `CPUs=10` per worker. If minikube is configured
with fewer CPUs, update the `NodeName` lines in `k8s/configmap.yaml` before deploying.
`launch.sh` does this automatically by detecting `nproc` inside minikube.

---

## 4. Build the images

> The quickest path is `./launch.sh up` — it handles everything in sections 4 and 5 automatically. Read on only if you want to run steps manually.

---

## 5. Deploy on minikube

### 5.1 Using launch.sh (recommended)

`launch.sh` is the single entry point for all cluster lifecycle operations.

```
./launch.sh <command>
```

| Command | What it does |
|---------|-------------|
| `up` | Build images, deploy the full cluster, wait for all pods, verify with `sinfo` |
| `down` | Delete all cluster resources — keeps minikube running and PVCs intact |
| `down --all` | Delete resources **and** PVCs — destroys all job data |
| `recreate` | Tear everything down (including PVCs) then redeploy from scratch |
| `status` | Show current pods, PVCs, `sinfo` output, and job queue |
| `help` | Print usage and all options |

**Environment variables** (prefix any command):

| Variable | Default | Description |
|----------|---------|-------------|
| `MINIKUBE_CPUS` | `4` | CPUs allocated to minikube |
| `MINIKUBE_MEMORY` | `4096` | Memory in MB |
| `WORKERS` | `3` | Number of worker pods to wait for |
| `SKIP_BUILD` | unset | Set to `1` to skip image builds |

**Common workflows:**

```bash
# First-time deploy
./launch.sh up

# Deploy with more resources
MINIKUBE_CPUS=6 MINIKUBE_MEMORY=8192 ./launch.sh up

# Check what's running
./launch.sh status

# Tear down but keep job data
./launch.sh down

# Tear down everything and start fresh
./launch.sh recreate

# Destroy all data too
./launch.sh down --all
```

`launch.sh up` runs these steps internally:
1. Check prerequisites (`minikube`, `kubectl`, `docker`)
2. Start minikube with `--wait=all` (blocks until API server and node are fully Ready)
3. Enable `volumesnapshots` and `csi-hostpath-driver` addons (with retry logic), patch `pvcs.yaml` to use `csi-hostpath` storage class
4. Detect `nproc` inside minikube and auto-patch `CPUs=` in `configmap.yaml`
5. Point Docker at minikube's daemon (`eval $(minikube docker-env)`)
6. Build `slurm-control:latest` and `slurm-worker:latest`
7. Generate a random munge key and push it as a Kubernetes Secret
8. Apply all manifests via `kubectl apply -k k8s/`
9. Poll until all pods are Running and Ready (5-minute timeout)
10. Run `sinfo` to confirm the cluster is healthy

### 5.2 Manual deploy (without launch.sh)

```bash
# Start minikube
minikube start --cpus=4 --memory=4096 --wait=all

# Enable storage addons
minikube addons enable volumesnapshots
minikube addons enable csi-hostpath-driver

# Build images inside minikube's Docker daemon
eval $(minikube docker-env)
docker build -f control/Dockerfile -t slurm-control:latest .
docker build -f worker/Dockerfile  -t slurm-worker:latest  .

# Generate the munge key Secret
chmod +x k8s/gen-munge-secret.sh
./k8s/gen-munge-secret.sh

# Apply all manifests
kubectl apply -k k8s/
```

### 5.3 Watch the cluster come up

```bash
kubectl get pods -n slurm -w

# Expected final state:
# NAME        READY   STATUS    RESTARTS   AGE
# control-0   1/1     Running   0          90s
# worker-0    1/1     Running   0          75s
# worker-1    1/1     Running   0          60s
# worker-2    1/1     Running   0          45s
```

### 5.4 Verify the cluster is healthy

```bash
kubectl exec -it -n slurm control-0 -- sinfo
```

Expected output:
```
PARTITION  AVAIL  TIMELIMIT  NODES  STATE  NODELIST
main*      up     infinite       3  idle   worker-[0-2]
```

If nodes show `down`, see [section 9](#9-monitoring-and-debugging).

### 5.5 Copy job scripts into the cluster

```bash
kubectl cp data/input/example_job.sh slurm/control-0:/data/input/example_job.sh
```

---

## 6. Cluster status commands

All commands run from inside the control pod. Open a shell with:

```bash
kubectl exec -it -n slurm control-0 -- bash
```

```bash
# Node list and state
sinfo
sinfo -N -l          # detailed: CPUs, memory, load per node
sinfo -s             # partition summary

# Job queue
squeue               # running and pending jobs
squeue -u root       # jobs by a specific user

# Cluster config
scontrol show config
scontrol show partition main
scontrol show node worker-0
```

---

## 7. Submitting jobs

### 7.1 Submit the included example

```bash
# From inside the control pod
sbatch /data/input/example_job.sh
# → Submitted batch job 1

squeue

# Read output
cat /data/output/hello-1.out
cat /data/output/hello-1.err
```

Or directly from your host:

```bash
kubectl exec -n slurm control-0 -- sbatch /data/input/example_job.sh
```

### 7.2 Minimal batch script

```bash
#!/bin/bash
#SBATCH --job-name=my-job
#SBATCH --output=/data/output/%x-%j.out
#SBATCH --error=/data/output/%x-%j.err
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=1
#SBATCH --mem=128M
#SBATCH --time=00:10:00
#SBATCH --partition=main

echo "Hello from $(hostname) at $(date)"
```

Copy to the cluster and submit:

```bash
kubectl cp my-job.sh slurm/control-0:/data/input/my-job.sh
kubectl exec -n slurm control-0 -- sbatch /data/input/my-job.sh
```

### 7.3 Multi-task parallel job

```bash
#!/bin/bash
#SBATCH --job-name=parallel
#SBATCH --output=/data/output/parallel-%j.out
#SBATCH --ntasks=3
#SBATCH --cpus-per-task=1
#SBATCH --mem-per-cpu=64M
#SBATCH --time=00:05:00
#SBATCH --partition=main

srun hostname
```

### 7.4 Array job

```bash
#!/bin/bash
#SBATCH --job-name=array-demo
#SBATCH --output=/data/output/array-%A_%a.out
#SBATCH --array=1-5
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=1
#SBATCH --mem=64M
#SBATCH --time=00:05:00
#SBATCH --partition=main

echo "Array task index: $SLURM_ARRAY_TASK_ID"
python3 /data/input/process.py --index "$SLURM_ARRAY_TASK_ID"
```

### 7.5 Job dependencies

```bash
# Submit step 1, capture its ID
JOB_A=$(kubectl exec -n slurm control-0 -- sbatch --parsable /data/input/step1.sh)

# Submit step 2 — only runs if step 1 succeeded
kubectl exec -n slurm control-0 -- \
    sbatch --dependency=afterok:$JOB_A /data/input/step2.sh
```

### 7.6 Cancel jobs

```bash
kubectl exec -n slurm control-0 -- scancel 5
kubectl exec -n slurm control-0 -- scancel --name=my-job
kubectl exec -n slurm control-0 -- scancel -u root
```

---

## 8. Interactive jobs — srun

```bash
# Shell into the control pod first
kubectl exec -it -n slurm control-0 -- bash

# Request an interactive shell on a worker
srun --pty --ntasks=1 --cpus-per-task=1 --mem=128M \
     --time=00:30:00 --partition=main /bin/bash

# Run a single command on one worker
srun --ntasks=1 --partition=main hostname

# Run across all 3 workers
srun --ntasks=3 --partition=main hostname

# Pin to a specific node
srun --pty --nodelist=worker-1 --ntasks=1 --cpus-per-task=2 \
     --mem=256M --time=01:00:00 /bin/bash
```

---

## 9. Monitoring and debugging

### Pod logs

```bash
# Startup logs (includes munge + slurm daemon output)
kubectl logs -n slurm control-0
kubectl logs -n slurm worker-0

# Follow live
kubectl logs -n slurm control-0 -f
```

### Slurm daemon logs (inside the pod)

```bash
kubectl exec -n slurm control-0 -- tail -f /var/log/slurm/slurmctld.log
kubectl exec -n slurm worker-0  -- tail -f /var/log/slurm/slurmd.log
```

### Job details

```bash
kubectl exec -n slurm control-0 -- scontrol show job <JOB_ID>
kubectl exec -n slurm control-0 -- scontrol show node worker-0
```

### Job accounting

```bash
kubectl exec -n slurm control-0 -- sacct
kubectl exec -n slurm control-0 -- sacct -j 5 \
    --format=JobID,JobName,State,Elapsed,CPUTime,MaxRSS
```

### Node stuck in DOWN or DRAIN

```bash
kubectl exec -n slurm control-0 -- \
    scontrol update NodeName=worker-0 State=RESUME

# Resume all workers at once
kubectl exec -n slurm control-0 -- \
    scontrol update NodeName=worker-[0-2] State=RESUME
```

### Job stuck PENDING

Run `scontrol show job <ID>` and check the `Reason` field:

| Reason | Fix |
|--------|-----|
| `Resources` | Not enough free CPUs/memory — wait or cancel other jobs |
| `NodeDown` | A worker is unreachable — resume it with `scontrol update` |
| `ReqNodeNotAvail` | Requested node is down — remove `--nodelist` or resume the node |
| `PartitionNodeLimit` | Requested more nodes than the partition has (max 3) |

---

## 10. Teardown and cleanup

```bash
# Keep PVCs — job data is preserved, minikube keeps running
./launch.sh down

# Remove PVCs too — destroys all job data
./launch.sh down --all

# Tear down and redeploy from scratch in one step
./launch.sh recreate
```

Manual equivalents:

```bash
# Delete Slurm resources only (keeps PVCs)
kubectl delete -k k8s/

# Also delete PVCs
kubectl delete pvc -n slurm --all

# Delete the namespace entirely
kubectl delete namespace slurm

# Stop minikube (cluster state preserved)
minikube stop

# Destroy minikube completely
minikube delete
```

---

## 11. Common sbatch directives

| Directive | Example | Meaning |
|-----------|---------|---------|
| `--job-name` | `--job-name=train` | Label shown in `squeue` |
| `--output` | `--output=/data/output/%j.out` | stdout file (`%j` = job ID, `%x` = job name) |
| `--error` | `--error=/data/output/%j.err` | stderr file |
| `--ntasks` | `--ntasks=4` | Total number of tasks (processes) |
| `--cpus-per-task` | `--cpus-per-task=2` | CPU cores per task |
| `--mem` | `--mem=512M` | Total memory for the whole job |
| `--mem-per-cpu` | `--mem-per-cpu=256M` | Memory per CPU core |
| `--time` | `--time=02:00:00` | Wall-clock limit (`HH:MM:SS`) |
| `--partition` | `--partition=main` | Which queue to submit to |
| `--nodelist` | `--nodelist=worker-1` | Pin job to a specific node |
| `--nodes` | `--nodes=2` | Number of nodes to allocate |
| `--array` | `--array=0-9` | Job array indices |
| `--dependency` | `--dependency=afterok:5` | Run only after job 5 succeeds |
| `--export` | `--export=ALL` | Export current env vars into the job |
| `--parsable` | `--parsable` | Print only the job ID (useful in scripts) |

---

## 12. Slurm environment variables inside jobs

| Variable | Value |
|----------|-------|
| `$SLURM_JOB_ID` | Unique numeric job ID |
| `$SLURM_JOB_NAME` | Job name from `--job-name` |
| `$SLURM_NODELIST` | Nodes allocated, e.g. `worker-[0-1]` |
| `$SLURM_NTASKS` | Total number of tasks |
| `$SLURM_CPUS_PER_TASK` | CPUs per task |
| `$SLURM_MEM_PER_NODE` | Memory per node in MB |
| `$SLURM_ARRAY_TASK_ID` | Index within a job array |
| `$SLURM_ARRAY_JOB_ID` | Parent job ID of a job array |
| `$SLURM_NODEID` | Index of this node within the job (0-based) |
| `$SLURM_PROCID` | MPI rank of the current process |
| `$SLURM_SUBMIT_DIR` | Directory where `sbatch` was called |
| `$INPUT_PATH` | `/data/input` — set by this cluster's config |
| `$OUTPUT_PATH` | `/data/output` — set by this cluster's config |

---

## 13. Tips and gotchas

**CPUs in slurm.conf must match what the pod sees**
If they don't match, `slurmd` prints `Node configuration differs from hardware`
and refuses to start. Check with `kubectl exec -n slurm worker-0 -- nproc` and
update `CPUs=` and `CoresPerSocket=` in `k8s/configmap.yaml`, then reapply.

**Hostnames are fixed by design**
Slurm matches `NodeName` in `slurm.conf` to the pod hostname. StatefulSet pods
get stable names (`worker-0`, `worker-1`, `worker-2`) that match the config.
Changing the replica count requires updating `slurm.conf` in the ConfigMap.

**slurm.conf must be identical on every node**
It is mounted from the same ConfigMap into every pod. Edit `k8s/configmap.yaml`
and run `kubectl apply -k k8s/` — no image rebuild needed.

**Munge key must be generated before deploying**
Run `./k8s/gen-munge-secret.sh` once before `kubectl apply -k k8s/`. If you
regenerate the key while pods are running, all pods must be restarted to pick
up the new key.

**No cgroup enforcement inside containers**
`ProctrackType=proctrack/pgid` and `cgroup.conf` with all `Constrain*=no`
means Slurm does not enforce per-job CPU or memory limits. Kubernetes resource
limits on the pod spec handle this instead.

**data-input and data-output PVCs require ReadWriteMany**
All 4 pods mount these PVCs simultaneously. minikube's default `standard`
storage class only supports `ReadWriteOnce`. For local dev, either use a
single-node minikube (all pods land on the same node, so RWO works in
practice) or install an NFS provisioner. See `k8s/pvcs.yaml` for details.

**Output directory must exist before the job runs**
`#SBATCH --output=/data/output/subdir/%j.out` fails if `subdir/` doesn't
exist. Create it in your job script with `mkdir -p /data/output/subdir`.
