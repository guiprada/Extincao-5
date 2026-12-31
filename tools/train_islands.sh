#!/usr/bin/env bash
# tools/train_islands.sh
# Orchestrator: starts and supervises N=3 island worker processes.
# Usage: bash tools/train_islands.sh
# Run from the project root; workers write to training/islands/island_N/.

set -euo pipefail

# Kill whole process group on TERM/INT so all island workers stop together (bug 9).
# No EXIT trap: would fire on normal exit (e.g. SIGTERM from system already
# terminates subprocesses via process-group kill in systemd KillMode=process-group).
trap '_ec=$?; kill -- -$$ 2>/dev/null; wait; exit $_ec' TERM INT

ISLANDS=3
CHECK_INTERVAL=60  # seconds between liveness checks

echo "[islands] starting ${ISLANDS} island workers"

pids=()
for i in $(seq 1 $ISLANDS); do
    bash tools/train_island_worker.sh "$i" &
    pids+=($!)
    echo "[islands] island ${i} started  pid=${pids[-1]}"
    sleep 2  # stagger starts so initial seeds differ by wall time
done

# Monitor: restart any worker that dies.
while true; do
    sleep "$CHECK_INTERVAL"
    for i in $(seq 1 ${#pids[@]}); do
        idx=$(( i - 1 ))
        pid="${pids[$idx]}"
        if ! kill -0 "$pid" 2>/dev/null; then
            echo "[islands] island ${i} (pid=${pid}) exited — restarting"
            bash tools/train_island_worker.sh "$i" &
            pids[$idx]=$!
            echo "[islands] island ${i} restarted  pid=${pids[$idx]}"
        fi
    done
done
