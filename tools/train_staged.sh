#!/usr/bin/env bash
# tools/train_staged.sh
#
# Staged curriculum training for Extincao-5 (b1 ANN mode), 3 stages:
#
#   Stage 1 — movement only (no ghosts, no pills)
#             fitness = visited_cells * 10
#             3 000 player replacements  (~10–20 min headless)
#
#   Stage 2 — ghost evasion (4 ghosts, no pills)
#             fitness = lifetime * 3 + visited_cells * 10
#             2 000 player replacements  (~30–60 min headless)
#             Resumes from stage 1 checkpoint so the gene pool already
#             knows how to explore.
#
#   Stage 3 — full game (4 ghosts, 2 pills)
#             fitness = lifetime * 3 + visited_cells * 10 + pills * 50
#             2 000 player replacements  (~30–90 min headless)
#             Resumes from stage 2 checkpoint.
#
# After each stage the best genome is extracted to training/candidates/
# (never committed to git).  Candidates are NOT promoted automatically;
# promote manually by copying genome.json to web/extinction/fixtures/ and
# running full_test.html to verify section 17 passes without exception.
#
# Checkpoints are written every 50 player replacements (configurable via
# autoplayer_checkpoint_interval in tools/train_b1.conf) to
# runs/<strategy>/<seed>/.  A crash recovery re-runs the same seed — the
# script resumes the interrupted stage automatically.
#
# Seed persistence:
#   The active seed is stored in training/current_seed.txt.  On restart
#   the same seed is reused so an interrupted run continues exactly where
#   it left off.  When all 3 stages finish the seed file is removed and
#   the next invocation starts a fresh run.
#
# Usage (from the project root):
#   bash tools/train_staged.sh [SEED]
#
#   SEED defaults to the current Unix timestamp (different seed each run).
#   Pass an explicit SEED to force a specific run; this is also how the
#   systemd service resumes after restart (it passes no argument so the
#   seed file takes effect).
#
# To monitor: tail -f runs/neat_b1_stage1_movement/<SEED>/run.data
#
# Running as a service: see tools/extincao5-train.service

set -euo pipefail

CANDS="training/candidates"
SEED_FILE="training/current_seed.txt"

STAGE1_PLAYERS=3000
STAGE2_PLAYERS=2000
STAGE3_PLAYERS=2000

# Low-priority launcher (systemd also sets Nice/CPUSchedulingPolicy).
RUN="nice -n 19 ionice -c 3 luajit"

mkdir -p "$CANDS" "$(dirname "$SEED_FILE")"

# ---- Seed resolution ----
# If the caller provided an explicit seed use it (and persist it).
# Otherwise resume the seed in current_seed.txt or start a fresh one.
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

# ---- Completion detection ----
# A "done" file is written by this script when each stage finishes
# successfully.  On restart we skip already-completed stages.
STAGE1_DONE_FLAG="${STAGE1_DIR}/done"
STAGE2_DONE_FLAG="${STAGE2_DIR}/done"
STAGE3_DONE_FLAG="${STAGE3_DIR}/done"

stamp() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

run_stage() {
    local n="$1"; shift
    echo "[train_staged] $(stamp)  stage ${n}: starting"
    $RUN run_headless.lua "$@"
    echo "[train_staged] $(stamp)  stage ${n}: done"
}

extract_best() {
    local pop_path="$1"
    local out_dir="$2"
    mkdir -p "$out_dir"
    luajit tools/export_genome.lua "$pop_path" "$out_dir" 50
    echo "[train_staged] best genome → ${out_dir}/genome.json"
}

# ============================================================
# Stage 1: movement only
# ============================================================
if [ -f "$STAGE1_DONE_FLAG" ]; then
    echo "[train_staged] $(stamp)  stage 1: already complete — skipping"
