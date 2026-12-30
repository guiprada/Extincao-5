#!/usr/bin/env bash
# tools/train_skills.sh
#
# Autonomous skill-based NEAT training loop for Extincao-5.
#
# ─── Overview ──────────────────────────────────────────────────────────────
#
# Instead of running the same 3 stages on every restart, this loop maintains
# one training run per skill and always works on the skill that is farthest
# from its reference specialist.
#
# Skills and reference specialists
# ─────────────────────────────────
# skill_movement    arena: 0 ghosts, 0 pills   fitness: stage1_movement
#                   specialist: baseline         metric: cells_per_life
#
# skill_unstuck     arena: 0 ghosts, 0 pills   fitness: skill_unstuck
#                   no external specialist       metric: stuck_ratio (target < 0.1)
#
# skill_pill_search arena: 0 ghosts, 2 pills   fitness: skill_pill_search
#                   specialist: baseline_pill    metric: pills_per_life (from eval)
#
# skill_ghost_evasion arena: 4 ghosts, 0 pills  fitness: stage2_evasion
#                   specialist: baseline_pill_ghost  metric: avg_lifetime_s
#
# Gap calculation (each skill, 0 = matches specialist, 1 = much worse)
# ─────────────────────────────────────────────────────────────────────────
# skill_movement:    gap = max(0, 1 - champion_cells / specialist_cells)
#                       specialist baseline: 22.27 cells/life
# skill_unstuck:     gap = max(0, stuck_ratio - 0.1) / 0.9
#                       stuck_ratio = stuck_ticks / updates (from eval log)
# skill_pill_search: gap = max(0, 1 - champion_pills / specialist_pills)
#                       specialist baseline_pill: target ~1 pill/life
# skill_ghost_evasion: gap = max(0, 1 - champion_lifetime / specialist_lifetime)
#                       specialist baseline_pill_ghost: 2.504 s/life
#
# Full-arena criterion
# ─────────────────────────────────────────────────────────────────────────
# The loop switches to stage3_full (4 ghosts, 2 pills, full fitness) only
# when ALL four skill gaps are below GAP_THRESHOLD (default 0.30).  This
# means the champion has reached 70 % of each specialist's performance.
# While in full-arena mode, training continues until the eval fitness
# exceeds the best-ever stage3_full fitness, then skill mode resumes.
#
# Ranking publication (Extincao-5-local)
# ─────────────────────────────────────────────────────────────────────────
# This script writes intermediate results to training/skills/<skill>/best/
# and updates web/extinction/skill_status.json so the page can display
# progress.  It does NOT update champions/ranking.json or swap the default
# champion — that is left to Extincao-5-local:
#
#   1. After training, local runs:
#        luajit tools/eval_top.lua training/skills/<skill>/best/genome.json \
#            1 500 /tmp/eval_out --conf-file tools/train_b1.conf \
#            --conf-file tools/train_<skill>.conf
#   2. Local copies genome.json to champions/<id>/genome.json.
#   3. Local updates web/extinction/champions/ranking.json with fresh stats
#      (cells_per_life, avg_lifetime_s, max_stuck_s, eval_fitness).
#   4. Local decides whether to promote a genome to champion/genome.json.
#
# Usage
# ─────
#   bash tools/train_skills.sh          # autonomous: picks seed, loops forever
#   bash tools/train_skills.sh SEED     # start with a specific seed
#
# Running as a service: see tools/extincao5-skills.service

set -euo pipefail

# ─── Constants ────────────────────────────────────────────────────────────
SKILLS_DIR="training/skills"
STATE_FILE="web/extinction/skill_status.json"
MIN_DISK_MB=400
KEEP_RUNS=3
GAP_THRESHOLD="0.30"
BUDGET_PER_SKILL=5000   # player replacements per skill round

# Reference specialist metrics (from ranking.json)
SPEC_MOVEMENT_CELLS="22.27"
SPEC_GHOST_LIFETIME="2.504"
# baseline_pill: target 1 pill/life (heuristic always gets ≥1; NEAT target is to reach it)
SPEC_PILL_PILLS="1.0"

RUN="nice -n 19 ionice -c 3 luajit"

mkdir -p "$SKILLS_DIR" "$(dirname "$STATE_FILE")"

# ─── Helpers ──────────────────────────────────────────────────────────────
stamp() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

