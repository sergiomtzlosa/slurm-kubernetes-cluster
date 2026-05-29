#!/bin/bash
# ============================================================
# example_job.sh — sample Slurm batch job
# Submit with: sbatch /data/input/example_job.sh
# ============================================================

#SBATCH --job-name=hello-cluster
#SBATCH --output=/data/output/hello-%j.out   # %j = job ID
#SBATCH --error=/data/output/hello-%j.err
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=1
#SBATCH --mem=128M
#SBATCH --time=00:05:00
#SBATCH --partition=main

echo "Job ID     : $SLURM_JOB_ID"
echo "Running on : $(hostname)"
echo "Date       : $(date)"
echo "Input dir  : $INPUT_PATH"
echo "Output dir : $OUTPUT_PATH"

# Your actual workload goes here
python3 -c "print('Hello from Slurm worker', '$SLURM_NODEID')"
sleep 3