else
    if [ -f "${STAGE1_DIR}/population.lua" ]; then
        # Crash recovery: resume within stage 1 (keep history, keep gene pool).
        echo "[train_staged] $(stamp)  stage 1: found checkpoint — resuming"
        run_stage 1 \
            --seed "$SEED" \
            --players "$STAGE1_PLAYERS" \
            --resume "$STAGE1_DIR" \
            --conf-file "tools/train_b1.conf" \
            --conf-file "tools/train_stage1.conf"
    else
        run_stage 1 \
            --seed "$SEED" \
            --players "$STAGE1_PLAYERS" \
            --conf-file "tools/train_b1.conf" \
            --conf-file "tools/train_stage1.conf"
    fi
    touch "$STAGE1_DONE_FLAG"
    extract_best "${STAGE1_DIR}/population.lua" "${CANDS}/stage1"
fi

# ============================================================
# Stage 2: ghost evasion — resume from stage 1 checkpoint
# ============================================================
if [ -f "$STAGE2_DONE_FLAG" ]; then
    echo "[train_staged] $(stamp)  stage 2: already complete — skipping"
else
    if [ -f "${STAGE2_DIR}/population.lua" ]; then
        # Crash recovery within stage 2 (history already cleared at first start).
        # Still suppress random-init so restored genomes are not discarded.
        echo "[train_staged] $(stamp)  stage 2: found checkpoint — resuming"
        run_stage 2 \
            --seed "$SEED" \
            --players "$STAGE2_PLAYERS" \
            --resume "$STAGE2_DIR" \
            --conf autoplayer_initial_random_population_size=0 \
            --conf-file "tools/train_b1.conf" \
            --conf-file "tools/train_stage2.conf"
    else
        # First start of stage 2: load stage 1 genes, clear fitness history.
        run_stage 2 \
            --seed "$SEED" \
            --players "$STAGE2_PLAYERS" \
            --resume "$STAGE1_DIR" \
            --clear-history \
            --conf autoplayer_initial_random_population_size=0 \
            --conf-file "tools/train_b1.conf" \
            --conf-file "tools/train_stage2.conf"
    fi
    touch "$STAGE2_DONE_FLAG"
    extract_best "${STAGE2_DIR}/population.lua" "${CANDS}/stage2"
fi

# ============================================================
# Stage 3: full game — resume from stage 2 checkpoint
# ============================================================
if [ -f "$STAGE3_DONE_FLAG" ]; then
    echo "[train_staged] $(stamp)  stage 3: already complete — skipping"
else
    if [ -f "${STAGE3_DIR}/population.lua" ]; then
        echo "[train_staged] $(stamp)  stage 3: found checkpoint — resuming"
        run_stage 3 \
            --seed "$SEED" \
            --players "$STAGE3_PLAYERS" \
            --resume "$STAGE3_DIR" \
            --conf autoplayer_initial_random_population_size=0 \
            --conf-file "tools/train_b1.conf" \
            --conf-file "tools/train_stage3.conf"
    else
        run_stage 3 \
            --seed "$SEED" \
            --players "$STAGE3_PLAYERS" \
            --resume "$STAGE2_DIR" \
            --clear-history \
            --conf autoplayer_initial_random_population_size=0 \
            --conf-file "tools/train_b1.conf" \
            --conf-file "tools/train_stage3.conf"
    fi
    touch "$STAGE3_DONE_FLAG"
    extract_best "${STAGE3_DIR}/population.lua" "${CANDS}/stage3"
fi

# ============================================================
# Summary — remove seed file so next invocation starts fresh
# ============================================================
rm -f "$SEED_FILE"

echo ""
echo "[train_staged] $(stamp)  all 3 stages complete  seed=${SEED}"
echo "[train_staged] candidates:"
ls -lh "${CANDS}/"
echo ""
echo "[train_staged] To promote a candidate:"
echo "  cp ${CANDS}/stage3/genome.json web/extinction/fixtures/<new_champion>/"
echo "  Then add it to CHAMPIONS in full_test.html and verify section 17 passes."
