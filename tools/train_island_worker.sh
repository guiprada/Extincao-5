#!/usr/bin/env bash
# tools/train_island_worker.sh
# Island worker: one NEAT population running continuously.
# Usage: bash tools/train_island_worker.sh <island_id>
# Runs forever (or until MAX_ROUNDS if set for testing).

set -euo pipefail

ISLAND_ID="${1:?Usage: train_island_worker.sh <island_id>}"
export SKILLS_DIR="${SKILLS_DIR:-training/islands/island_${ISLAND_ID}}"
export STATE_FILE="${STATE_FILE:-${SKILLS_DIR}/skill_status.json}"
export SEED_FILE="${SEED_FILE:-${SKILLS_DIR}/seed.txt}"

# Stagnation state (maintained across rounds in-process).
STAGNATION_BEST_FILE="${SKILLS_DIR}/full_arena/stagnation_best.txt"
ISLAND_STAGNATION=0

# Source train_skills.sh to load all training functions.
# SKILLS_DIR, STATE_FILE, and SEED_FILE are already exported, so the constants
# block in train_skills.sh picks them up.  We clear positional args first so
# the seed-override check ($1 as numeric seed) does not trigger on ISLAND_ID.
# dirs, seed file and env are all set before sourcing.
mkdir -p "$SKILLS_DIR"
if [ ! -f "$SEED_FILE" ]; then
    # Diverse initial seed: time + prime offset per island avoids correlation.
    echo $(( ($(date +%s) + ISLAND_ID * 1000007) % 1000000 )) > "$SEED_FILE"
fi
set --
source "$(dirname "$0")/train_skills.sh"

# ─── Override island hook (defined as no-op in train_skills.sh) ───────────

reset_island() {
    echo "[island ${ISLAND_ID}] resetting — stagnation=${ISLAND_STAGNATION}"
    for SK in skill_movement skill_unstuck skill_pill_search \
              skill_ghost_evasion skill_ghost_hunt full_arena; do
        rm -rf "${SKILLS_DIR}/${SK}"
        mkdir -p "${SKILLS_DIR}/${SK}"
    done
    mkdir -p "${SKILLS_DIR}/full_arena"
    ISLAND_STAGNATION=0
    rm -f "$STAGNATION_BEST_FILE"
    # New seed from time to diverge from other islands after reset.
    SEED=$(( ($(date +%s) + ISLAND_ID * 999983) % 1000000 ))
    echo "$SEED" > "$SEED_FILE"
    echo "[island ${ISLAND_ID}] reset complete — new seed=${SEED}"
}

on_after_full_arena_round() {
    local cur_score
    cur_score=$(get_best "full_arena")

    if [ -f "$STAGNATION_BEST_FILE" ]; then
        local prev_score
        prev_score=$(cat "$STAGNATION_BEST_FILE")
        if float_gt "$cur_score" "$prev_score"; then
            ISLAND_STAGNATION=0
            echo "$cur_score" > "$STAGNATION_BEST_FILE"
        else
            ISLAND_STAGNATION=$(( ISLAND_STAGNATION + 1 ))
        fi
    else
        echo "$cur_score" > "$STAGNATION_BEST_FILE"
        ISLAND_STAGNATION=0
    fi

    local species=0
    local pop_file="${SKILLS_DIR}/full_arena/best/population.lua"
    if [ -f "$pop_file" ]; then
        species=$(luajit tools/count_species.lua "$pop_file" 2>/dev/null || echo 0)
    fi

    echo "[island ${ISLAND_ID}] stagnation=${ISLAND_STAGNATION} species=${species}"

    # Reset criteria:
    #   - 5 stagnant rounds + fewer than 2 live species (diversity collapsed), OR
    #   - 10 stagnant rounds regardless (hard reset after prolonged no-progress).
    if { [ "$ISLAND_STAGNATION" -ge 5 ] && [ "$species" -lt 2 ]; } || \
       [ "$ISLAND_STAGNATION" -ge 10 ]; then
        reset_island
    fi
}

run_main_loop
