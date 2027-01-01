#!/usr/bin/env bash
# tools/train_skills.sh
#
# Autonomous skill-based NEAT training loop for Extincao-5.
#
# ─── Overview ──────────────────────────────────────────────────────────────
#
# Five skills, each with its own population.  On every iteration the loop
# picks the skill with the highest gap and trains it.  When all five gaps
# drop below GAP_THRESHOLD the loop runs one full-arena stage3 round.
#
# Skills (training arenas)
# ────────────────────────
#  skill_movement      0 ghosts 0 pills   fitness: stage1_movement
#  skill_unstuck       0 ghosts 0 pills   fitness: skill_unstuck
#  skill_pill_search   0 ghosts 2 pills   fitness: skill_pill_search
#  skill_ghost_evasion 4 ghosts 0 pills   fitness: stage2_evasion
#  skill_ghost_hunt    4 ghosts 2 pills   fitness: skill_ghost_hunt
#
# Gap formulas — all in [0, 1]; 0 = matches specialist, 1 = much worse.
# Computed from per-life metrics emitted by eval_top.lua (skill-specific arena):
#  skill_movement:      max(0, 1 − cells_per_life   / 30)
#  skill_unstuck:       max(0, 1 − cells_per_life   / 25)  — cells beats oscillation
#  skill_pill_search:   max(0, 1 − pills_per_life   / 1.0)
#  skill_ghost_evasion: max(0, 1 − avg_lifetime_s   / 2.504)
#  skill_ghost_hunt:    max(0, 1 − ghosts_per_life  / 1.0)
#
# Full-arena criterion: all 5 gaps < GAP_THRESHOLD (default 0.30).
#
# Ranking eval (all skills): uses the full game config (stage3: 4 ghosts + 2
# pills) so every ranking entry is comparable with the other specialists.
#
# Auto-publish flow (after each round that improves the best)
# ────────────────────────────────────────────────────────────
#  1. eval_top.lua: EVAL_TOP_N genomes x EVAL_LIVES lives, FULL GAME config.
#  2. Copy genome to web/extinction/champions/b1_<skill>/.
#  3. update_ranking.py: upsert entry in ranking.json.
#  4. Run three browser pages via tools/anntest.sh (gate).
#  5. If pass: copy to portal, run ~/portal/scripts/deploy_extinction.sh.
#  6. If fail: roll back ranking.json and champion dir so next publish is clean.
#
# NEVER writes champion/genome.json — that is local's exclusive right.
#
# Usage
# ─────
#   bash tools/train_skills.sh          # loops forever; seeds from state file
#   bash tools/train_skills.sh SEED     # start with specific seed
#   MAX_ROUNDS=N bash tools/train_skills.sh   # run N rounds then exit (for tests)
#
# Env overrides (for test isolation)
# ───────────────────────────────────
#   SKILLS_DIR=/tmp/x       — override default training/skills/
#   STATE_FILE=/tmp/y       — override default web/extinction/skill_status.json
#   SEED_FILE=/tmp/z        — override default training/skills_seed.txt
#   NO_PUBLISH=1            — skip publish_best entirely (for smoke tests)
#   SEED_GENOME_PATH=<path> — bootstrap each skill's best/ from this genome.json
#   COMPARE_SEEDS="1 2 …"  — fixed seed list for skill comparison (default: 10 pi-digit seeds)
#   COMPARE_SEEDS_LIVES=N   — lives per seed per population (default 30)
#   COMPARE_MARGIN=0.07     — fractional improvement required to update (default 7%)
#   COMPARE_TOP_N=5         — candidates evaluated per seed (default 5)
#   FULL_COMPARE_SEEDS=…    — seed list for full-game comparison (default: 100 seeds)
#   FULL_COMPARE_MARGIN=0.1 — margin for full-game comparison (default 10%)
#
# Service: see tools/extincao5-skills.service

set -euo pipefail

# ─── Locate luajit ────────────────────────────────────────────────────────
# On Extincao-5-local, luajit is installed system-wide.
# In development / cloud environments it lives at ./lua/luajit; add it if
# the system version is not found so that all luajit calls work uniformly.
if ! command -v luajit &>/dev/null; then
    if [ -x "lua/luajit" ]; then
        export PATH="$(pwd)/lua:$PATH"
    else
        echo "[train_skills] ERROR: luajit not found — install it or add ./lua to PATH" >&2
        exit 1
    fi
fi

# ─── Constants ────────────────────────────────────────────────────────────
# SKILLS_DIR and STATE_FILE can be overridden by env for test isolation.
SKILLS_DIR="${SKILLS_DIR:-training/skills}"
STATE_FILE="${STATE_FILE:-web/extinction/skill_status.json}"
RANKING="web/extinction/champions/ranking.json"
PORTAL_WEB="${HOME}/portal/web/extinction"
DEPLOY_SCRIPT="${HOME}/portal/scripts/deploy_extinction.sh"
MIN_DISK_MB=400
KEEP_SKILL_RUNS=3   # directories to keep per skill under SKILLS_DIR/<skill>/
KEEP_NEAT_RUNS=3    # directories to keep per strategy under runs/neat_b1_*/
BUDGET_PER_SKILL=${BUDGET_PER_SKILL:-5000}
EVAL_TOP_N=10
EVAL_LIVES=500
EVAL_QUICK_N=5      # used by eval_skill() for gap estimation
EVAL_QUICK_LIVES=50
GAP_THRESHOLD="0.30"
MAX_ROUNDS=${MAX_ROUNDS:-0}  # 0 = run forever; > 0 = limit for tests
NO_PUBLISH="${NO_PUBLISH:-}" # set to any non-empty value to skip publish

# Fixed-seed comparison.  Both old and new populations are evaluated under each
# seed so ghost/pill starting positions are identical, making the score
# difference purely a function of genome quality.
# COMPARE_TOP_N   — candidates evaluated per seed (top N by training_fitness).
# COMPARE_MARGIN  — minimum fractional improvement required to update best/.
# FULL_COMPARE_*  — same but for full-game comparison (100 seeds, 10% margin).
COMPARE_SEEDS="${COMPARE_SEEDS:-31415 92653 58979 32384 62643 38327 95028 84197 16939 93751}"
COMPARE_SEEDS_LIVES="${COMPARE_SEEDS_LIVES:-30}"
# 2% margin: with 10-seed averaging, measurement noise is low enough that a
# genuine 2% gain is real; the previous 7% margin blocked improvements in
# skill_pill_search for 51 rounds (best gain ~4%).
COMPARE_MARGIN="${COMPARE_MARGIN:-0.02}"
COMPARE_TOP_N="${COMPARE_TOP_N:-5}"
# Full-game comparison uses more seeds; margin also set to 2% to match skills.
# Site publish gate is unaffected (PUB_GATE_MARGIN stays 10%).
FULL_COMPARE_SEEDS="${FULL_COMPARE_SEEDS:-31415 92653 58979 32384 62643 38327 95028 84197 16939 93751 27182 81828 45904 52353 60287 47135 26624 97757 24709 36999 14142 13562 37309 50488 16880 72420 96980 78569 67187 53769 16180 33988 74989 48482 45860 83432 11706 79821 48086 51328 10001 20003 30007 40009 50011 60013 70019 80021 90023 10027 11111 22222 33333 44444 55555 66666 77777 88888 99999 12121 13579 24680 31231 42342 53453 64564 75675 86786 97897 10010 11223 34455 56677 78899 90122 23344 45566 67788 89900 10234 15926 53589 79323 84626 43383 27950 28841 97169 93937 51058 20971 93091 48095 50582 23172 53594 81280 48111 74502 84102}"
FULL_COMPARE_MARGIN="${FULL_COMPARE_MARGIN:-0.02}"
# Per-skill round limit: after this many consecutive unsaved rounds on a skill,
# select_skill skips it and trains the next-highest-gap skill instead.
# Prevents an island from being deleted while actually making slow progress.
# Set to 0 to disable rotation (falls back to gap-only selection).
SKILL_ROUND_LIMIT="${SKILL_ROUND_LIMIT:-10}"
# Publish gate: use the full 100-seed pi-digits set and 10% margin.
# This makes it ~100x harder to pass by luck compared to 10-seed/7%.
# Gate seeds are in a dedicated range (999001–999100) outside all island training
# ranges (1–900 000) so prune_runs_dir never touches them while they are live.
# They do NOT overlap with the per-island COMPARE_SEEDS, eliminating the ~12 %
# false-pass rate that occurred when the same 10 seeds were used for both.
PUB_GATE_SEEDS="${PUB_GATE_SEEDS:-999001 999002 999003 999004 999005 999006 999007 999008 999009 999010 999011 999012 999013 999014 999015 999016 999017 999018 999019 999020 999021 999022 999023 999024 999025 999026 999027 999028 999029 999030 999031 999032 999033 999034 999035 999036 999037 999038 999039 999040 999041 999042 999043 999044 999045 999046 999047 999048 999049 999050 999051 999052 999053 999054 999055 999056 999057 999058 999059 999060 999061 999062 999063 999064 999065 999066 999067 999068 999069 999070 999071 999072 999073 999074 999075 999076 999077 999078 999079 999080 999081 999082 999083 999084 999085 999086 999087 999088 999089 999090 999091 999092 999093 999094 999095 999096 999097 999098 999099 999100}"
PUB_GATE_MARGIN="${PUB_GATE_MARGIN:-0.10}"
PUB_GATE_LIVES="${PUB_GATE_LIVES:-$COMPARE_SEEDS_LIVES}"
# Publish lock: serialise concurrent island workers around ranking.json writes.
PUBLISH_LOCK="${PUBLISH_LOCK:-/tmp/extincao5_publish.lock}"
COMPARE_LAST_NEW_MEAN="0"   # written by compare_populations, read by callers
COMPARE_BEST_GENOME=""      # path to chosen genome.json; set by compare_populations on success
# File used to pass genome path out of _eval_rank subshell ($() cannot set globals).
# Stored in SKILLS_DIR (not /tmp) so systemd TERM stops do not leave stale
# files behind (systemd cleans SKILLS_DIR on restart; /tmp is not cleaned).
COMPARE_EVAL_GENOME_FILE="${SKILLS_DIR}/extincao5_ceg_${$}.txt"
trap 'rm -f "$COMPARE_EVAL_GENOME_FILE" 2>/dev/null' EXIT

