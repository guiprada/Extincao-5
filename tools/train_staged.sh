#!/usr/bin/env bash
# tools/train_staged.sh
#
# Staged curriculum training for Extincao-5 (b1 ANN mode), 3 stages:
#
#   Stage 1 — movement only (no ghosts, no pills)
#             fitness = visited_cells * 10
#             30 000 player replacements
#
#   Stage 2 — ghost evasion (4 ghosts, no pills)
#             fitness = lifetime * 150 + visited_cells * 10
#             20 000 player replacements
#             Resumes from stage 1 checkpoint so the gene pool already
#             knows how to explore.
#
#   Stage 3 — full game (4 ghosts, 2 pills)
#             fitness = lifetime * 150 + visited_cells * 10 + pills * 50
#             20 000 player replacements
#             Resumes from stage 2 checkpoint.
#
# After each stage the best genome is extracted to training/candidates/.
# The best-ever genome for each stage is kept in
# training/candidates/stage{N}/best/ and updated only when the new run
# produces a higher fitness.  Candidates are NOT promoted automatically;
# promote by copying genome.json to web/extinction/fixtures/ and running
# full_test.html to verify section 17 passes.
#
# Checkpoints are written every 50 player replacements.  Old run directories
# are pruned after each full run (keeping the last 3 completed seeds per
# strategy).  A startup disk check warns and prunes if free space is low.
#
# Seed persistence:
#   The active seed is stored in training/current_seed.txt.  On restart
#   the same seed is reused so an interrupted run continues exactly where
#   it left off.  The file is removed when all 3 stages finish so the next
#   invocation starts a fresh run.
#
# Resume semantics:
#   - Within a stage (crash recovery): resumes from the last checkpoint and
#     runs ONLY the remaining lives (target - completed), never overshooting.
#   - Cross-stage: clears fitness history and skips random_init.
#
# Usage (from the project root):
#   bash tools/train_staged.sh [SEED]
#
# Running as a service: see tools/extincao5-train.service

set -euo pipefail

CANDS="training/candidates"
SEED_FILE="training/current_seed.txt"

STAGE1_PLAYERS=30000
STAGE2_PLAYERS=20000
STAGE3_PLAYERS=20000
KEEP_RUNS=3

RUN="nice -n 19 ionice -c 3 luajit"

mkdir -p "$CANDS" "$(dirname "$SEED_FILE")"