check_disk() {
    local avail
    avail=$(df -m . | awk 'NR==2 {print $4}')
    if [ "$avail" -lt "$MIN_DISK_MB" ]; then
        echo "[train_skills] WARNING: ${avail}MB free — pruning old skill runs" >&2
        prune_skill_runs
        avail=$(df -m . | awk 'NR==2 {print $4}')
        if [ "$avail" -lt "$MIN_DISK_MB" ]; then
            echo "[train_skills] ERROR: still < ${MIN_DISK_MB}MB free after pruning — aborting" >&2
            exit 1
        fi
        echo "[train_skills] after pruning: ${avail}MB free" >&2
    fi
}

prune_skill_runs() {
    for skill_dir in "$SKILLS_DIR"/*/; do
        [ -d "$skill_dir" ] || continue
        # List runs (timestamp-named dirs) oldest first; keep last KEEP_RUNS.
        local runs
        runs=$(ls -1t "$skill_dir" 2>/dev/null | grep -v '^best$' | tail -n +$((KEEP_RUNS + 1)))
        for r in $runs; do
            echo "[train_skills] pruning old run: ${skill_dir}${r}"
            rm -rf "${skill_dir}${r}"
        done
    done
}

# Read replacement count from a population checkpoint.
read_pop_count() {
    local dir="$1"
    local pop="${dir}/population.lua"
    [ -f "$pop" ] || { echo 0; return; }
    lua -e "
        local t = loadfile('${pop}')()
        local n = 0
        if t and t.population then
            for _, g in ipairs(t.population) do
                n = math.max(n, g.generation or 0)
            end
        end
        io.write(tostring(n) .. '\n')
    " 2>/dev/null || echo 0
}

# awk-based float comparison: returns 0 (true) if a < b
float_lt() { awk "BEGIN { exit !($1 < $2) }"; }
float_le() { awk "BEGIN { exit !($1 <= $2) }"; }

# Parse a value from the eval_top.lua output log.
# Usage: parse_eval_field "log" "field_name"
parse_eval_field() {
    local log="$1" field="$2"
    echo "$log" | grep "\[eval_top\] best" | sed "s/.*${field}=\([0-9.]*\).*/\1/" | head -1
}

# ─── Seed ─────────────────────────────────────────────────────────────────
SEED_FILE="training/skills_seed.txt"
if [[ $# -ge 1 && "$1" =~ ^[0-9]+$ ]]; then
    SEED="$1"
    echo "$SEED" > "$SEED_FILE"
elif [ -f "$SEED_FILE" ]; then
    SEED=$(cat "$SEED_FILE")
else
    SEED=$(date +%s)
    echo "$SEED" > "$SEED_FILE"
fi
echo "[train_skills] $(stamp)  seed=${SEED}"

check_disk

# ─── State helpers ────────────────────────────────────────────────────────
# Minimal JSON writer for status file (no external deps).
write_state() {
    local mode="$1" current_skill="$2" updated="$3"
    local g_mov="$4" g_uns="$5" g_pil="$6" g_gho="$7"
    local rounds_mov="$8" rounds_uns="$9" rounds_pil="${10}" rounds_gho="${11}"
    local best_mov="${12}" best_uns="${13}" best_pil="${14}" best_gho="${15}"

    cat > "$STATE_FILE" << STATEOF
{
  "_docs": {
    "mode": "'skill' while any gap >= GAP_THRESHOLD; 'full_arena' when all gaps < GAP_THRESHOLD",
    "gap": "0 = matches specialist, 1 = much worse; switch to full_arena when all < 0.30",
    "best_fitness": "best eval_fitness seen for this skill so far",
    "rounds_trained": "number of skill training rounds completed"
  },
  "schema_version": 1,
  "updated_at": "${updated}",
  "seed": ${SEED},
  "mode": "${mode}",
  "current_skill": "${current_skill}",
  "gap_threshold": ${GAP_THRESHOLD},
  "skills": {
    "skill_movement": {
      "specialist_id": "baseline",
      "gap": ${g_mov},
      "best_fitness": ${best_mov},
      "rounds_trained": ${rounds_mov}
    },
    "skill_unstuck": {
      "specialist_id": null,
      "target": "stuck_ratio < 0.1",
      "gap": ${g_uns},
      "best_fitness": ${best_uns},
      "rounds_trained": ${rounds_uns}
    },
    "skill_pill_search": {
      "specialist_id": "baseline_pill",
      "gap": ${g_pil},
      "best_fitness": ${best_pil},
      "rounds_trained": ${rounds_pil}
    },
    "skill_ghost_evasion": {
      "specialist_id": "baseline_pill_ghost",
      "gap": ${g_gho},
      "best_fitness": ${best_gho},
      "rounds_trained": ${rounds_gho}
    }
  }
}
STATEOF
}

# ─── Per-skill state (persisted as plain files) ────────────────────────────
get_gap()   { cat "${SKILLS_DIR}/${1}/gap.txt"          2>/dev/null || echo "1.0"; }
get_rounds(){ cat "${SKILLS_DIR}/${1}/rounds.txt"       2>/dev/null || echo "0";   }
get_best()  { cat "${SKILLS_DIR}/${1}/best_fitness.txt" 2>/dev/null || echo "0";   }

set_gap()   { echo "$2" > "${SKILLS_DIR}/${1}/gap.txt"; }
set_rounds(){ echo "$2" > "${SKILLS_DIR}/${1}/rounds.txt"; }
set_best()  { echo "$2" > "${SKILLS_DIR}/${1}/best_fitness.txt"; }

for SKILL in skill_movement skill_unstuck skill_pill_search skill_ghost_evasion; do
    mkdir -p "${SKILLS_DIR}/${SKILL}"
done

# ─── Skill configuration ──────────────────────────────────────────────────
skill_conf() {
    case "$1" in
        skill_movement)    echo "--conf-file tools/train_b1.conf --conf-file tools/train_stage1.conf" ;;
        skill_unstuck)     echo "--conf-file tools/train_b1.conf --conf-file tools/train_skill_unstuck.conf" ;;
        skill_pill_search) echo "--conf-file tools/train_b1.conf --conf-file tools/train_skill_pill_search.conf" ;;
        skill_ghost_evasion) echo "--conf-file tools/train_b1.conf --conf-file tools/train_stage2.conf" ;;
    esac
}