# Fix 1: Optional genome.json to bootstrap each skill's best/ directory from.
# When set and best/ doesn't exist, genome_to_pop.lua converts it to a minimal
# population.lua so training starts from a known-good genome (s22) instead of
# a random network.
SEED_GENOME_PATH="${SEED_GENOME_PATH:-}"

# Reference specialist targets for gap calculations (skill-specific arenas).
SPEC_MOVEMENT_CELLS="30"      # cells/life target for no-ghost arena
SPEC_UNSTUCK_CELLS="25"       # cells/life target (oscillation fix — unique cells)
SPEC_GHOST_LIFETIME="0.35"    # specialist arena has no pills; gap<0.30 needs 0.245s
SPEC_PILL_PER_LIFE="0.70"     # no-ghost arena; gap<0.30 needs 0.49/life
SPEC_GHOST_PER_LIFE="1.0"     # ghosts/life target for ghost-hunt arena

# Full game config used for ranking evals (consistent with specialists).
FULL_EVAL_CONFS="--conf-file tools/train_b1.conf --conf-file tools/train_stage3.conf"

RUN="nice -n 19 ionice -c 3 luajit"
# Lua hardcodes runs/ as the output root, so RUNS_BASE must stay "runs".
# Per-island isolation comes from non-overlapping seed ranges: each island only
# prunes seed dirs within its own range (RUNS_SEED_MIN..RUNS_SEED_MAX), so
# concurrent islands never delete each other's active training directories.
RUNS_BASE="${RUNS_BASE:-runs}"
RUNS_SEED_MIN="${RUNS_SEED_MIN:-0}"
RUNS_SEED_MAX="${RUNS_SEED_MAX:-999999}"
# Fixed seed for unseeded eval calls (gap estimation, ranking eval).
# Each island worker overrides this to a unique value (950001, 950002, 950003)
# so concurrent islands never create the same eval dir. Output is deleted
# immediately after use to prevent disk accumulation (timestamp-dir leak).
EVAL_SEED="${EVAL_SEED:-950000}"
# EVAL_SEEDS: list of seeds for multi-seed gap measurement (eval_skill).
# Defaults to single EVAL_SEED in standalone mode; island workers override
# this to their per-island COMPARE_SEEDS for 10-seed averaging.
EVAL_SEEDS="${EVAL_SEEDS:-$EVAL_SEED}"

mkdir -p "$SKILLS_DIR" "$(dirname "$STATE_FILE")" "$(dirname "$RANKING")"
mkdir -p "${SKILLS_DIR}/full_arena"
for SK in skill_movement skill_unstuck skill_pill_search \
          skill_ghost_evasion skill_ghost_hunt; do
    mkdir -p "${SKILLS_DIR}/${SK}"
done

# ─── Helpers ──────────────────────────────────────────────────────────────
stamp() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }
float_lt() { awk "BEGIN { exit !($1 < $2) }"; }
float_gt() { awk "BEGIN { exit !($1 > $2) }"; }

# ─── Seed ─────────────────────────────────────────────────────────────────
SEED_FILE="${SEED_FILE:-training/skills_seed.txt}"
if [[ $# -ge 1 && "$1" =~ ^[0-9]+$ ]]; then
    SEED="$1"; echo "$SEED" > "$SEED_FILE"
elif [ -f "$SEED_FILE" ]; then
    SEED=$(cat "$SEED_FILE")
else
    SEED=$(date +%s); echo "$SEED" > "$SEED_FILE"
fi
echo "[train_skills] $(stamp)  seed=${SEED}"

# ─── Per-skill state (plain files) ────────────────────────────────────────
get_gap()   { cat "${SKILLS_DIR}/${1}/gap.txt"          2>/dev/null || echo "1.0"; }
get_rounds(){ cat "${SKILLS_DIR}/${1}/rounds.txt"       2>/dev/null || echo "0";   }
get_best()  { cat "${SKILLS_DIR}/${1}/best_fitness.txt" 2>/dev/null || echo "-1";  }

set_gap()   { echo "$2" > "${SKILLS_DIR}/${1}/gap.txt"; }
set_rounds(){ echo "$2" > "${SKILLS_DIR}/${1}/rounds.txt"; }
set_best()  { echo "$2" > "${SKILLS_DIR}/${1}/best_fitness.txt"; }

# ─── Skill to config and actual runs/ subdir ──────────────────────────────
skill_conf() {
    case "$1" in
        skill_movement)      echo "--conf-file tools/train_b1.conf --conf-file tools/train_stage1.conf" ;;
        skill_unstuck)       echo "--conf-file tools/train_b1.conf --conf-file tools/train_skill_unstuck.conf" ;;
        skill_pill_search)   echo "--conf-file tools/train_b1.conf --conf-file tools/train_skill_pill_search.conf" ;;
        skill_ghost_evasion) echo "--conf-file tools/train_b1.conf --conf-file tools/train_stage2.conf" ;;
        skill_ghost_hunt)    echo "--conf-file tools/train_b1.conf --conf-file tools/train_skill_ghost_hunt.conf" ;;
        full_arena)          echo "$FULL_EVAL_CONFS" ;;
    esac
}

# run_headless.lua writes output to runs/<strategy_name>/<seed>/ where
# strategy_name = neat_b1_<fitness_mode>.  The fitness mode is set by the
# conf files, NOT by the skill name — movement and evasion use the stage names.
skill_runs_dir() {
    case "$1" in
        skill_movement)      echo "neat_b1_stage1_movement" ;;
        skill_unstuck)       echo "neat_b1_skill_unstuck" ;;
        skill_pill_search)   echo "neat_b1_skill_pill_search" ;;
        skill_ghost_evasion) echo "neat_b1_stage2_evasion" ;;
        skill_ghost_hunt)    echo "neat_b1_skill_ghost_hunt" ;;
        full_arena)          echo "neat_b1_stage3_full" ;;
    esac
}

# ─── Disk management ──────────────────────────────────────────────────────
# prune_dirs: keeps newest $keep subdirs under $parent; never touches best/.
prune_dirs() {
    local parent="$1" keep="${2:-3}"
    local d count=0 bn
    local dirs=()
    while IFS= read -r -d '' d; do
        bn="$(basename "$d")"
        [[ "$bn" == "best" ]] && continue  # never prune best/
        # For numeric seed dirs, only prune within this island's seed range so
        # parallel islands never delete each other's active training directories.
        if [[ "$bn" =~ ^[0-9]+$ ]]; then
            if [ "$bn" -lt "$RUNS_SEED_MIN" ] || [ "$bn" -gt "$RUNS_SEED_MAX" ]; then
                continue
            fi
        fi
        dirs+=("$d")
    done < <(find "$parent" -maxdepth 1 -mindepth 1 -type d -print0 2>/dev/null \
             | sort -rz)   # newest first
    for d in "${dirs[@]}"; do
        count=$(( count + 1 ))
        if [ "$count" -gt "$keep" ]; then
            echo "[train_skills] pruning: ${d}"
            rm -rf "$d"
        fi
    done
}

prune_runs_dir() {
    local SK runs_subdir
    for SK in skill_movement skill_unstuck skill_pill_search \
              skill_ghost_evasion skill_ghost_hunt full_arena; do
        runs_subdir=$(skill_runs_dir "$SK")
        if [ -d "${RUNS_BASE}/${runs_subdir}" ]; then
            prune_dirs "${RUNS_BASE}/${runs_subdir}" "$KEEP_NEAT_RUNS"
        fi
    done
}

prune_skill_runs() {
    local SK
    for SK in skill_movement skill_unstuck skill_pill_search \
              skill_ghost_evasion skill_ghost_hunt full_arena; do
        prune_dirs "${SKILLS_DIR}/${SK}" "$KEEP_SKILL_RUNS"
    done
}

check_disk() {
    local avail
    avail=$(df -m . | awk 'NR==2 {print $4}')
    if [ "$avail" -lt "$MIN_DISK_MB" ]; then
        echo "[train_skills] WARNING: ${avail}MB free — pruning" >&2
        prune_skill_runs
        prune_runs_dir
        avail=$(df -m . | awk 'NR==2 {print $4}')
        if [ "$avail" -lt "$MIN_DISK_MB" ]; then
            echo "[train_skills] ERROR: still < ${MIN_DISK_MB}MB free — aborting" >&2
            exit 1
        fi
        echo "[train_skills] after pruning: ${avail}MB free" >&2
    fi
}

