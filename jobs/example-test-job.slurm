#!/bin/bash
#SBATCH --job-name=testjob
#SBATCH --output=output_%j.txt
#SBATCH --error=error_%j.txt
#SBATCH --time=00:01:00
#SBATCH --partition=debug
#SBATCH --ntasks=2

echo "Hello from $(hostname)"
mpirun -np $SLURM_NTASKS hostname
sleep 10
echo "Done"