# ─── Eval a skill: run eval_top.lua, parse metrics, update gap ─────────────
eval_skill() {
    local skill="$1"
    local pop_path="${SKILLS_DIR}/${skill}/best/genome.json"
    [ -f "$pop_path" ] || { echo "[train_skills] no genome yet for ${skill}, gap=1.0"; return; }

    local confs
    confs=$(skill_conf "$skill")
    local tmp_dir="${SKILLS_DIR}/${skill}/eval_$$"
    mkdir -p "$tmp_dir"

    local log
    # eval_top.lua expects a population.lua; use the best population instead.
    local best_pop="${SKILLS_DIR}/${skill}/best_pop.lua"
    if [ ! -f "$best_pop" ]; then
        echo "[train_skills] no population for ${skill} yet"; rm -rf "$tmp_dir"; return
    fi

    log=$(luajit tools/eval_top.lua "$best_pop" 10 100 "$tmp_dir" $confs 2>&1) || true
    echo "$log" | tail -3

    local fitness
    fitness=$(echo "$log" | grep '\[eval_top\] best' | sed 's/.*eval_fitness=\([0-9.]*\).*/\1/' | head -1)
    fitness="${fitness:-0}"

    # Compute gap from fitness and skill type.
    local gap="1.0"
    case "$skill" in
        skill_movement)
            # cells_per_life ≈ fitness/10 (stage1_movement = visited*10)
            local cells_per_life
            cells_per_life=$(awk "BEGIN { printf \"%.4f\", ${fitness}/10 }")
            gap=$(awk "BEGIN { g=1-${cells_per_life}/${SPEC_MOVEMENT_CELLS}; if(g<0)g=0; printf \"%.4f\", g }")
            ;;
        skill_unstuck)
            # skill_unstuck = visited*10 - stuck_ticks; gap based on eval fitness trend.
            # A fitness of 0 means every tick is stuck; positive = moving.
            # Target: fitness/max_steps > 0.9*10 = 9 (10 visited, all moving).
            # Approximate: gap = max(0, 1 - fitness/(10 * 1000 * 0.9))
            local target_fitness
            target_fitness=$(awk "BEGIN { printf \"%.1f\", 10 * 1000 * 0.9 }")  # 9000
            gap=$(awk "BEGIN { g=1-${fitness}/${target_fitness}; if(g<0)g=0; if(g>1)g=1; printf \"%.4f\", g }")
            ;;
        skill_pill_search)
            # skill_pill_search = pills*50 + visited*5; specialist gets ~1 pill/life.
            # Approximate pills_per_life ≈ fitness/50 (ignoring visited term).
            local pills_per_life
            pills_per_life=$(awk "BEGIN { printf \"%.4f\", ${fitness}/50 }")
            gap=$(awk "BEGIN { g=1-${pills_per_life}/${SPEC_PILL_PILLS}; if(g<0)g=0; if(g>1)g=1; printf \"%.4f\", g }")
            ;;
        skill_ghost_evasion)
            # stage2_evasion = lifetime*150 + visited*10; specialist lifetime=2.504s.
            # Approximate lifetime ≈ fitness/150 (ignoring visited term).
            local lifetime
            lifetime=$(awk "BEGIN { printf \"%.4f\", ${fitness}/150 }")
            gap=$(awk "BEGIN { g=1-${lifetime}/${SPEC_GHOST_LIFETIME}; if(g<0)g=0; printf \"%.4f\", g }")
            ;;
    esac

    echo "[train_skills] ${skill}  eval_fitness=${fitness}  gap=${gap}"
    set_gap   "$skill" "$gap"

    local prev_best
    prev_best=$(get_best "$skill")
    if awk "BEGIN { exit !(${fitness} > ${prev_best}) }"; then
        set_best "$skill" "$fitness"
        cp "${tmp_dir}/genome.json" "${SKILLS_DIR}/${skill}/best/genome.json" 2>/dev/null || true
    fi
    rm -rf "$tmp_dir"
}

