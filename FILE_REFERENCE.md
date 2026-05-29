# File Reference

Purpose and design notes for every file in this project.

---

## Project layout

```
slurm-kubernetes-cluster/
├── control/
│   └── Dockerfile
├── worker/
│   └── Dockerfile
├── config/
│   ├── slurm.conf
│   └── cgroup.conf
├── scripts/
│   ├── control_start.sh
│   └── worker_start.sh
├── data/
│   ├── input/
│   │   ├── .gitkeep
│   │   └── example_job.sh
│   └── output/
│       └── .gitkeep
├── k8s/
│   ├── namespace.yaml
│   ├── configmap.yaml
│   ├── munge-secret.yaml
│   ├── pvcs.yaml
│   ├── services.yaml
│   ├── control-statefulset.yaml
│   ├── worker-statefulset.yaml
│   ├── kustomization.yaml
│   └── gen-munge-secret.sh
├── launch.sh
├── .gitignore
├── FILE_REFERENCE.md
└── README.md
```

---

## control/Dockerfile

Builds the `slurm-control:latest` image — the brain of the cluster.

**Base image:** `debian:12-slim`. Slurm and Munge are available in Debian's official apt repos for both `amd64` and `arm64` (Apple Silicon). Alpine was ruled out because Munge is not in its stable repos for `aarch64`.

**Key packages:**

| Package | Role |
|---------|------|
| `munge` | Authentication daemon — signs tokens so nodes trust each other |
| `slurmctld` | Slurm control daemon — schedules jobs, tracks node states |
| `slurm-client` | CLI tools: `sinfo`, `squeue`, `sbatch`, `srun`, `scancel`, `sacct` |
| `tini` | PID 1 — handles signals and reaps zombie processes |
| `gosu` | Privilege-drop helper |
| `netcat-openbsd` | Used by worker startup to probe `control-0:6817` |

**Design decisions:**