# Bug 6 fix: atomic copy to best/ so a crash during copy never corrupts it.
# Copies src_dir into SKILLS_DIR/<skill>/best/ with an mv-based atomic swap.
safe_update_best() {
    local skill="$1" src_dir="$2"
    local best_dir="${SKILLS_DIR}/${skill}/best"
    local tmp_dir="${SKILLS_DIR}/${skill}/best_new_$$"
    local old_dir="${SKILLS_DIR}/${skill}/best_old_$$"

    cp -r "${src_dir}/." "${tmp_dir}/"  # partial copies land here, not in best/

    if [ -d "$best_dir" ]; then
        mv "$best_dir" "$old_dir"      # atomic rename — best/ disappears here
        mv "$tmp_dir"  "$best_dir"     # atomic rename — best/ reappears here
        rm -rf "$old_dir"
    else
        mv "$tmp_dir" "$best_dir"
    fi
}

# Bug 6 fix: at startup, recover best/ if a previous crash left it in a half-
# swapped state (old_dir exists but best/ doesn't).
recover_best_dirs() {
    local SK best_dir old_dir
    for SK in skill_movement skill_unstuck skill_pill_search \
              skill_ghost_evasion skill_ghost_hunt full_arena; do
        best_dir="${SKILLS_DIR}/${SK}/best"
        for old_dir in "${SKILLS_DIR}/${SK}/best_old_"* ; do
            [ -d "$old_dir" ] || continue
            if [ ! -d "$best_dir" ]; then
                mv "$old_dir" "$best_dir"
                echo "[train_skills] recovered best/ for ${SK} from ${old_dir}"
            else
                rm -rf "$old_dir"
            fi
        done
        for old_dir in "${SKILLS_DIR}/${SK}/best_new_"* ; do
            [ -d "$old_dir" ] && rm -rf "$old_dir" || true
        done
    done
}

# Clean up stale temp dirs/files from previous crashed runs.
# Patterns cover both old names (cmp_a_, cmp_b_) and new names from the
# per-candidate comparison (_eval_rank, is_better_than_site_champion, etc.).
cleanup_stale_dirs() {
    local SK dir f
    for SK in skill_movement skill_unstuck skill_pill_search \
              skill_ghost_evasion skill_ghost_hunt full_arena; do
        # Stale directories.
        for dir in \
            "${SKILLS_DIR}/${SK}/publish_"* \
            "${SKILLS_DIR}/${SK}/eval_"* \
            "${SKILLS_DIR}/${SK}/eg_"* \
            "${SKILLS_DIR}/${SK}/qe_"* \
            "${SKILLS_DIR}/${SK}/cmp_a_"* \
            "${SKILLS_DIR}/${SK}/cmp_b_"* \
            "${SKILLS_DIR}/${SK}/bootstrap_"* \
            "${SKILLS_DIR}/${SK}/ep_"* \
            "${SKILLS_DIR}/${SK}/cr_"* \
            "${SKILLS_DIR}/${SK}/newbest_"* \
            "${SKILLS_DIR}/${SK}/first_"* \
            "${SKILLS_DIR}/${SK}/fp_"* \
            "${SKILLS_DIR}/${SK}/sc_"* \
            "${SKILLS_DIR}/${SK}/sgn_"* \
            "${SKILLS_DIR}/${SK}/sgs_"*; do
            [ -d "$dir" ] || continue
            echo "[train_skills] cleaning stale temp dir: ${dir}"
            rm -rf "$dir"
        done
        # Stale temp genome files (flat .json files from _eval_rank and
        # is_better_than_site_champion that survive a crash).
        for f in \
            "${SKILLS_DIR}/${SK}/cg_"*.json \
            "${SKILLS_DIR}/${SK}/scg_"*.json; do
            [ -f "$f" ] || continue
            echo "[train_skills] cleaning stale temp file: ${f}"
            rm -f "$f"
        done
    done
}

# Bootstrap a skill's best/ from a seed genome.json.
# Creates a minimal population.lua so training resumes from a known-good genome
# (e.g. s22) instead of starting from scratch.  Steps:
#   1. Create a temporary population.lua with fitness=0.
#   2. Measure the genome's actual fitness in the skill arena (COMPARE_TOP_N,
#      COMPARE_SEEDS_LIVES) so the history entry carries a real score instead
#      of 0 — otherwise the genome is below every training survivor in the
#      sorted history and would never be chosen by compare_populations.
#   3. Re-create the final population.lua with the measured fitness.
bootstrap_skill_from_genome() {
    local skill="$1" genome_path="$2"
    local best_dir="${SKILLS_DIR}/${skill}/best"
    [ -d "$best_dir" ] && [ -f "${best_dir}/population.lua" ] && return 0

    echo "[train_skills] $(stamp)  ${skill}: bootstrapping from ${genome_path}"
    local tmp_meas="${SKILLS_DIR}/${skill}/bootstrap_meas_$$"
    local tmp_dir="${SKILLS_DIR}/${skill}/bootstrap_$$"

    # Step 1: temporary population.lua with fitness=0.
    if ! luajit tools/genome_to_pop.lua "$genome_path" "$tmp_meas" "0"; then
        echo "[train_skills] WARNING: genome_to_pop.lua failed for ${skill}" >&2
        rm -rf "$tmp_meas" || true
        return 1
    fi

    # Step 2: measure fitness in the skill-specific arena.
    local measured
    measured=$(eval_population "${tmp_meas}/population.lua" "$skill" \
               "$COMPARE_TOP_N" "$COMPARE_SEEDS_LIVES")
    rm -rf "$tmp_meas"

    # Step 3: final population.lua with measured fitness.
    if luajit tools/genome_to_pop.lua "$genome_path" "$tmp_dir" "${measured:-0}"; then
        mv "$tmp_dir" "$best_dir"
        echo "[train_skills] $(stamp)  ${skill}: bootstrap done  fitness=${measured:-0}"
    else
        echo "[train_skills] WARNING: genome_to_pop.lua (final) failed for ${skill}" >&2
        rm -rf "$tmp_dir" || true
        return 1
    fi
}

# ─── State writer ─────────────────────────────────────────────────────────
write_state() {
    local mode="$1" skill="$2" ts="$3"
    local g_mov="$4"  g_uns="$5"  g_pil="$6"  g_gho="$7"  g_ghh="$8"
    local r_mov="$9"  r_uns="${10}" r_pil="${11}" r_gho="${12}" r_ghh="${13}"
    local b_mov="${14}" b_uns="${15}" b_pil="${16}" b_gho="${17}" b_ghh="${18}"
    cat > "$STATE_FILE" << STATEOF
{
  "_docs": {
    "gap": "0 = matches specialist, 1 = much worse; switch to full_arena when all < 0.30",
    "best_fitness": "best quick-eval fitness seen for this skill",
    "rounds_trained": "number of skill training rounds completed"
  },
  "schema_version": 1,
  "updated_at": "${ts}",
  "seed": ${SEED},
  "mode": "${mode}",
  "current_skill": "${skill}",
  "gap_threshold": ${GAP_THRESHOLD},
  "skills": {
    "skill_movement":      { "gap": ${g_mov}, "best_fitness": ${b_mov}, "rounds_trained": ${r_mov} },
    "skill_unstuck":       { "gap": ${g_uns}, "best_fitness": ${b_uns}, "rounds_trained": ${r_uns} },
    "skill_pill_search":   { "gap": ${g_pil}, "best_fitness": ${b_pil}, "rounds_trained": ${r_pil} },
    "skill_ghost_evasion": { "gap": ${g_gho}, "best_fitness": ${b_gho}, "rounds_trained": ${r_gho} },
    "skill_ghost_hunt":    { "gap": ${g_ghh}, "best_fitness": ${b_ghh}, "rounds_trained": ${r_ghh} }
  }
}
STATEOF
}

update_state_all() {
    write_state "${CURRENT_MODE:-skill}" "${CURRENT_SKILL:-}" "$(stamp)" \
        "$(get_gap skill_movement)"    "$(get_gap skill_unstuck)"    \
        "$(get_gap skill_pill_search)" "$(get_gap skill_ghost_evasion)" \
        "$(get_gap skill_ghost_hunt)"  \
        "$(get_rounds skill_movement)"    "$(get_rounds skill_unstuck)"    \
        "$(get_rounds skill_pill_search)" "$(get_rounds skill_ghost_evasion)" \
        "$(get_rounds skill_ghost_hunt)"  \
        "$(get_best skill_movement)"    "$(get_best skill_unstuck)"    \
        "$(get_best skill_pill_search)" "$(get_best skill_ghost_evasion)" \
        "$(get_best skill_ghost_hunt)"
}

# ─── Parse metrics from [eval_top] best line ──────────────────────────────
parse_metric() {
    echo "$1" | sed -n "s/.*${2}=\([0-9.]*\).*/\1/p" | head -1
}