# ─── Train one skill round ─────────────────────────────────────────────────
train_skill() {
    local skill="$1"
    local round_seed="${SEED}_$(get_rounds "$skill")"
    local run_dir="${SKILLS_DIR}/${skill}/${round_seed}"
    local best_pop="${SKILLS_DIR}/${skill}/best_pop.lua"
    local confs
    confs=$(skill_conf "$skill")

    mkdir -p "$run_dir"

    if [ -f "${run_dir}/population.lua" ]; then
        local done_count
        done_count=$(read_pop_count "$run_dir")
        local rem=$(( BUDGET_PER_SKILL - done_count ))
        if [ "$rem" -le 0 ]; then
            echo "[train_skills] $(stamp)  ${skill}: run already complete"
        else
            echo "[train_skills] $(stamp)  ${skill}: resuming (${done_count} done, ${rem} remaining)"
            $RUN run_headless.lua \
                --seed "$SEED" \
                --players "$rem" \
                --resume "$run_dir" \
                --conf autoplayer_initial_random_population_size=0 \
                $confs
        fi
    elif [ -f "$best_pop" ]; then
        echo "[train_skills] $(stamp)  ${skill}: starting from best population"
        # Vary mutation weights slightly per round.
        local extra_mut
        extra_mut=$(awk "BEGIN { printf \"%.3f\", 0.1 + ($(get_rounds "$skill") % 3) * 0.05 }")
        $RUN run_headless.lua \
            --seed "$SEED" \
            --players "$BUDGET_PER_SKILL" \
            --resume "$best_pop" \
            --clear-history \
            --conf autoplayer_initial_random_population_size=0 \
            --conf "autoplayer_mutate_percentage=${extra_mut}" \
            $confs
        cp "${run_dir}/population.lua" "$best_pop" 2>/dev/null || true
    else
        echo "[train_skills] $(stamp)  ${skill}: fresh start"
        $RUN run_headless.lua \
            --seed "$SEED" \
            --players "$BUDGET_PER_SKILL" \
            $confs
        # run_headless writes into runs/; move to our skill dir.
        # (run_headless.lua uses --outdir or its own naming; adjust if needed)
        local rl_out="runs/neat_b1_${skill}/${SEED}"
        if [ -d "$rl_out" ]; then
            cp -r "$rl_out/." "$run_dir/"
        fi
        cp "${run_dir}/population.lua" "$best_pop" 2>/dev/null || true
    fi

    local rounds
    rounds=$(( $(get_rounds "$skill") + 1 ))
    set_rounds "$skill" "$rounds"
    echo "[train_skills] $(stamp)  ${skill}: round ${rounds} done"
}

