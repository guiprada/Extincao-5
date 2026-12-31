#!/usr/bin/env bash
# tools/train_island_worker.sh
# Island worker: one NEAT population running continuously.
# Usage: bash tools/train_island_worker.sh <island_id>
# Runs forever (or until MAX_ROUNDS if set for testing).

set -euo pipefail

# Kill whole process group when externally stopped so orphaned luajit children
# are cleaned up (bug 9). EXIT is intentionally excluded: lua runs synchronously
# so there are no orphans on a normal exit, and including EXIT sends SIGTERM to
# the shell itself, corrupting the exit code.
trap '_ec=$?; kill -- -$$ 2>/dev/null; exit $_ec' TERM INT

ISLAND_ID="${1:?Usage: train_island_worker.sh <island_id>}"
export SKILLS_DIR="${SKILLS_DIR:-training/islands/island_${ISLAND_ID}}"
export STATE_FILE="${STATE_FILE:-${SKILLS_DIR}/skill_status.json}"
export SEED_FILE="${SEED_FILE:-${SKILLS_DIR}/seed.txt}"
# Lua hardcodes runs/ so RUNS_BASE stays "runs". Isolation comes from seed
# ranges: prune_dirs skips dirs outside [RUNS_SEED_MIN, RUNS_SEED_MAX] (bug 2).
export RUNS_SEED_MIN=$(( (ISLAND_ID - 1) * 300000 + 1 ))
export RUNS_SEED_MAX=$(( ISLAND_ID * 300000 ))

# Stagnation state: full-arena rounds without improvement.
STAGNATION_BEST_FILE="${SKILLS_DIR}/full_arena/stagnation_best.txt"
ISLAND_FA_STAGNATION=0

# Per-skill consecutive-round counters kept on disk so a worker restart doesn't
# reset them (bug 5).
_skill_stagnation_file() { echo "${SKILLS_DIR}/stagnation_skill_${1}.txt"; }
_get_skill_stagnation() {
    local f; f=$(_skill_stagnation_file "$1")
    [ -f "$f" ] && cat "$f" || echo 0
}
_set_skill_stagnation() { echo "$2" > "$(_skill_stagnation_file "$1")"; }
_clear_skill_stagnation() { rm -f "$(_skill_stagnation_file "$1")"; }

mkdir -p "$SKILLS_DIR"
if [ ! -f "$SEED_FILE" ]; then
    # Bug 10: use well-separated seed ranges per island (each 300 000 apart) so
    # initial seeds are uncorrelated and increments stay within the island's range
    # for a very long time (at least 100 000+ rounds before wrap).
    local_time_offset=$(( $(date +%s) % 100000 ))
    echo $(( RUNS_SEED_MIN + local_time_offset )) > "$SEED_FILE"
fi

# Source train_skills.sh to load all training functions.
# SKILLS_DIR, STATE_FILE, SEED_FILE and RUNS_BASE are already exported.
# Clear positional args first so the seed-override check ($1 as numeric seed)
# does not fire on ISLAND_ID.
set --
source "$(dirname "$0")/train_skills.sh"

# ─── Helper: reset this island to a fresh random population ───────────────

reset_island() {
    echo "[island ${ISLAND_ID}] $(stamp)  resetting (fa_stagnation=${ISLAND_FA_STAGNATION})"
    for SK in skill_movement skill_unstuck skill_pill_search \
              skill_ghost_evasion skill_ghost_hunt full_arena; do
        rm -rf "${SKILLS_DIR}/${SK}"
        mkdir -p "${SKILLS_DIR}/${SK}"
        _clear_skill_stagnation "$SK"
    done
    mkdir -p "${SKILLS_DIR}/full_arena"
    ISLAND_FA_STAGNATION=0
    rm -f "$STAGNATION_BEST_FILE"
    # New seed within this island's range to diverge from previous run.
    local time_offset=$(( $(date +%s) % 100000 ))
    SEED=$(( RUNS_SEED_MIN + time_offset ))
    echo "$SEED" > "$SEED_FILE"
    echo "[island ${ISLAND_ID}] $(stamp)  reset complete — new seed=${SEED}"
}

# ─── Hook: called after every skill training round ────────────────────────
# Bug 5: track consecutive rounds on the same skill; reset if stuck for 15+.

on_after_skill_round() {
    local skill="${1:-}"
    [ -n "$skill" ] || return 0

    local prev_best cur_best
    cur_best=$(get_best "$skill")
    local sf; sf=$(_skill_stagnation_file "$skill")
    # Format on disk: "count:score"
    if [ -f "$sf" ]; then
        local rec; rec=$(cat "$sf")
        local prev_count; prev_count="${rec%%:*}"
        local prev_score; prev_score="${rec##*:}"
        if float_gt "$cur_best" "$prev_score"; then
            # Improvement: reset counter.
            echo "0:${cur_best}" > "$sf"
            prev_count=0
        else
            prev_count=$(( prev_count + 1 ))
            echo "${prev_count}:${prev_score}" > "$sf"
        fi
        echo "[island ${ISLAND_ID}] skill_stagnation[${skill}]=${prev_count}"
        if [ "$prev_count" -ge 15 ]; then
            echo "[island ${ISLAND_ID}] $(stamp)  skill ${skill} stagnant for ${prev_count} rounds — resetting island"
            reset_island
        fi
    else
        echo "0:${cur_best}" > "$sf"
    fi
}

# ─── Hook: called after every full_arena round ────────────────────────────
# Bug 6: accept pop_file arg from main loop for species count (not from best/).

on_after_full_arena_round() {
    local pop_file="${1:-}"
    local cur_score
    cur_score=$(get_best "full_arena")

    if [ -f "$STAGNATION_BEST_FILE" ]; then
        local prev_score
        prev_score=$(cat "$STAGNATION_BEST_FILE")
        if float_gt "$cur_score" "$prev_score"; then
            ISLAND_FA_STAGNATION=0
            echo "$cur_score" > "$STAGNATION_BEST_FILE"
        else
            ISLAND_FA_STAGNATION=$(( ISLAND_FA_STAGNATION + 1 ))
        fi
    else
        echo "$cur_score" > "$STAGNATION_BEST_FILE"
        ISLAND_FA_STAGNATION=0
    fi

    # Count species from the current round's population (not best/ which is
    # always 1 genome → always 1 species) (bug 6).
    local species=0
    if [ -n "$pop_file" ] && [ -f "$pop_file" ]; then
        species=$(luajit tools/count_species.lua "$pop_file" 2>/dev/null || echo 0)
    fi

    echo "[island ${ISLAND_ID}] fa_stagnation=${ISLAND_FA_STAGNATION} species=${species}"

    # Reset criteria (from user spec):
    #   - 5 stagnant full-arena rounds + fewer than 2 live species, OR
    #   - 10 stagnant full-arena rounds regardless.
    if { [ "$ISLAND_FA_STAGNATION" -ge 5 ] && [ "$species" -lt 2 ]; } || \
       [ "$ISLAND_FA_STAGNATION" -ge 10 ]; then
        reset_island
    fi
}

run_main_loop