# ─── Evaluate a population; returns eval_fitness on stdout ────────────────
# Bug 2 fix: generalised to accept N and lives so train_skill() can measure
# both old-best and new-run in the same context (fair paired comparison).
# Bug 3 fix: fitness always comes from eval_top — never from population.lua.
eval_population() {
    local pop_path="$1" skill="$2" n="$3" lives="$4"
    local confs tmp_dir log line f _ep_runs_sub
    confs=$(skill_conf "$skill")
    _ep_runs_sub=$(skill_runs_dir "$skill")
    tmp_dir=$(mktemp -d "${SKILLS_DIR}/${skill}/qe_XXXXXX")
    log=$(luajit tools/eval_top.lua "$pop_path" "$n" "$lives" "$tmp_dir" \
              --seed "$EVAL_SEED" $confs 2>&1) || true
    rm -rf "$tmp_dir"
    rm -rf "${RUNS_BASE}/${_ep_runs_sub}/${EVAL_SEED}" 2>/dev/null || true
    line=$(echo "$log" | grep '^\[eval_top\] best' | head -1)
    f=$(parse_metric "$line" "eval_fitness")
    echo "${f:-0}"
}

# Quick eval (gap estimation — not comparison).
quick_eval_fitness() {
    eval_population "$1" "$2" "$EVAL_QUICK_N" "$EVAL_QUICK_LIVES"
}

# Bug 1 fix: per-candidate mean comparison.
#
# Old (buggy): eval_top with top_n=5 picks the BEST of 5 at each seed.
# When pop_b has 5 different genomes, its best-per-seed average is always
# >= the champion's average, so 5 copies of the champion "beat" itself.
#
# New: for each candidate genome in pop_b independently compute its mean
# score across ALL seeds, then pick the candidate with the highest mean.
# Compare that mean against pop_a's rank-1 genome mean (same seeds).
# This eliminates the best-per-seed inflation and identifies the SPECIFIC
# genome to save and publish.
#
# _eval_rank: evaluate the genome at <rank> (1=best training_fitness) from
# <pop_path> across every seed in <seeds_list> using 1 eval_top call per
# seed.  Sets COMPARE_EVAL_GENOME to the temp genome.json path (caller owns
# the file).  Outputs mean score on stdout.  Returns 1 on error.
COMPARE_EVAL_GENOME=""
_eval_rank() {
    local pop_path="$1" rank="$2" seeds_list="$3" skill="$4"
    local confs runs_sub seeds_arr n_seeds sum sv ta line f
    confs=$(skill_conf "$skill")
    runs_sub=$(skill_runs_dir "$skill")
    local seeds_arr_local=($seeds_list)
    n_seeds=${#seeds_arr_local[@]}

    # Extract the genome at the requested rank.
    local gdir
    gdir=$(mktemp -d "${SKILLS_DIR}/${skill}/eg_XXXXXX")
    if ! luajit tools/extract_genome.lua "$pop_path" "$rank" "$gdir" >/dev/null 2>&1; then
        rm -rf "$gdir"
        echo "" > "$COMPARE_EVAL_GENOME_FILE"; return 1
    fi

    # Create a 1-genome population for fair single-genome eval.
    local ppop
    ppop=$(mktemp -d "${SKILLS_DIR}/${skill}/ep_XXXXXX")
    if ! luajit tools/genome_to_pop.lua "${gdir}/genome.json" "$ppop" "0" >/dev/null 2>&1; then
        rm -rf "$gdir" "$ppop"
        echo "" > "$COMPARE_EVAL_GENOME_FILE"; return 1
    fi

    sum=0
    for sv in "${seeds_arr_local[@]}"; do
        ta=$(mktemp -d "${SKILLS_DIR}/${skill}/cr_XXXXXX")
        line=$(luajit tools/eval_top.lua "${ppop}/population.lua" 1 \
                   "$COMPARE_SEEDS_LIVES" "$ta" --seed "$sv" $confs 2>&1 \
                   | grep '^\[eval_top\] best' | head -1) || true
        rm -rf "$ta"
        rm -rf "${RUNS_BASE}/${runs_sub}/${sv}" 2>/dev/null || true
        f=$(parse_metric "$line" "eval_fitness")
        sum=$(awk "BEGIN { printf \"%.4f\", $sum + ${f:-0} }")
    done
    rm -rf "$ppop"

    # Copy genome to a flat temp file and remove gdir so no empty dir is left.
    # Write path to COMPARE_EVAL_GENOME_FILE so it survives the $() subshell.
    local cg_tmp
    cg_tmp=$(mktemp "${SKILLS_DIR}/${skill}/cg_XXXXXX.json")
    cp "${gdir}/genome.json" "$cg_tmp" && rm -rf "$gdir" || {
        rm -rf "$gdir"; echo "" > "$COMPARE_EVAL_GENOME_FILE"; return 1
    }
    echo "$cg_tmp" > "$COMPARE_EVAL_GENOME_FILE"
    awk "BEGIN { printf \"%.4f\", $sum / $n_seeds }"
}

# compare_populations: pick the best candidate from pop_b by per-seed mean,
# compare it against pop_a's rank-1 genome, return 0 if improvement found.
# On success sets COMPARE_BEST_GENOME (path to chosen genome.json) and
# COMPARE_LAST_NEW_MEAN.  On failure both are cleared and the temp file is
# removed.  Args: pop_a pop_b skill [seeds_list] [margin]
compare_populations() {
    local pop_a="$1" pop_b="$2" skill="$3"
    local seeds_list="${4:-$COMPARE_SEEDS}"
    local cmp_margin="${5:-$COMPARE_MARGIN}"
    local seeds_arr=($seeds_list)
    local n=${#seeds_arr[@]}

    # Find the best single genome from pop_b by mean across all seeds.
    # Read genome path from COMPARE_EVAL_GENOME_FILE after each $() call —
    # assignments inside $() subshells don't propagate to the parent shell.
    local best_b=-1 best_genome_b="" rank mean_b
    for rank in $(seq 1 "$COMPARE_TOP_N"); do
        mean_b=$(_eval_rank "$pop_b" "$rank" "$seeds_list" "$skill") || {
            COMPARE_EVAL_GENOME=$(cat "$COMPARE_EVAL_GENOME_FILE" 2>/dev/null || echo "")
            continue
        }
        COMPARE_EVAL_GENOME=$(cat "$COMPARE_EVAL_GENOME_FILE" 2>/dev/null || echo "")
        if float_gt "$mean_b" "$best_b"; then
            best_b="$mean_b"
            [ -n "$best_genome_b" ] && rm -f "$best_genome_b" 2>/dev/null || true
            best_genome_b="$COMPARE_EVAL_GENOME"
        else
            [ -n "$COMPARE_EVAL_GENOME" ] && rm -f "$COMPARE_EVAL_GENOME" 2>/dev/null || true
        fi
    done

    if [ -z "$best_genome_b" ]; then
        echo "[train_skills] $(stamp)  compare: no valid candidates from new run"
        COMPARE_BEST_GENOME=""; COMPARE_LAST_NEW_MEAN="0"
        return 1
    fi

    # Evaluate pop_a's champion on the same seeds.
    local mean_a genome_a
    mean_a=$(_eval_rank "$pop_a" "1" "$seeds_list" "$skill") || {
        COMPARE_EVAL_GENOME=$(cat "$COMPARE_EVAL_GENOME_FILE" 2>/dev/null || echo "")
        rm -f "$best_genome_b" 2>/dev/null || true
        COMPARE_BEST_GENOME=""; COMPARE_LAST_NEW_MEAN="0"
        return 1
    }
    COMPARE_EVAL_GENOME=$(cat "$COMPARE_EVAL_GENOME_FILE" 2>/dev/null || echo "")
    genome_a="$COMPARE_EVAL_GENOME"
    rm -f "$genome_a" 2>/dev/null || true

    local required
    required=$(awk "BEGIN { printf \"%.4f\", $mean_a * (1 + $cmp_margin) }")
    echo "[train_skills] $(stamp)  compare: mean_new=${best_b}  mean_cur=${mean_a}  required=${required}  (seeds=${n} margin=${cmp_margin})"

    if float_gt "$best_b" "$required"; then
        COMPARE_LAST_NEW_MEAN="$best_b"
        COMPARE_BEST_GENOME="$best_genome_b"
        return 0
    else
        rm -f "$best_genome_b" 2>/dev/null || true
        COMPARE_BEST_GENOME=""; COMPARE_LAST_NEW_MEAN="0"
        return 1
    fi
}

# ─── Lightweight eval: refresh gap for one skill ──────────────────────────
# Bug 2 fix: eval_skill no longer signals "new best" just from remeasurement.
# It only computes the gap and updates the displayed best_fitness to the
# latest measured value.  Improvement detection lives in train_skill().
eval_skill() {
    local skill="$1"
    local best_dir="${SKILLS_DIR}/${skill}/best"
    [ -d "$best_dir" ] && [ -f "${best_dir}/population.lua" ] || return 0

    local confs _es_runs_sub
    confs=$(skill_conf "$skill")
    _es_runs_sub=$(skill_runs_dir "$skill")

    # Average metrics across all EVAL_SEEDS (10 seeds in island mode, 1 in
    # standalone mode) so a single unlucky seed cannot distort the gap.
    local seeds_arr=($EVAL_SEEDS)
    local sum_fitness=0 sum_cells=0 sum_lifetime=0 sum_pills=0 sum_ghosts=0
    local valid=0 sv fn fc fl fp fg tmp_dir log best_line

    for sv in "${seeds_arr[@]}"; do
        tmp_dir=$(mktemp -d "${SKILLS_DIR}/${skill}/eval_XXXXXX")
        log=$(luajit tools/eval_top.lua "${best_dir}/population.lua" \
                  "$EVAL_QUICK_N" "$EVAL_QUICK_LIVES" "$tmp_dir" --seed "$sv" $confs 2>&1) || true
        rm -rf "$tmp_dir"
        rm -rf "${RUNS_BASE}/${_es_runs_sub}/${sv}" 2>/dev/null || true
        best_line=$(echo "$log" | grep '^\[eval_top\] best' | head -1)
        [ -n "$best_line" ] || continue
        valid=$(( valid + 1 ))
        fn=$(parse_metric "$best_line" "eval_fitness")
        fc=$(parse_metric "$best_line" "cells_per_life")
        fl=$(parse_metric "$best_line" "avg_lifetime_s")
        fp=$(parse_metric "$best_line" "pills_per_life")
        fg=$(parse_metric "$best_line" "ghosts_per_life")
        sum_fitness=$(awk "BEGIN { printf \"%.4f\", $sum_fitness + ${fn:-0} }")
        sum_cells=$(awk "BEGIN { printf \"%.4f\", $sum_cells + ${fc:-0} }")
        sum_lifetime=$(awk "BEGIN { printf \"%.4f\", $sum_lifetime + ${fl:-0} }")
        sum_pills=$(awk "BEGIN { printf \"%.4f\", $sum_pills + ${fp:-0} }")
        sum_ghosts=$(awk "BEGIN { printf \"%.4f\", $sum_ghosts + ${fg:-0} }")
    done

    [ "$valid" -eq 0 ] && return 0

    local fitness cells lifetime pills ghosts gap
    fitness=$(awk "BEGIN { printf \"%.4f\", $sum_fitness / $valid }")
    cells=$(awk "BEGIN { printf \"%.4f\", $sum_cells / $valid }")
    lifetime=$(awk "BEGIN { printf \"%.4f\", $sum_lifetime / $valid }")
    pills=$(awk "BEGIN { printf \"%.4f\", $sum_pills / $valid }")
    ghosts=$(awk "BEGIN { printf \"%.4f\", $sum_ghosts / $valid }")

    # Gaps use direct per-life metrics so proxies from fitness cannot fake them.
    case "$skill" in
        skill_movement)
            gap=$(awk "BEGIN { g=1-${cells}/${SPEC_MOVEMENT_CELLS}; \
                               if(g<0)g=0; printf \"%.4f\",g }")
            ;;
        skill_unstuck)
            # Bug 4 fix (prev round): use cells_per_life (unique cells) so an agent
            # oscillating between 2 cells never closes this gap.
            gap=$(awk "BEGIN { g=1-${cells}/${SPEC_UNSTUCK_CELLS}; \
                               if(g<0)g=0; if(g>1)g=1; printf \"%.4f\",g }")
            ;;
        skill_pill_search)
            gap=$(awk "BEGIN { g=1-${pills}/${SPEC_PILL_PER_LIFE}; \
                               if(g<0)g=0; if(g>1)g=1; printf \"%.4f\",g }")
            ;;
        skill_ghost_evasion)
            gap=$(awk "BEGIN { g=1-${lifetime}/${SPEC_GHOST_LIFETIME}; \
                               if(g<0)g=0; printf \"%.4f\",g }")
            ;;
        skill_ghost_hunt)
            gap=$(awk "BEGIN { g=1-${ghosts}/${SPEC_GHOST_PER_LIFE}; \
                               if(g<0)g=0; if(g>1)g=1; printf \"%.4f\",g }")
            ;;
        *) gap="1.0" ;;
    esac

    echo "[train_skills] eval ${skill}  eval_fitness=${fitness}" \
         " cells=${cells} lifetime=${lifetime} pills=${pills} ghosts=${ghosts}" \
         " gap=${gap} (seeds=${valid})"
    set_gap "$skill" "$gap"
    # Update displayed best_fitness to the current measurement (accurate display).
    set_best "$skill" "${fitness:-0}"
    return 0
}

