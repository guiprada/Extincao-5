#!/usr/bin/env bash
# tools/train_staged.sh
#
# Staged curriculum training for Extincao-5 (b1 ANN mode), 3 stages:
#
#   Stage 1 — movement only (no ghosts, no pills)
#             fitness = visited_cells * 10 + cell_changes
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
# Checkpoints are written at EVERY player replacement to runs/<strategy>/<seed>/
# so a crash loses at most one player's worth of progress.  Resume the same
# stage by re-running with the same SEED after the crash — the script will
# find the existing checkpoint via --resume.
#
# Usage (from the project root):
#   bash tools/train_staged.sh [SEED]
#
# SEED defaults to the current Unix timestamp (different seed each run).
# To monitor: tail -f runs/neat_b1_stage1_movement/<SEED>/run.data
#
# Running as a service: see tools/extincao5-train.service

set -euo pipefail

SEED=${1:-$(date +%s)}
CANDS="training/candidates"
STAGE1_PLAYERS=3000
STAGE2_PLAYERS=2000
STAGE3_PLAYERS=2000

# Low-priority launcher (systemd also sets Nice/CPUSchedulingPolicy).
RUN="nice -n 19 ionice -c 3 luajit"

mkdir -p "$CANDS"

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
STAGE1_DIR="runs/neat_b1_stage1_movement/${SEED}"

run_stage 1 \
    --seed "$SEED" \
    --players "$STAGE1_PLAYERS" \
    --conf-file "tools/train_b1.conf" \
    --conf-file "tools/train_stage1.conf"

extract_best "${STAGE1_DIR}/population.lua" "${CANDS}/stage1"

# ============================================================
# Stage 2: ghost evasion — resume from stage 1 checkpoint
# ============================================================
STAGE2_DIR="runs/neat_b1_stage2_evasion/${SEED}"

run_stage 2 \
    --seed "$SEED" \
    --players "$STAGE2_PLAYERS" \
    --resume "$STAGE1_DIR" \
    --conf-file "tools/train_b1.conf" \
    --conf-file "tools/train_stage2.conf"

extract_best "${STAGE2_DIR}/population.lua" "${CANDS}/stage2"

# ============================================================
# Stage 3: full game — resume from stage 2 checkpoint
# ============================================================
STAGE3_DIR="runs/neat_b1_stage3_full/${SEED}"

run_stage 3 \
    --seed "$SEED" \
    --players "$STAGE3_PLAYERS" \
    --resume "$STAGE2_DIR" \
    --conf-file "tools/train_b1.conf" \
    --conf-file "tools/train_stage3.conf"

extract_best "${STAGE3_DIR}/population.lua" "${CANDS}/stage3"

# ============================================================
# Summary
# ============================================================
echo ""
echo "[train_staged] $(stamp)  all 3 stages complete  seed=${SEED}"
echo "[train_staged] candidates:"
ls -lh "${CANDS}/"
echo ""
echo "[train_staged] To promote a candidate:"
echo "  cp ${CANDS}/stage3/genome.json web/extinction/fixtures/<new_champion>/"
echo "  Then add it to CHAMPIONS in full_test.html and verify section 17 passes."
