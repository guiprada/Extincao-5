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

# COMPARE_SEEDS: 10 seeds in a dedicated per-island block outside all training
# ranges (1–900000) and outside the publish gate (999001–999100).  Placing
# seeds inside the training range caused compare_populations to delete the
# just-trained round directory when a comparison seed matched a training seed.
#   Island 1: 900001–900010
#   Island 2: 900011–900020
#   Island 3: 900021–900030
# Guards allow test harnesses to set COMPARE_SEEDS="11111 22222" before sourcing.
if [ -z "${COMPARE_SEEDS:-}" ]; then
    _cs_base=$(( 900000 + (ISLAND_ID - 1) * 10 ))
    export COMPARE_SEEDS=""
    for _si in 1 2 3 4 5 6 7 8 9 10; do
        COMPARE_SEEDS="${COMPARE_SEEDS}$(( _cs_base + _si )) "
    done
    COMPARE_SEEDS="${COMPARE_SEEDS% }"
fi
# FULL_COMPARE_SEEDS: 100 seeds in a dedicated per-island block.
#   Island 1: 900101–900200
#   Island 2: 900201–900300
#   Island 3: 900301–900400
if [ -z "${FULL_COMPARE_SEEDS:-}" ]; then
    _fcs_base=$(( 900100 + (ISLAND_ID - 1) * 100 ))
    export FULL_COMPARE_SEEDS=""
    for _si in $(seq 1 100); do
        FULL_COMPARE_SEEDS="${FULL_COMPARE_SEEDS}$(( _fcs_base + _si )) "
    done
    FULL_COMPARE_SEEDS="${FULL_COMPARE_SEEDS% }"
fi
# EVAL_SEEDS for multi-seed gap measurement: use per-island comparison seeds.
export EVAL_SEEDS="${EVAL_SEEDS:-$COMPARE_SEEDS}"
# Pre-screen seeds: same as comparison seeds (quick 10-seed check before lock).
export PRE_SCREEN_SEEDS="${PRE_SCREEN_SEEDS:-$COMPARE_SEEDS}"
unset _cs_base _fcs_base _si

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
source "$(dirname "${BASH_SOURCE[0]}")/train_skills.sh"

# ─── Helper: archive best genomes before resetting island ──────────────────

_archive_before_reset() {
    local ts; ts=$(date +"%Y%m%d_%H%M%S")
    local arc_dir; arc_dir="$(dirname "${SKILLS_DIR}")/island_${ISLAND_ID}_archive/${ts}_fa_stag${ISLAND_FA_STAGNATION}"
    mkdir -p "$arc_dir"
    local saved=0
    for _ask in full_arena skill_movement skill_unstuck skill_pill_search \
                skill_ghost_evasion skill_ghost_hunt; do
        if [ -f "${SKILLS_DIR}/${_ask}/best/population.lua" ]; then
            cp -r "${SKILLS_DIR}/${_ask}/best" "${arc_dir}/${_ask}_best"
            saved=$(( saved + 1 ))
        fi
    done
    printf "fa_stagnation=%s\ntimestamp=%s\n" "$ISLAND_FA_STAGNATION" "$ts" \
        > "${arc_dir}/note.txt"
    echo "[island ${ISLAND_ID}] $(stamp)  archived ${saved} best dir(s) → ${arc_dir}"
}

# ─── Helper: reset this island to a fresh random population ───────────────

reset_island() {
    _archive_before_reset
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
            local not_done; not_done=$(_count_skills_not_done)
            echo "[island ${ISLAND_ID}] skill_total_stagnation=${stag_count} (not_done=${not_done} total_saves=${cur_total})"
            # No reset during the skill phase: the round limit guarantees every
            # stuck skill (above target, under limit) will exhaust its budget;
            # is_all_ready then advances the island to full_arena without a reset.
            # Stagnation reset for genuine stuck loops is handled exclusively by
            # on_after_full_arena_round (saved_count-based, as before).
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

# ─── Source guard ─────────────────────────────────────────────────────────
# When sourced (not invoked directly) return here so tests can call
# on_after_skill_round / on_after_full_arena_round without starting training.
[[ "${BASH_SOURCE[0]}" != "${0}" ]] && return 0 2>/dev/null

run_main_loop