# ─── Train one skill round ─────────────────────────────────────────────────
# Bug 1 fix (this round): removed --clear-history — the history holds the best
#   genomes from prior rounds and is essential for resumption to work.
#   With --clear-history, a resumed run restarts from scratch every time, which
#   is why fitness dropped from 181 to 59–138 (1,500 players) and 57–138
#   (5,000 players) during local testing.
# Bug 2 fix: compare new vs current by measuring BOTH in the same eval run;
#   never compare against a stored score that may have been inflated by luck.
# Bug 3 fix (prev round): fitness measured via eval_top (not population.lua field).
# Bug 6 fix (prev round): safe_update_best() protects best/ from crash corruption.
TRAIN_IMPROVED=false
train_skill() {
    local skill="$1"
    TRAIN_IMPROVED=false
    local best_dir="${SKILLS_DIR}/${skill}/best"
    local confs runs_subdir run_out_dir
    confs=$(skill_conf "$skill")
    runs_subdir=$(skill_runs_dir "$skill")
    run_out_dir="${RUNS_BASE}/${runs_subdir}/${SEED}"
    mkdir -p "$run_out_dir"

    if [ -d "$best_dir" ] && [ -f "${best_dir}/population.lua" ]; then
        _resume_rand=$(( BUDGET_PER_SKILL * 95 / 100 ))
        [ "$_resume_rand" -lt 1 ] && _resume_rand=1
        echo "[train_skills] $(stamp)  ${skill}: resume from best (random=${_resume_rand}/${BUDGET_PER_SKILL})"
        $RUN run_headless.lua \
            --seed "$SEED" --players "$BUDGET_PER_SKILL" \
            --resume "$best_dir" \
            --conf "autoplayer_initial_random_population_size=${_resume_rand}" \
            $confs
        unset _resume_rand
    else
        echo "[train_skills] $(stamp)  ${skill}: fresh start"
        $RUN run_headless.lua \
            --seed "$SEED" --players "$BUDGET_PER_SKILL" \
            $confs
    fi

    if [ ! -f "${run_out_dir}/population.lua" ]; then
        echo "[train_skills] $(stamp)  ${skill}: no population written — skipping comparison"
        local rounds
        rounds=$(( $(get_rounds "$skill") + 1 ))
        set_rounds "$skill" "$rounds"
        echo "[train_skills] $(stamp)  ${skill}: round ${rounds} done"
        return
    fi

    if [ ! -d "$best_dir" ] || [ ! -f "${best_dir}/population.lua" ]; then
        # First round: save the full run population to best/ so subsequent
        # rounds resume with the complete 300-genome history, not a single genome.
        local new_est
        new_est=$(eval_population "${run_out_dir}/population.lua" "$skill" \
                  1 "$COMPARE_SEEDS_LIVES")
        echo "[train_skills] $(stamp)  ${skill}: first run  new=${new_est}"
        safe_update_best "$skill" "$run_out_dir"
        # Increment save counter so on_after_skill_round detects this improvement.
        _scount=$(( $(cat "${SKILLS_DIR}/${skill}/saved_count.txt" 2>/dev/null || echo 0) + 1 ))
        echo "$_scount" > "${SKILLS_DIR}/${skill}/saved_count.txt"
        set_best "$skill" "${new_est:-0}"
        TRAIN_IMPROVED=true
    elif compare_populations \
             "${best_dir}/population.lua" \
             "${run_out_dir}/population.lua" \
             "$skill"; then
        # Save the full run population to best/ so the next round resumes
        # with the complete 300-genome history instead of a single genome.
        rm -f "$COMPARE_BEST_GENOME"; COMPARE_BEST_GENOME=""
        safe_update_best "$skill" "$run_out_dir"
        # Increment save counter so on_after_skill_round detects this improvement.
        _scount=$(( $(cat "${SKILLS_DIR}/${skill}/saved_count.txt" 2>/dev/null || echo 0) + 1 ))
        echo "$_scount" > "${SKILLS_DIR}/${skill}/saved_count.txt"
        set_best "$skill" "$COMPARE_LAST_NEW_MEAN"
        echo "[train_skills] $(stamp)  ${skill}: best updated  ${COMPARE_LAST_NEW_MEAN}"
        TRAIN_IMPROVED=true
    else
        echo "[train_skills] $(stamp)  ${skill}: run did not improve  (margin=${COMPARE_MARGIN})"
    fi

    local rounds
    rounds=$(( $(get_rounds "$skill") + 1 ))
    set_rounds "$skill" "$rounds"
    echo "[train_skills] $(stamp)  ${skill}: round ${rounds} done"
}

# ─── Browser test gate ────────────────────────────────────────────────────
run_page_tests() {
    echo "[train_skills] $(stamp)  running browser page tests"
    local page ok=true
    for page in test.html ghost_test.html full_test.html; do
        if bash tools/anntest.sh "$page"; then
            echo "[train_skills]   ${page}: PASS"
        else
            echo "[train_skills]   ${page}: FAIL" >&2
            ok=false
        fi
    done
    $ok
}