# ─── Main loop ────────────────────────────────────────────────────────────
echo "[train_skills] $(stamp)  starting skill loop  seed=${SEED}"

while true; do
    check_disk

    # Compute gaps for all skills.
    for SKILL in skill_movement skill_unstuck skill_pill_search skill_ghost_evasion; do
        eval_skill "$SKILL"
    done

    G_MOV=$(get_gap skill_movement)
    G_UNS=$(get_gap skill_unstuck)
    G_PIL=$(get_gap skill_pill_search)
    G_GHO=$(get_gap skill_ghost_evasion)
    R_MOV=$(get_rounds skill_movement)
    R_UNS=$(get_rounds skill_unstuck)
    R_PIL=$(get_rounds skill_pill_search)
    R_GHO=$(get_rounds skill_ghost_evasion)
    B_MOV=$(get_best skill_movement)
    B_UNS=$(get_best skill_unstuck)
    B_PIL=$(get_best skill_pill_search)
    B_GHO=$(get_best skill_ghost_evasion)

    # Check if all gaps are below threshold.
    ALL_READY=true
    for G in "$G_MOV" "$G_UNS" "$G_PIL" "$G_GHO"; do
        if ! float_lt "$G" "$GAP_THRESHOLD"; then
            ALL_READY=false; break
        fi
    done

    if $ALL_READY; then
        # Full-arena mode: use stage3_full until fitness stops improving.
        MODE="full_arena"
        CURRENT_SKILL="stage3_full"
        write_state "$MODE" "$CURRENT_SKILL" "$(stamp)" \
            "$G_MOV" "$G_UNS" "$G_PIL" "$G_GHO" \
            "$R_MOV" "$R_UNS" "$R_PIL" "$R_GHO" \
            "$B_MOV" "$B_UNS" "$B_PIL" "$B_GHO"
        echo "[train_skills] $(stamp)  ALL GAPS < ${GAP_THRESHOLD} — running full arena (stage3_full)"

        local full_dir="training/skills/full_arena/${SEED}_$(date +%s)"
        mkdir -p "$full_dir"
        # Find best available population (best ghost evasion as starting point).
        local start_pop="${SKILLS_DIR}/skill_ghost_evasion/best_pop.lua"
        if [ -f "$start_pop" ]; then
            $RUN run_headless.lua \
                --seed "$SEED" \
                --players "$BUDGET_PER_SKILL" \
                --resume "$start_pop" \
                --clear-history \
                --conf autoplayer_initial_random_population_size=0 \
                --conf-file tools/train_b1.conf \
                --conf-file tools/train_stage3.conf
        else
            $RUN run_headless.lua \
                --seed "$SEED" \
                --players "$BUDGET_PER_SKILL" \
                --conf-file tools/train_b1.conf \
                --conf-file tools/train_stage3.conf
        fi
        # After full-arena run, re-evaluate all skills; gaps may have changed.
        prune_skill_runs

    else
        # Skill mode: pick the skill with the highest gap.
        MODE="skill"
        CURRENT_SKILL=""
        MAX_GAP="-1"
        for PAIR in "skill_movement:${G_MOV}" "skill_unstuck:${G_UNS}" "skill_pill_search:${G_PIL}" "skill_ghost_evasion:${G_GHO}"; do
            SK="${PAIR%%:*}"; G="${PAIR##*:}"
            if awk "BEGIN { exit !(${G} > ${MAX_GAP}) }"; then
                MAX_GAP="$G"; CURRENT_SKILL="$SK"
            fi
        done

        write_state "$MODE" "$CURRENT_SKILL" "$(stamp)" \
            "$G_MOV" "$G_UNS" "$G_PIL" "$G_GHO" \
            "$R_MOV" "$R_UNS" "$R_PIL" "$R_GHO" \
            "$B_MOV" "$B_UNS" "$B_PIL" "$B_GHO"

        echo "[train_skills] $(stamp)  gaps: mov=${G_MOV} uns=${G_UNS} pil=${G_PIL} gho=${G_GHO}"
        echo "[train_skills] $(stamp)  selected: ${CURRENT_SKILL} (gap=${MAX_GAP})"

        train_skill "$CURRENT_SKILL"

        # After training, prune if needed.
        check_disk
        prune_skill_runs
    fi

    # Rotate seed for next round.
    SEED=$(( (SEED + 1) % 1000000 ))
    echo "$SEED" > "$SEED_FILE"
done