# ---- Seed resolution ----
if [[ $# -ge 1 && "$1" =~ ^[0-9]+$ ]]; then
    SEED="$1"
    echo "$SEED" > "$SEED_FILE"
    echo "[train_staged] using explicit seed ${SEED}"
elif [ -f "$SEED_FILE" ]; then
    SEED=$(cat "$SEED_FILE")
    echo "[train_staged] resuming seed ${SEED} from ${SEED_FILE}"
else
    SEED=$(date +%s)
    echo "$SEED" > "$SEED_FILE"
    echo "[train_staged] new seed ${SEED}"
fi

STAGE1_DIR="runs/neat_b1_stage1_movement/${SEED}"
STAGE2_DIR="runs/neat_b1_stage2_evasion/${SEED}"
STAGE3_DIR="runs/neat_b1_stage3_full/${SEED}"

STAGE1_DONE_FLAG="${STAGE1_DIR}/done"
STAGE2_DONE_FLAG="${STAGE2_DIR}/done"
STAGE3_DONE_FLAG="${STAGE3_DIR}/done"

stamp() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

# ---- Disk management ----

# Echoes the life-count stored in a population.lua checkpoint.
read_pop_count() {
    local pop_file="$1/population.lua"
    if [ -f "$pop_file" ]; then
        luajit -e "
local ok, d = pcall(loadfile, '${pop_file}')
if ok then d = d() end
io.write(tostring((d and d.count) or 0))
" 2>/dev/null || echo 0
    else
        echo 0
    fi
}

# Removes completed-run directories beyond the KEEP_RUNS most recent seeds.
prune_old_runs() {
    local strategy
    for strategy in runs/neat_b1_stage1_movement runs/neat_b1_stage2_evasion runs/neat_b1_stage3_full; do
        [ -d "$strategy" ] || continue
        local done_seeds=()
        local f
        for f in "$strategy"/*/done; do
            [ -f "$f" ] && done_seeds+=("$(basename "$(dirname "$f")")")
        done
        [ ${#done_seeds[@]} -eq 0 ] && continue
        IFS=$'\n' sorted_ds=($(printf '%s\n' "${done_seeds[@]}" | sort -n)); unset IFS
        local to_rm=$(( ${#sorted_ds[@]} - KEEP_RUNS ))
        local i
        for ((i=0; i<to_rm; i++)); do
            local old_seed="${sorted_ds[$i]}"
            echo "[train_staged] pruning old run: ${strategy}/${old_seed}"
            rm -rf "${strategy:?}/${old_seed:?}"
        done
    done
}

check_disk_space() {
    local min_mb=400
    local avail
    avail=$(df -m . | awk 'NR==2 {print $4}')
    if [ "$avail" -lt "$min_mb" ]; then
        echo "[train_staged] WARNING: only ${avail}MB free (< ${min_mb}MB) — pruning old runs" >&2
        prune_old_runs
        avail=$(df -m . | awk 'NR==2 {print $4}')
        if [ "$avail" -lt "$min_mb" ]; then
            echo "[train_staged] ERROR: still < ${min_mb}MB free after pruning — aborting" >&2
            exit 1
        fi
        echo "[train_staged] after pruning: ${avail}MB free" >&2
    fi
}

check_disk_space

# ---- Training helpers ----

run_stage() {
    local n="$1"; shift
    echo "[train_staged] $(stamp)  stage ${n}: starting"
    $RUN run_headless.lua "$@"
    echo "[train_staged] $(stamp)  stage ${n}: done"
}

# Evaluate the top 50 genomes from a checkpoint for 500 lives each,
# then keep the best-scoring genome in best/.
# Usage: eval_and_keep_best <pop.lua> <base_dir> [--conf-file ...] ...
eval_and_keep_best() {
    local pop_path="$1"
    local base_dir="$2"
    shift 2
    # Remaining args are --conf-file / --conf flags forwarded to eval_top.lua.

    local tmp_dir="${base_dir}/eval_$$"
    mkdir -p "$tmp_dir"

    local output
    output=$(luajit tools/eval_top.lua "$pop_path" 50 500 "$tmp_dir" "$@" 2>&1)
    echo "$output"

    # Parse the eval fitness line: "[eval_top] best  eval_fitness=<f>  ..."
    local fitness
    fitness=$(printf '%s\n' "$output" \
        | grep '\[eval_top\] best' \
        | sed 's/.*eval_fitness=\([0-9.]*\).*/\1/')
    fitness="${fitness:-0}"

    # score.txt is written by eval_top.lua; write it again in case parsing failed.
    if [ ! -f "${tmp_dir}/score.txt" ]; then
        echo "$fitness" > "${tmp_dir}/score.txt"
    fi

    echo "[train_staged] candidate  eval_fitness=${fitness}  seed=${SEED}"

    local best_dir="${base_dir}/best"
    local best_score
    best_score=$(cat "${best_dir}/score.txt" 2>/dev/null || echo "-1")

    if awk "BEGIN { exit !($fitness > $best_score) }"; then
        echo "[train_staged] new best (${fitness} > ${best_score}) → ${best_dir}/"
        rm -rf "$best_dir"
        mv "$tmp_dir" "$best_dir"
    else
        echo "[train_staged] keeping previous best (${best_score} >= ${fitness})"
        rm -rf "$tmp_dir"
    fi
}

# ============================================================
# Stage 1: movement only
# ============================================================
if [ -f "$STAGE1_DONE_FLAG" ]; then
    echo "[train_staged] $(stamp)  stage 1: already complete — skipping"
else
    if [ -f "${STAGE1_DIR}/population.lua" ]; then
        # Crash recovery: run only the remaining lives.
        S1_DONE=$(read_pop_count "$STAGE1_DIR")
        S1_REM=$(( STAGE1_PLAYERS - S1_DONE ))
        if [ "$S1_REM" -le 0 ]; then
            echo "[train_staged] stage 1 already has ${S1_DONE} lives — skipping re-run"
        else
            echo "[train_staged] $(stamp)  stage 1: checkpoint has ${S1_DONE} lives — running ${S1_REM} more"
            run_stage 1 \
                --seed "$SEED" \
                --players "$S1_REM" \
                --resume "$STAGE1_DIR" \
                --conf autoplayer_initial_random_population_size=0 \
                --conf-file "tools/train_b1.conf" \
                --conf-file "tools/train_stage1.conf"
        fi
    else
        run_stage 1 \
            --seed "$SEED" \
            --players "$STAGE1_PLAYERS" \
            --conf-file "tools/train_b1.conf" \
            --conf-file "tools/train_stage1.conf"
    fi
    eval_and_keep_best "${STAGE1_DIR}/population.lua" "${CANDS}/stage1" \
        --conf-file "tools/train_b1.conf" \
        --conf-file "tools/train_stage1.conf"
    touch "$STAGE1_DONE_FLAG"
fi

# ============================================================
# Stage 2: ghost evasion — resume from stage 1 checkpoint
# ============================================================
if [ -f "$STAGE2_DONE_FLAG" ]; then
    echo "[train_staged] $(stamp)  stage 2: already complete — skipping"
else
    mkdir -p "$STAGE2_DIR"
    if [ -f "${STAGE2_DIR}/population.lua" ]; then
        # Crash recovery within stage 2 (history already cleared at first start).
        S2_START=$(cat "${STAGE2_DIR}/offset.txt" 2>/dev/null || echo 0)
        S2_DONE=$(read_pop_count "$STAGE2_DIR")
        S2_REM=$(( STAGE2_PLAYERS - (S2_DONE - S2_START) ))
        echo "[train_staged] $(stamp)  stage 2: checkpoint (${S2_DONE} lives, ${S2_REM} remaining)"
        run_stage 2 \
            --seed "$SEED" \
            --players "$S2_REM" \
            --resume "$STAGE2_DIR" \
            --conf autoplayer_initial_random_population_size=0 \
            --conf-file "tools/train_b1.conf" \
            --conf-file "tools/train_stage2.conf"
    else
        # First start of stage 2: load stage 1 genes, clear fitness history.
        S1_COUNT=$(read_pop_count "$STAGE1_DIR")
        echo "$S1_COUNT" > "${STAGE2_DIR}/offset.txt"
        run_stage 2 \
            --seed "$SEED" \
            --players "$STAGE2_PLAYERS" \
            --resume "$STAGE1_DIR" \
            --clear-history \
            --conf autoplayer_initial_random_population_size=0 \
            --conf-file "tools/train_b1.conf" \
            --conf-file "tools/train_stage2.conf"
    fi
    eval_and_keep_best "${STAGE2_DIR}/population.lua" "${CANDS}/stage2" \
        --conf-file "tools/train_b1.conf" \
        --conf-file "tools/train_stage2.conf"
    touch "$STAGE2_DONE_FLAG"
fi

# ============================================================
# Stage 3: full game — resume from stage 2 checkpoint
# ============================================================
if [ -f "$STAGE3_DONE_FLAG" ]; then
    echo "[train_staged] $(stamp)  stage 3: already complete — skipping"
else
    mkdir -p "$STAGE3_DIR"
    if [ -f "${STAGE3_DIR}/population.lua" ]; then
        S3_START=$(cat "${STAGE3_DIR}/offset.txt" 2>/dev/null || echo 0)
        S3_DONE=$(read_pop_count "$STAGE3_DIR")
        S3_REM=$(( STAGE3_PLAYERS - (S3_DONE - S3_START) ))
        echo "[train_staged] $(stamp)  stage 3: checkpoint (${S3_DONE} lives, ${S3_REM} remaining)"
        run_stage 3 \
            --seed "$SEED" \
            --players "$S3_REM" \
            --resume "$STAGE3_DIR" \
            --conf autoplayer_initial_random_population_size=0 \
            --conf-file "tools/train_b1.conf" \
            --conf-file "tools/train_stage3.conf"
    else
        S2_COUNT=$(read_pop_count "$STAGE2_DIR")
        echo "$S2_COUNT" > "${STAGE3_DIR}/offset.txt"
        run_stage 3 \
            --seed "$SEED" \
            --players "$STAGE3_PLAYERS" \
            --resume "$STAGE2_DIR" \
            --clear-history \
            --conf autoplayer_initial_random_population_size=0 \
            --conf-file "tools/train_b1.conf" \
            --conf-file "tools/train_stage3.conf"
    fi
    eval_and_keep_best "${STAGE3_DIR}/population.lua" "${CANDS}/stage3" \
        --conf-file "tools/train_b1.conf" \
        --conf-file "tools/train_stage3.conf"
    touch "$STAGE3_DONE_FLAG"
fi

# ============================================================
# Summary — remove seed file, prune old runs
# ============================================================
rm -f "$SEED_FILE"
prune_old_runs

echo ""
echo "[train_staged] $(stamp)  all 3 stages complete  seed=${SEED}"
echo "[train_staged] best candidates:"
for n in 1 2 3; do
    BEST_SCORE=$(cat "${CANDS}/stage${n}/best/score.txt" 2>/dev/null || echo "none")
    echo "  stage ${n}: fitness=${BEST_SCORE}  ${CANDS}/stage${n}/best/"
done
echo ""
echo "[train_staged] To promote a candidate:"
echo "  cp ${CANDS}/stage3/best/genome.json web/extinction/fixtures/<new_champion>/"
echo "  cp ${CANDS}/stage3/best/vectors.json web/extinction/fixtures/<new_champion>/"
echo "  Then add it to CHAMPIONS in full_test.html and verify section 17 passes."