# ─── Bug 3 fix: publish gate against the site champion ───────────────────
# Compare the candidate (best/population.lua) against web/extinction/champion/
# genome.json in the FULL GAME using COMPARE_SEEDS × COMPARE_SEEDS_LIVES.
# Returns 0 if new mean > champion mean × (1+COMPARE_MARGIN), else 1.
# If the site champion file is absent, allows the publish unconditionally.
is_better_than_site_champion() {
    local pop_path="$1" skill="$2"
    local seeds_list="${3:-$PUB_GATE_SEEDS}"
    local cmp_margin="${4:-$PUB_GATE_MARGIN}"
    local cmp_lives="${5:-$PUB_GATE_LIVES}"
    local site_champ="web/extinction/champion/genome.json"
    if [ ! -f "$site_champ" ]; then
        echo "[train_skills] no site champion file — skipping champion gate"
        return 0
    fi

    local runs_sub; runs_sub=$(skill_runs_dir "full_arena")
    local seeds_arr=($seeds_list)
    local n=${#seeds_arr[@]}

    # Build a 1-genome population from the site champion.
    local sc_tmp sc_genome
    sc_tmp=$(mktemp -d "${SKILLS_DIR}/${skill}/sc_XXXXXX")
    sc_genome=$(mktemp "${SKILLS_DIR}/${skill}/scg_XXXXXX.json")
    cp "$site_champ" "$sc_genome"
    if ! luajit tools/genome_to_pop.lua "$sc_genome" "$sc_tmp" "0" >/dev/null 2>&1; then
        rm -rf "$sc_tmp" "$sc_genome"
        echo "[train_skills] WARNING: cannot build site champion population — skipping gate" >&2
        return 0
    fi
    rm -f "$sc_genome"

    local sum_new=0 sum_sc=0 sv ta_new ta_sc line_new line_sc fn fs
    for sv in "${seeds_arr[@]}"; do
        ta_new=$(mktemp -d "${SKILLS_DIR}/${skill}/sgn_XXXXXX")
        ta_sc=$(mktemp -d "${SKILLS_DIR}/${skill}/sgs_XXXXXX")
        line_new=$(luajit tools/eval_top.lua "$pop_path" 1 "$cmp_lives" \
                       "$ta_new" --seed "$sv" $FULL_EVAL_CONFS 2>&1 \
                   | grep '^\[eval_top\] best' | head -1) || true
        line_sc=$(luajit tools/eval_top.lua "${sc_tmp}/population.lua" 1 "$cmp_lives" \
                      "$ta_sc" --seed "$sv" $FULL_EVAL_CONFS 2>&1 \
                  | grep '^\[eval_top\] best' | head -1) || true
        rm -rf "$ta_new" "$ta_sc"
        rm -rf "${RUNS_BASE}/${runs_sub}/${sv}" 2>/dev/null || true
        fn=$(parse_metric "$line_new" "eval_fitness")
        fs=$(parse_metric "$line_sc" "eval_fitness")
        sum_new=$(awk "BEGIN { printf \"%.4f\", $sum_new + ${fn:-0} }")
        sum_sc=$(awk "BEGIN { printf \"%.4f\", $sum_sc + ${fs:-0} }")
    done
    rm -rf "$sc_tmp"

    local mean_new mean_sc required
    mean_new=$(awk "BEGIN { printf \"%.4f\", $sum_new / $n }")
    mean_sc=$(awk "BEGIN { printf \"%.4f\", $sum_sc / $n }")
    required=$(awk "BEGIN { printf \"%.4f\", $mean_sc * (1 + $cmp_margin) }")
    echo "[train_skills] $(stamp)  publish gate: mean_new=${mean_new}  mean_site=${mean_sc}  required=${required}  (seeds=${n} margin=${cmp_margin})"
    float_gt "$mean_new" "$required"
}

# ─── Publish a skill's best genome to ranking and deploy ─────────────────
# Bug 5 fix (prev round): ranking eval uses FULL GAME config (stage3: 4 ghosts
#   + 2 pills) so every ranking entry is comparable with the specialists.
# Bug 4 fix (this round): if page tests fail, roll back ranking.json and the
#   champion dir to the state before this publish so the broken entry cannot
#   block future publishes for other skills.
# NO_PUBLISH env var: skip entirely (for smoke tests — avoids touching repo files).
publish_best() {
    if [ -n "$NO_PUBLISH" ]; then
        echo "[train_skills] NO_PUBLISH set — skipping publish for ${1}"
        return 0
    fi

    local skill="$1"
    local best_dir="${SKILLS_DIR}/${skill}/best"
    [ -d "$best_dir" ] && [ -f "${best_dir}/population.lua" ] || return 1

    # Quick pre-screen before the publish lock (10 seeds, island-local range).
    # Avoids a 27 s full-gate eval for every island that has a weak candidate.
    # Uses PRE_SCREEN_SEEDS (set by island workers to their own COMPARE_SEEDS);
    # skipped when empty (default single-script mode) or no site champion yet.
    if [ -n "${PRE_SCREEN_SEEDS:-}" ] && [ -f "web/extinction/champion/genome.json" ]; then
        if ! is_better_than_site_champion "${best_dir}/population.lua" "$skill" \
               "$PRE_SCREEN_SEEDS" "0" "$COMPARE_SEEDS_LIVES"; then
            echo "[train_skills] $(stamp)  pre-screen: candidate not better than champion — skipping publish for ${skill}"
            return 0
        fi
        echo "[train_skills] $(stamp)  pre-screen passed — running full gate under lock"
    fi

    # Serialise concurrent island workers: ranking.json, champion dirs, page
    # tests, and deploy must not run simultaneously across islands.
    (
        flock -x -w 120 200 || {
            echo "[train_skills] WARNING: publish lock timeout — skipping ${skill}" >&2
            exit 0
        }

        local best_dir="${SKILLS_DIR}/${skill}/best"
        [ -d "$best_dir" ] && [ -f "${best_dir}/population.lua" ] || {
            echo "[train_skills] publish: no best population yet for ${skill}"
            exit 1
        }

        local pub_dir="${SKILLS_DIR}/${skill}/publish_$$"
        mkdir -p "$pub_dir"

        echo "[train_skills] $(stamp)  publish ${skill}: full-game eval (${EVAL_TOP_N}x${EVAL_LIVES} lives)"
        local log best_line fitness cells lifetime pills ghosts max_stuck
        log=$(luajit tools/eval_top.lua "${best_dir}/population.lua" \
                  "$EVAL_TOP_N" "$EVAL_LIVES" "$pub_dir" \
                  --seed "${EVAL_SEED:-950000}" $FULL_EVAL_CONFS 2>&1) || true
        echo "$log" | tail -4
        rm -rf "${RUNS_BASE}/$(skill_runs_dir "full_arena")/${EVAL_SEED:-950000}" 2>/dev/null || true

        best_line=$(echo "$log" | grep '^\[eval_top\] best' | head -1)
        fitness=$(parse_metric "$best_line" "eval_fitness")
        cells=$(parse_metric "$best_line" "cells_per_life")
        lifetime=$(parse_metric "$best_line" "avg_lifetime_s")
        pills=$(parse_metric "$best_line" "pills_per_life")
        ghosts=$(parse_metric "$best_line" "ghosts_per_life")
        max_stuck=$(parse_metric "$best_line" "max_stuck_s")

        local genome_src="${pub_dir}/genome.json"
        if [ ! -f "$genome_src" ]; then
            echo "[train_skills] publish: eval_top produced no genome — skipping" >&2
            rm -rf "$pub_dir"; exit 1
        fi

        # Bug 3 fix: compare new genome against the site champion in the full game
        # (not against the ranking entry which may be missing or stale).
        if ! is_better_than_site_champion "${best_dir}/population.lua" "$skill"; then
            echo "[train_skills] publish: not better than site champion — skipping"
            rm -rf "$pub_dir"
            exit 0
        fi

        local entry_id="b1_${skill}"
        local champ_dir="web/extinction/champions/${entry_id}"
        mkdir -p "$champ_dir"

        # Bug 4 fix: snapshot state BEFORE we modify anything so we can roll back
        # if page tests fail (a broken genome in ranking.json would block every
        # subsequent publish for all skills).
        local ranking_bak="${pub_dir}/ranking.json.bak"
        local old_genome_bak="${pub_dir}/old_genome.json"
        local old_vectors_bak="${pub_dir}/old_vectors.json"
        local had_genome=false
        cp "$RANKING" "$ranking_bak"
        if [ -f "${champ_dir}/genome.json" ]; then
            cp "${champ_dir}/genome.json" "$old_genome_bak"
            had_genome=true
            [ -f "${champ_dir}/vectors.json" ] && \
                cp "${champ_dir}/vectors.json" "$old_vectors_bak" || true
        fi

        cp "$genome_src" "${champ_dir}/genome.json"
        [ -f "${pub_dir}/vectors.json" ] && \
            cp "${pub_dir}/vectors.json" "${champ_dir}/vectors.json" || true

        local genome_path="champions/${entry_id}/genome.json"
        local display_name="b1 ${skill} (auto)"
        local n_lives=$(( EVAL_TOP_N * EVAL_LIVES ))

        python3 tools/update_ranking.py \
            "$RANKING" "$entry_id" "$display_name" "$skill" \
            "$genome_path" "${fitness:-0}" "$n_lives" \
            "${cells:-null}" "${lifetime:-null}" "${pills:-null}" "${ghosts:-null}" \
            "${max_stuck:-null}" \
            && echo "[train_skills] ranking.json updated: ${entry_id}  eval_fitness=${fitness}  max_stuck_s=${max_stuck}" \
            || {
                echo "[train_skills] WARNING: ranking.json update failed — rolling back" >&2
                cp "$ranking_bak" "$RANKING"
                if $had_genome; then
                    cp "$old_genome_bak" "${champ_dir}/genome.json"
                    [ -f "$old_vectors_bak" ] && cp "$old_vectors_bak" "${champ_dir}/vectors.json" || true
                else
                    rm -rf "$champ_dir"
                fi
                rm -rf "$pub_dir"; exit 1
            }

        update_state_all

        # Bug 4 fix: page tests run BEFORE portal copy.  If they fail, roll back
        # ranking.json and the champion dir so the broken entry doesn't persist.
        if run_page_tests; then
            if [ -d "$PORTAL_WEB" ]; then
                echo "[train_skills] $(stamp)  copying to portal"
                mkdir -p "${PORTAL_WEB}/champions/${entry_id}"
                cp "${champ_dir}/genome.json" \
                   "${PORTAL_WEB}/champions/${entry_id}/genome.json"
                [ -f "${champ_dir}/vectors.json" ] && \
                    cp "${champ_dir}/vectors.json" \
                       "${PORTAL_WEB}/champions/${entry_id}/vectors.json" || true
                cp "$RANKING"    "${PORTAL_WEB}/champions/ranking.json"
                cp "$STATE_FILE" "${PORTAL_WEB}/skill_status.json"
            else
                echo "[train_skills] portal web dir not found at ${PORTAL_WEB} — skipping"
            fi

            if [ -x "$DEPLOY_SCRIPT" ]; then
                echo "[train_skills] $(stamp)  deploying"
                "$DEPLOY_SCRIPT" \
                    && echo "[train_skills] deploy OK" \
                    || echo "[train_skills] WARNING: deploy exited non-zero" >&2
            else
                echo "[train_skills] deploy script absent — no deploy"
            fi
        else
            # Bug 4 fix: roll back ranking.json and champion dir so this broken
            # entry doesn't block subsequent publishes for other skills.
            echo "[train_skills] WARNING: page tests failed — rolling back ranking and champion dir" >&2
            cp "$ranking_bak" "$RANKING"
            if $had_genome; then
                cp "$old_genome_bak" "${champ_dir}/genome.json"
                [ -f "$old_vectors_bak" ] && cp "$old_vectors_bak" "${champ_dir}/vectors.json" || true
            else
                rm -rf "$champ_dir"
            fi
            rm -rf "$pub_dir"
            exit 1
        fi

        rm -rf "$pub_dir"
        exit 0
    ) 200>"$PUBLISH_LOCK"
}

# ─── Island hooks (overridden by train_island_worker.sh after sourcing) ───
# Called after every skill round; island workers track per-skill stagnation.
on_after_skill_round() { :; }
# Called after every full_arena round; island workers inject stagnation logic.
on_after_full_arena_round() { :; }

# ─── Skill selection ─────────────────────────────────────────────────────
# Pick the skill with the highest gap. Skills that have been trained
# >= SKILL_ROUND_LIMIT times in a row without saving an improvement are
# skipped so the loop rotates to other skills instead of being stuck.
# If ALL skills are over the limit the selection falls back to the highest gap
# (so training always makes progress, just without rotation preference).
select_skill() {
    local best_skill="" best_gap="-1" sk g rns
    local -a candidates=( skill_movement skill_unstuck skill_pill_search
                          skill_ghost_evasion skill_ghost_hunt )

    if [ "${SKILL_ROUND_LIMIT:-0}" -gt 0 ]; then
        for sk in "${candidates[@]}"; do
            rns=$(cat "${SKILLS_DIR}/${sk}/rounds_no_save.txt" 2>/dev/null || echo 0)
            [ "$rns" -ge "$SKILL_ROUND_LIMIT" ] && continue
            g=$(get_gap "$sk")
            if float_gt "${g:-0}" "$best_gap"; then best_gap="$g"; best_skill="$sk"; fi
        done
    fi

    # Fallback: all skills over the limit → pick highest gap unrestricted.
    if [ -z "$best_skill" ]; then
        best_gap="-1"
        for sk in "${candidates[@]}"; do
            g=$(get_gap "$sk")
            if float_gt "${g:-0}" "$best_gap"; then best_gap="$g"; best_skill="$sk"; fi
        done
    fi

    echo "$best_skill"
}

# Returns 0 (true) when every skill is "done" for the full-arena transition.
# A skill is done when its gap < GAP_THRESHOLD (target met) OR when it has
# exhausted SKILL_ROUND_LIMIT consecutive rounds without saving an improvement.
# This unblocks the full-arena stage even when a skill is permanently stuck.
is_all_ready() {
    local sk gap rns
    for sk in skill_movement skill_unstuck skill_pill_search \
              skill_ghost_evasion skill_ghost_hunt; do
        gap=$(get_gap "$sk")
        float_lt "${gap:-1.0}" "$GAP_THRESHOLD" && continue
        if [ "${SKILL_ROUND_LIMIT:-0}" -gt 0 ]; then
            rns=$(cat "${SKILLS_DIR}/${sk}/rounds_no_save.txt" 2>/dev/null || echo 0)
            [ "$rns" -ge "$SKILL_ROUND_LIMIT" ] && continue
        fi
        return 1
    done
    return 0
}

# Returns the count of skills that are still "in progress": gap above
# GAP_THRESHOLD AND rounds_no_save < SKILL_ROUND_LIMIT.  Used to compute the
# minimum rounds the island needs before it can be reset (at least
# N * SKILL_ROUND_LIMIT rounds, one limit per stuck skill).
_count_skills_not_done() {
    local sk gap rns count=0
    for sk in skill_movement skill_unstuck skill_pill_search \
              skill_ghost_evasion skill_ghost_hunt; do
        gap=$(get_gap "$sk")
        float_lt "${gap:-1.0}" "${GAP_THRESHOLD}" && continue
        rns=$(cat "${SKILLS_DIR}/${sk}/rounds_no_save.txt" 2>/dev/null || echo 0)
        [ "$rns" -ge "${SKILL_ROUND_LIMIT:-10}" ] && continue
        count=$(( count + 1 ))
    done
    echo "$count"
}

# ─── Main entry point (callable after sourcing) ───────────────────────────
# Island workers source this file (functions only), then call run_main_loop()
# with their own SKILLS_DIR/SEED_FILE set, and on_after_full_arena_round()
# overridden for stagnation detection.
run_main_loop() {

# ─── Main loop ────────────────────────────────────────────────────────────
CURRENT_MODE="skill"
CURRENT_SKILL=""
ROUNDS_DONE=0

recover_best_dirs
cleanup_stale_dirs
# Prune old training runs and skill dirs at startup so stale eval outputs from
# crashed is_better_than_site_champion() calls don't accumulate between restarts.
prune_skill_runs
prune_runs_dir

# Fix 1: Bootstrap best/ directories from SEED_GENOME_PATH if provided and
# the skill has no existing best/ yet.  Used to start from the s22 champion
# instead of a random network, reducing convergence time significantly.
if [ -n "$SEED_GENOME_PATH" ]; then
    if [ -f "$SEED_GENOME_PATH" ]; then
        for SK in skill_movement skill_unstuck skill_pill_search \
                  skill_ghost_evasion skill_ghost_hunt full_arena; do
            bootstrap_skill_from_genome "$SK" "$SEED_GENOME_PATH"
        done
    else
        echo "[train_skills] WARNING: SEED_GENOME_PATH='${SEED_GENOME_PATH}' not found" >&2
    fi
fi

echo "[train_skills] $(stamp)  starting skill loop  seed=${SEED}"

while true; do
    check_disk

    # Transition to full_arena when every skill has either met the gap target
    # or exhausted its per-skill round budget (SKILL_ROUND_LIMIT).
    # Once entered, the flag file keeps the island in full_arena across restarts
    # so a skill whose gap is still above target cannot pull it back to skill mode.
    if is_all_ready || [ -f "${SKILLS_DIR}/full_arena_reached.txt" ]; then
        touch "${SKILLS_DIR}/full_arena_reached.txt"
        CURRENT_MODE="full_arena"; CURRENT_SKILL="full_arena"
        update_state_all
        echo "[train_skills] $(stamp)  ALL SKILLS READY — running full arena"

        local_runs_subdir=$(skill_runs_dir "full_arena")
        local_run_out="${RUNS_BASE}/${local_runs_subdir}/${SEED}"
        mkdir -p "$local_run_out"

        local_best="${SKILLS_DIR}/full_arena/best"
        if [ -d "$local_best" ] && [ -f "${local_best}/population.lua" ]; then
            _fa_resume_rand=$(( BUDGET_PER_SKILL * 95 / 100 ))
            [ "$_fa_resume_rand" -lt 1 ] && _fa_resume_rand=1
            echo "[train_skills] $(stamp)  full_arena: resume from best (random=${_fa_resume_rand}/${BUDGET_PER_SKILL})"
            $RUN run_headless.lua \
                --seed "$SEED" --players "$BUDGET_PER_SKILL" \
                --resume "$local_best" \
                --conf "autoplayer_initial_random_population_size=${_fa_resume_rand}" \
                $FULL_EVAL_CONFS
            unset _fa_resume_rand
        else
            # Option B: evaluate each skill's top genome in full_arena to fix the
            # fitness-scale mismatch. All seed genomes then compete fairly with
            # random full_arena individuals on a common fitness scale.
            _fa_seed_tmp=$(mktemp -d "${SKILLS_DIR}/full_arena/seed_XXXXXX")
            _fa_seed_files=""
            _fa_seed_count=0
            _fa_eval_seed=$(echo "$FULL_COMPARE_SEEDS" | awk '{print $1}')
            for _fsk in skill_movement skill_unstuck skill_pill_search \
                        skill_ghost_evasion skill_ghost_hunt; do
                [ -f "${SKILLS_DIR}/${_fsk}/best/population.lua" ] || continue
                # 1. Extract the rank-1 genome from the skill's best population.
                _fsk_gdir=$(mktemp -d "${SKILLS_DIR}/full_arena/faev_XXXXXX")
                if ! luajit tools/extract_genome.lua \
                       "${SKILLS_DIR}/${_fsk}/best/population.lua" 1 \
                       "$_fsk_gdir" >/dev/null 2>&1 || \
                   ! [ -f "${_fsk_gdir}/genome.json" ]; then
                    rm -rf "$_fsk_gdir"; continue
                fi
                # 2. Build a 1-genome pop, evaluate in full_arena for fair fitness.
                _fsk_pop0=$(mktemp -d "${SKILLS_DIR}/full_arena/fap0_XXXXXX")
                if ! luajit tools/genome_to_pop.lua "${_fsk_gdir}/genome.json" \
                       "$_fsk_pop0" "0" >/dev/null 2>&1; then
                    rm -rf "$_fsk_gdir" "$_fsk_pop0"; continue
                fi
                _fsk_eval_ta=$(mktemp -d "${SKILLS_DIR}/full_arena/faet_XXXXXX")
                _fsk_fa_line=$(luajit tools/eval_top.lua \
                                   "${_fsk_pop0}/population.lua" 1 "$COMPARE_SEEDS_LIVES" \
                                   "$_fsk_eval_ta" --seed "$_fa_eval_seed" \
                                   $FULL_EVAL_CONFS 2>&1 \
                               | grep '^\[eval_top\] best' | head -1) || true
                rm -rf "$_fsk_eval_ta" "$_fsk_pop0"
                rm -rf "${RUNS_BASE}/$(skill_runs_dir full_arena)/${_fa_eval_seed}" \
                    2>/dev/null || true
                _fsk_fa_fit=$(parse_metric "$_fsk_fa_line" "eval_fitness")
                # 3. Build final 1-genome pop with the measured full_arena fitness.
                _fsk_pop1=$(mktemp -d "${SKILLS_DIR}/full_arena/fap1_XXXXXX")
                if ! luajit tools/genome_to_pop.lua "${_fsk_gdir}/genome.json" \
                       "$_fsk_pop1" "${_fsk_fa_fit:-0}" >/dev/null 2>&1; then
                    rm -rf "$_fsk_gdir" "$_fsk_pop1"; continue
                fi
                rm -rf "$_fsk_gdir"
                _fa_seed_files="${_fa_seed_files} ${_fsk_pop1}"
                _fa_seed_count=$(( _fa_seed_count + 1 ))
            done
            # Build the per-file argument list for merge_pops (which takes .lua paths).
            _fa_merge_args=""
            for _fsk_pp in ${_fa_seed_files}; do
                _fa_merge_args="${_fa_merge_args} ${_fsk_pp}/population.lua"
            done
            # shellcheck disable=SC2086  # word-split intentional: paths without spaces
            if [ "$_fa_seed_count" -gt 0 ] && \
               luajit tools/merge_pops.lua ${_fa_merge_args} "$_fa_seed_tmp" >/dev/null 2>&1; then
                _fa_rand=$(( BUDGET_PER_SKILL * 95 / 100 ))
                [ "$_fa_rand" -lt 1 ] && _fa_rand=1
                echo "[train_skills] $(stamp)  full_arena: seeding from ${_fa_seed_count} skill best(s) (evaluated in full_arena) + ${_fa_rand} random"
                $RUN run_headless.lua \
                    --seed "$SEED" --players "$BUDGET_PER_SKILL" \
                    --resume "$_fa_seed_tmp" \
                    --conf "autoplayer_initial_random_population_size=${_fa_rand}" \
                    $FULL_EVAL_CONFS
            else
                echo "[train_skills] $(stamp)  full_arena: fresh start (no skill bests)"
                $RUN run_headless.lua \
                    --seed "$SEED" --players "$BUDGET_PER_SKILL" \
                    $FULL_EVAL_CONFS
            fi
            for _fsk_pp in ${_fa_seed_files}; do rm -rf "$_fsk_pp" 2>/dev/null || true; done
            rm -rf "$_fa_seed_tmp"
            unset _fa_seed_tmp _fa_seed_files _fa_merge_args _fa_seed_count _fa_rand _fsk _fa_eval_seed
            unset _fsk_gdir _fsk_pop0 _fsk_pop1 _fsk_fa_fit _fsk_fa_line _fsk_eval_ta _fsk_pp
        fi

        if [ -f "${local_run_out}/population.lua" ]; then
            if [ ! -d "$local_best" ] || [ ! -f "${local_best}/population.lua" ]; then
                # First full_arena round: save the full run population to best/ so
                # subsequent rounds resume with the complete history, not one genome.
                local_est=$(eval_population "${local_run_out}/population.lua" "full_arena" \
                            1 "$COMPARE_SEEDS_LIVES")
                echo "[train_skills] $(stamp)  full_arena: first run  new=${local_est}"
                safe_update_best "full_arena" "$local_run_out"
                set_best "full_arena" "${local_est:-0}"
                # Increment save counter for island stagnation detection.
                _scount=$(( $(cat "${SKILLS_DIR}/full_arena/saved_count.txt" 2>/dev/null || echo 0) + 1 ))
                echo "$_scount" > "${SKILLS_DIR}/full_arena/saved_count.txt"
                publish_best "full_arena" || true
            # Full-arena comparison: saves the complete run population (not one genome)
            # so the next round resumes with the full 300-genome history.
            elif compare_populations \
                     "${local_best}/population.lua" \
                     "${local_run_out}/population.lua" \
                     "full_arena" \
                     "$FULL_COMPARE_SEEDS" "$FULL_COMPARE_MARGIN"; then
                rm -f "$COMPARE_BEST_GENOME"; COMPARE_BEST_GENOME=""
                safe_update_best "full_arena" "$local_run_out"
                set_best "full_arena" "$COMPARE_LAST_NEW_MEAN"
                echo "[train_skills] $(stamp)  full_arena: best updated  ${COMPARE_LAST_NEW_MEAN}"
                # Increment save counter for island stagnation detection.
                _scount=$(( $(cat "${SKILLS_DIR}/full_arena/saved_count.txt" 2>/dev/null || echo 0) + 1 ))
                echo "$_scount" > "${SKILLS_DIR}/full_arena/saved_count.txt"
                publish_best "full_arena" || true
            else
                echo "[train_skills] $(stamp)  full_arena: run did not improve  (margin=${FULL_COMPARE_MARGIN})"
            fi
        fi

        on_after_full_arena_round "${local_run_out}/population.lua" || true
        prune_skill_runs
        prune_runs_dir
    else
        CURRENT_MODE="skill"

        # Refresh gaps for all skills (only needed in skill mode).
        for SK in skill_movement skill_unstuck skill_pill_search \
                  skill_ghost_evasion skill_ghost_hunt; do
            eval_skill "$SK" || true
        done

        # select_skill respects SKILL_ROUND_LIMIT: skips skills that have been
        # trained too many consecutive rounds without saving an improvement.
        CURRENT_SKILL=$(select_skill)
        MAX_GAP=$(get_gap "$CURRENT_SKILL")

        update_state_all
        echo "[train_skills] $(stamp)  selected: ${CURRENT_SKILL} (gap=${MAX_GAP})"

        train_skill "$CURRENT_SKILL"

        # Update per-skill round counter for round-limit rotation.
        if $TRAIN_IMPROVED; then
            echo "0" > "${SKILLS_DIR}/${CURRENT_SKILL}/rounds_no_save.txt"
        else
            _rns=$(( $(cat "${SKILLS_DIR}/${CURRENT_SKILL}/rounds_no_save.txt" 2>/dev/null || echo 0) + 1 ))
            echo "$_rns" > "${SKILLS_DIR}/${CURRENT_SKILL}/rounds_no_save.txt"
        fi

        # Refresh gap after training (improvement detection is in train_skill).
        eval_skill "$CURRENT_SKILL" || true

        # Bug 2 fix: TRAIN_IMPROVED is set only inside train_skill(), never by
        # eval_skill() remeasuring the same population (which inflated scores).
        if $TRAIN_IMPROVED; then
            publish_best "$CURRENT_SKILL" || true
        fi

        on_after_skill_round "$CURRENT_SKILL" || true

        check_disk
        prune_skill_runs
        prune_runs_dir
    fi

    SEED=$(( (SEED + 1) % 1000000 ))
    echo "$SEED" > "$SEED_FILE"

    ROUNDS_DONE=$(( ROUNDS_DONE + 1 ))
    if [ "$MAX_ROUNDS" -gt 0 ] && [ "$ROUNDS_DONE" -ge "$MAX_ROUNDS" ]; then
        echo "[train_skills] MAX_ROUNDS=${MAX_ROUNDS} reached — exiting"
        exit 0
    fi
done
} # end run_main_loop

# ─── Source guard ─────────────────────────────────────────────────────────
# When sourced (not invoked directly) return here; functions above remain
# available to island workers that call run_main_loop() with their own env.
[[ "${BASH_SOURCE[0]}" != "${0}" ]] && return 0 2>/dev/null

run_main_loop
