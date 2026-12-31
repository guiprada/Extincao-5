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

# Per-island eval seed for unseeded evals (gap estimation, ranking eval).
# Unique per island (950001/950002/950003) and outside all island training ranges
# (1–900 000) so eval dirs don't collide and prune_runs_dir never touches them.
export EVAL_SEED=$(( 950000 + ISLAND_ID ))

# Per-island comparison seeds (10 seeds, evenly spaced within island's training
# range). Different from gate seeds (999001–999100) and from other islands'
# seeds, so compare_populations never creates runs/ dirs outside own range.
# Guards allow test harnesses to set COMPARE_SEEDS="11111 22222" before sourcing
# and have it respected (bug fix: island worker was unconditionally overwriting).
_seed_range=$(( RUNS_SEED_MAX - RUNS_SEED_MIN + 1 ))
if [ -z "${COMPARE_SEEDS:-}" ]; then
    _seed_step=$(( _seed_range / 11 ))
    export COMPARE_SEEDS=""
    for _si in 1 2 3 4 5 6 7 8 9 10; do
        export COMPARE_SEEDS="${COMPARE_SEEDS}$(( RUNS_SEED_MIN + _si * _seed_step )) "
    done
    COMPARE_SEEDS="${COMPARE_SEEDS% }"
fi
# 100 seeds for full-arena comparison, evenly spaced in island's range.
if [ -z "${FULL_COMPARE_SEEDS:-}" ]; then
    export FULL_COMPARE_SEEDS=""
    for _si in $(seq 1 100); do
        export FULL_COMPARE_SEEDS="${FULL_COMPARE_SEEDS}$(( RUNS_SEED_MIN + _si * (_seed_range / 101) )) "
    done
    FULL_COMPARE_SEEDS="${FULL_COMPARE_SEEDS% }"
fi
# EVAL_SEEDS for multi-seed gap measurement: use per-island comparison seeds.
export EVAL_SEEDS="${EVAL_SEEDS:-$COMPARE_SEEDS}"
# Pre-screen seeds: same as comparison seeds (quick 10-seed check before lock).
export PRE_SCREEN_SEEDS="${PRE_SCREEN_SEEDS:-$COMPARE_SEEDS}"
unset _seed_range _si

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
    rm -f "${SKILLS_DIR}/skill_total_stagnation.txt"
    rm -f "${SKILLS_DIR}/full_arena_reached.txt"
    # New seed within this island's range to diverge from previous run.
    local time_offset=$(( $(date +%s) % 100000 ))
    SEED=$(( RUNS_SEED_MIN + time_offset ))
    echo "$SEED" > "$SEED_FILE"
    echo "[island ${ISLAND_ID}] $(stamp)  reset complete — new seed=${SEED}"
}

# ─── Hook: called after every skill training round ────────────────────────
# Tracks total saved improvements across ALL skills (not per-skill) so that
# an island grinding one hard skill while others improve is not mistakenly
# reset.  The per-skill round limit in select_skill handles individual skill
# rotation; this hook handles whole-island stagnation.

_get_total_saved_count() {
    local total=0
    for _sk in skill_movement skill_unstuck skill_pill_search \
               skill_ghost_evasion skill_ghost_hunt; do
        total=$(( total + $(cat "${SKILLS_DIR}/${_sk}/saved_count.txt" 2>/dev/null || echo 0) ))
    done
    echo "$total"
}

on_after_skill_round() {
    local skill="${1:-}"
    [ -n "$skill" ] || return 0

    local cur_total; cur_total=$(_get_total_saved_count)
    local sf="${SKILLS_DIR}/skill_total_stagnation.txt"
    # Format on disk: "stagnation_count:last_seen_total_saves"
    if [ -f "$sf" ]; then
        local rec; rec=$(cat "$sf")
        local stag_count; stag_count="${rec%%:*}"
        local prev_total; prev_total="${rec##*:}"
        if [ "$cur_total" != "$prev_total" ]; then
            echo "0:${cur_total}" > "$sf"
            echo "[island ${ISLAND_ID}] skill_total_stagnation reset (saves ${prev_total}→${cur_total})"
        else
            stag_count=$(( stag_count + 1 ))
            echo "${stag_count}:${cur_total}" > "$sf"
            # Dynamic limit: each stuck skill (gap above target, not yet at round
            # limit) needs up to SKILL_ROUND_LIMIT rounds before it can unblock
            # the full-arena transition.  Reset only after all stuck skills have
            # had their chance → threshold = max(15, N_not_done × SKILL_ROUND_LIMIT).
            local not_done; not_done=$(_count_skills_not_done)
            local stag_limit=$(( not_done * ${SKILL_ROUND_LIMIT:-10} ))
            [ "$stag_limit" -lt 15 ] && stag_limit=15
            echo "[island ${ISLAND_ID}] skill_total_stagnation=${stag_count}/${stag_limit} (not_done=${not_done} total_saves=${cur_total})"
            if [ "$stag_count" -ge "$stag_limit" ]; then
                echo "[island ${ISLAND_ID}] $(stamp)  no skill improved for ${stag_count} rounds (limit=${stag_limit}) — resetting island"
                reset_island
            fi
        fi
    else
        echo "0:${cur_total}" > "$sf"
    fi
}

# ─── Hook: called after every full_arena round ────────────────────────────
# Bug 6: accept pop_file arg from main loop for species count (not from best/).

on_after_full_arena_round() {
    local pop_file="${1:-}"
    # Use saved_count (incremented only when best/ is actually replaced) rather
    # than the measured score, which varies 94–178 for the same genome due to
    # randomness and would falsely reset the stagnation counter.
    local cur_count
    cur_count=$(cat "${SKILLS_DIR}/full_arena/saved_count.txt" 2>/dev/null || echo 0)

    if [ -f "$STAGNATION_BEST_FILE" ]; then
        local prev_count
        prev_count=$(cat "$STAGNATION_BEST_FILE")
        if [ "$cur_count" != "$prev_count" ]; then
            ISLAND_FA_STAGNATION=0
            echo "$cur_count" > "$STAGNATION_BEST_FILE"
        else
            ISLAND_FA_STAGNATION=$(( ISLAND_FA_STAGNATION + 1 ))
        fi
    else
        echo "$cur_count" > "$STAGNATION_BEST_FILE"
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