- The `slurm` user/group is pinned to UID/GID `64030` (Debian's default) with `usermod`/`groupmod` so all pods agree on ownership of shared volumes.
- A random 1024-byte Munge key is generated at build time as a placeholder. At runtime the real key is injected from the Kubernetes Secret by an init container.
- `slurmctld` starts as root (needed to bind port 6817 and drop supplementary groups) then drops to `SlurmUser=slurm` internally.
- `tini` is the `ENTRYPOINT` so `SIGTERM` from Kubernetes is forwarded cleanly and background processes (like `munged`) are reaped.

**Exposed port:** `6817` (slurmctld)

---

## worker/Dockerfile

Builds the `slurm-worker:latest` image. One Dockerfile, three pods (`worker-0`, `worker-1`, `worker-2`) — each gets a different stable hostname from the StatefulSet.

**Base image:** `debian:12-slim` — same as control for consistency and shared layer caching.

**Key packages:**

| Package | Role |
|---------|------|
| `munge` | Authentication — must use the same key as the control node |
| `slurmd` | Slurm worker daemon — receives and executes jobs |
| `slurm-client` | CLI tools available inside running jobs |
| `python3` / `python3-pip` | Run Python job scripts |
| `openmpi-bin` / `libopenmpi-dev` | MPI support for parallel multi-process jobs |

**Design decisions:**

- Same UID/GID pinning (`64030`) as the control image — required so files written to shared PVCs have consistent ownership.
- No Munge key is generated here. The key is injected at runtime from the Kubernetes Secret by an init container, same as the control pod.
- `slurmd` starts as root and drops to `SlurmUser=slurm` internally.

**Exposed port:** `6818` (slurmd)

---

## config/slurm.conf

The main Slurm configuration file. It must be **identical on every node**. In this project it is stored in a Kubernetes ConfigMap (`k8s/configmap.yaml`) and mounted read-only into every pod at `/etc/slurm/slurm.conf` — there is a single source of truth and no image rebuild is needed to change it.

**Critical settings:**

| Setting | Value | Why |
|---------|-------|-----|
| `SlurmctldHost` | `control-0` | Stable pod name from the control StatefulSet |
| `SlurmUser` | `slurm` | Daemons drop to this user after startup |
| `AuthType` / `CryptoType` | `auth/munge` | All inter-node comms are Munge-authenticated |
| `ProctrackType` | `proctrack/pgid` | Tracks processes by PGID — no cgroup privileges needed |
| `TaskPlugin` | `task/none` | Disables cgroup-based task management inside containers |
| `NodeAddr` | FQDN per worker | Uses the stable pod DNS name from the headless Service |
| `ReturnToService` | `2` | Automatically returns nodes to service when they reconnect |
| `MailProg` | `/bin/true` | No MTA in containers — silently discards mail notifications |

`CPUs`, `RealMemory`, `Sockets`, `CoresPerSocket` in the `NodeName` lines must match what the pod actually sees. If they don't, `slurmd` refuses to start with `Node configuration differs from hardware`.

---

## config/cgroup.conf

Companion config read by `slurmd` to configure cgroup behavior. Slurm 22.05 on Debian 12 defaults to `cgroup/v2`, which requires `dbus` and a writable cgroup hierarchy — neither exists in a standard container.

| Setting | Value | Why |
|---------|-------|-----|
| `CgroupPlugin` | `cgroup/v1` | v1 driver doesn't require dbus |
| `ConstrainCores` | `no` | Don't try to write to the cgroup filesystem |
| `ConstrainRAMSpace` | `no` | Kubernetes pod resource limits handle this |
| `ConstrainSwapSpace` | `no` | Same |
| `ConstrainDevices` | `no` | Same |

Like `slurm.conf`, this is mounted from the ConfigMap — no image rebuild needed.

---

## scripts/control_start.sh

Runtime entrypoint for the control pod. Executed by `tini` as PID 1.

**Sequence:**
1. Fix ownership and permissions on `/etc/munge` (the init container writes the key there, but permissions may need adjustment).
2. Start `munged` as the `munge` user. Munge must be running before `slurmctld` starts.
3. Verify `munged` is alive after 2 seconds.
4. Create and `chown` spool, log, and pid directories to `slurm:slurm`.
5. Print `INPUT_PATH` and `OUTPUT_PATH` for startup diagnostics.
6. `exec slurmctld -D -v` — replaces the shell with `slurmctld` so `tini` directly manages the daemon and `SIGTERM` is forwarded cleanly.

---

## scripts/worker_start.sh

Runtime entrypoint for each worker pod. Same structure as `control_start.sh` with two additions:

1. **Munge key check** — exits with a clear error if `/etc/munge/munge.key` is missing, rather than producing a cryptic `munged` failure.
2. **Wait loop** — polls `$CONTROL_HOST:6817` every 3 seconds until the control node is reachable. `CONTROL_HOST` defaults to `control-0.control-headless.slurm.svc.cluster.local` and can be overridden by an environment variable.

`exec slurmd -D -N ${HOSTNAME}` — the `-N` flag tells `slurmd` which `NodeName` entry in `slurm.conf` it corresponds to. `${HOSTNAME}` is the stable pod name set by the StatefulSet (`worker-0`, `worker-1`, `worker-2`).

---

## data/input/

Host directory for job scripts and input datasets. In Kubernetes, files are pushed here with `kubectl cp` and the directory is backed by the `data-input-pvc` PersistentVolumeClaim, which is mounted into every pod at `/data/input`.

### data/input/example_job.sh

A ready-to-run Slurm batch script. Prints the job ID, worker hostname, date, and I/O paths, then runs a one-line Python command to confirm Python is available. Submit it with:

```bash
kubectl exec -n slurm control-0 -- sbatch /data/input/example_job.sh
```

Output lands in `data/output/hello-<JOB_ID>.out` and `.err`.

---

## data/output/

Job results directory, backed by `data-output-pvc`. Files written to `/data/output/` by any worker pod are visible from the control pod and can be retrieved with `kubectl cp`.

---

## k8s/namespace.yaml

Creates the `slurm` Kubernetes namespace. All other resources live in this namespace, keeping the cluster isolated from other workloads.

---

## k8s/configmap.yaml

Stores `slurm.conf` and `cgroup.conf` as a Kubernetes ConfigMap named `slurm-config`. Both files are mounted read-only into every pod at `/etc/slurm/`. Editing this file and running `kubectl apply -k k8s/` updates the config without rebuilding images — pods need to be restarted to pick up changes.

---

## k8s/munge-secret.yaml

Documentation-only file — **never applied directly and not listed in `kustomization.yaml`**. It documents the structure of the `munge-key` Secret so you know what `gen-munge-secret.sh` and `launch.sh` create. The real key is always generated at deploy time by one of those two tools and pushed directly to the cluster without touching this file.

---

## k8s/pvcs.yaml

Defines two PersistentVolumeClaims:

| PVC | Mount path | Access mode | Purpose |
|-----|-----------|-------------|---------|
| `data-input-pvc` | `/data/input` | ReadWriteMany | Job scripts and input datasets |
| `data-output-pvc` | `/data/output` | ReadWriteMany | Job results |

Both PVCs are mounted by all 4 pods simultaneously, which requires `ReadWriteMany` (RWX). minikube's default `standard` storage class only supports `ReadWriteOnce`. On a single-node minikube all pods land on the same node, so RWO works in practice — uncomment `storageClassName: standard` in the file if needed. For multi-node clusters, use an NFS or CephFS storage class.

---

## k8s/services.yaml

Defines three Kubernetes Services:

| Service | Type | Purpose |
|---------|------|---------|
| `control-headless` | Headless (`clusterIP: None`) | Required by the control StatefulSet; gives `control-0` a stable DNS name |
| `worker-headless` | Headless (`clusterIP: None`) | Required by the worker StatefulSet; gives each worker pod a stable DNS name (`worker-0.worker-headless.slurm.svc.cluster.local`, etc.) |
| `control-svc` | ClusterIP | Optional — exposes `slurmctld` port 6817 to other pods or, with NodePort/LoadBalancer, outside the cluster |

Headless Services are what make StatefulSet pod DNS work. Without them, pods cannot resolve each other by name and Slurm cannot route jobs to workers.

---

## k8s/control-statefulset.yaml

Deploys the `slurmctld` control node as a StatefulSet with 1 replica. The pod gets the stable name `control-0`, which matches `SlurmctldHost=control-0` in `slurm.conf`.

**Init container (`munge-init`):** Copies the munge key from the Secret into an `emptyDir` volume and sets `munge:munge` ownership and `400` permissions before the main container starts. This is necessary because Kubernetes Secrets are mounted as root-owned files.

**Volumes:**

| Volume | Source | Mount path |
|--------|--------|-----------|
| `slurm-config` | ConfigMap | `/etc/slurm` (read-only) |
| `munge-key` | emptyDir (written by init container) | `/etc/munge` |
| `slurm-state` | PVC (from volumeClaimTemplates) | `/var/spool/slurm/ctld` |
| `data-input` | `data-input-pvc` | `/data/input` |
| `data-output` | `data-output-pvc` | `/data/output` |

`slurm-state` is provisioned per-pod via `volumeClaimTemplates`, giving the control node a dedicated PVC that persists the job queue and node states across pod restarts.

---

## k8s/worker-statefulset.yaml

Deploys the `slurmd` worker nodes as a StatefulSet with 3 replicas. Pods get stable names `worker-0`, `worker-1`, `worker-2`, matching the `NodeName` entries in `slurm.conf`.

`podManagementPolicy: OrderedReady` ensures pods start one at a time in order, so each worker is fully registered before the next one starts.

**Init container:** Same munge key injection pattern as the control StatefulSet.

**Volumes:** Same as the control StatefulSet, plus `worker-spool` — a per-pod PVC from `volumeClaimTemplates` that gives each worker its own isolated `/var/spool/slurm/d` directory.

**`CONTROL_HOST` env var:** Set to the full DNS name of the control pod. The `worker_start.sh` script uses this to wait for `slurmctld` to be ready before starting `slurmd`.

---

## k8s/kustomization.yaml

Kustomize entry point. Lists all manifests in the correct apply order and sets the `slurm` namespace on all resources. Apply the entire cluster with:

```bash
kubectl apply -k k8s/
```

Resources are applied in this order: namespace → configmap → pvcs → services → control-statefulset → worker-statefulset.

`munge-secret.yaml` is intentionally excluded. The munge key Secret is always created by `launch.sh` or `gen-munge-secret.sh` before this kustomization runs. Including the placeholder file would overwrite the real key with an invalid value.

---

## k8s/gen-munge-secret.sh

Helper script that generates a cryptographically random 1024-byte munge key and creates (or updates) the `munge-key` Kubernetes Secret in the `slurm` namespace. Run this once before the first deploy:

```bash
chmod +x k8s/gen-munge-secret.sh
./k8s/gen-munge-secret.sh
```

The key is never written to disk — it is piped directly from `/dev/urandom` into `kubectl create secret`. Re-running this script regenerates the key; any running pods must be restarted to pick up the new key.

---

## launch.sh

Cluster lifecycle manager. The single entry point for deploying, managing, and tearing down the Slurm cluster on minikube. Shows help when run with no arguments.

```bash
chmod +x launch.sh
./launch.sh <command>
```

### Commands

#### `up` — deploy the cluster

Builds images and brings up the full cluster from scratch.

```bash
./launch.sh up
MINIKUBE_CPUS=6 MINIKUBE_MEMORY=8192 ./launch.sh up
SKIP_BUILD=1 ./launch.sh up   # reuse existing images
```

Runs these steps in order:

| Step | Action |
|------|--------|
| 1 | Checks `minikube`, `kubectl`, `docker` are in PATH |
| 2 | Starts minikube with `--wait=all` — blocks until the API server and node are fully Ready before proceeding, preventing the race condition where addon enablement fails with `connection refused` |
| 3 | Enables `volumesnapshots` then `csi-hostpath-driver` addons (with 3-attempt retry logic); patches `k8s/pvcs.yaml` to use `csi-hostpath` storage class (required for ReadWriteMany on minikube) |
| 4 | SSHes into minikube, runs `nproc`, and patches `CPUs=` and `CoresPerSocket=` in `k8s/configmap.yaml` to match — prevents `slurmd` refusing to start with "Node configuration differs from hardware" |
| 5 | Runs `eval $(minikube docker-env)` so images are built inside minikube's daemon and are immediately pullable without a registry |
| 6 | Builds `slurm-control:latest` and `slurm-worker:latest` |
| 7 | Generates a 1024-byte random munge key (never touches disk) and creates the `munge-key` Kubernetes Secret |
| 8 | Applies all manifests with `kubectl apply -k k8s/` |
| 9 | Polls until all pods are Running and Ready (5-minute timeout with live status table) |
| 10 | Runs `sinfo` inside `control-0` to confirm Slurm sees all workers as idle, then prints next steps |

#### `down` — tear down the cluster

Deletes all Kubernetes resources. minikube keeps running.

```bash
./launch.sh down          # delete resources, keep PVCs (job data safe)
./launch.sh down --all    # delete resources AND PVCs (all job data lost)
```

Without `--all`, PVCs are preserved so job data survives a redeploy. The namespace is also kept so PVCs remain bound.

#### `recreate` — full redeploy

Equivalent to `down --all` followed by `up`. Deletes everything including PVCs, waits for the namespace to fully terminate, then runs the full `up` sequence.

```bash
./launch.sh recreate
MINIKUBE_CPUS=6 ./launch.sh recreate
```

Use this when you want a completely clean slate — new munge key, fresh PVCs, rebuilt images.

#### `status` — inspect the cluster

Prints a live snapshot of the cluster without modifying anything.

```bash
./launch.sh status
```

Shows:
- Pod table (`kubectl get pods -n slurm`)
- PVC table (`kubectl get pvc -n slurm`)
- `sinfo` output (Slurm node states)
- `squeue` output (current job queue)

If the namespace doesn't exist, prints a hint to run `./launch.sh up`.

#### `help` — usage reference

```bash
./launch.sh help
./launch.sh --help
./launch.sh -h
```

Also shown automatically when the script is run with no arguments (exits with code 1 so it's clear a command is required).

### Environment variables

All commands respect these variables:

| Variable | Default | Description |
|----------|---------|-------------|
| `MINIKUBE_CPUS` | `4` | CPUs allocated to minikube on start |
| `MINIKUBE_MEMORY` | `4096` | Memory in MB allocated to minikube on start |
| `WORKERS` | `3` | Number of worker pods to wait for in the readiness loop |
| `SKIP_BUILD` | unset | Set to `1` to skip `docker build` steps (uses existing images) |

`MINIKUBE_CPUS` and `MINIKUBE_MEMORY` only take effect when minikube is not already running. If minikube is already up, the existing resource allocation is reused.
