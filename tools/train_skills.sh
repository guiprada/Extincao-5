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
# skill_movement      arena: 0 ghosts, 0 pills   fitness: stage1_movement
#                     specialist: baseline         metric: cells_per_life
#
# skill_unstuck       arena: 0 ghosts, 0 pills   fitness: skill_unstuck
#                     no external specialist       metric: stuck_ratio (target < 0.1)
#
# skill_pill_search   arena: 0 ghosts, 2 pills   fitness: skill_pill_search
#                     specialist: baseline_pill    metric: pills_per_life
#
# skill_ghost_evasion arena: 4 ghosts, 0 pills   fitness: stage2_evasion
#                     specialist: baseline_pill_ghost  metric: avg_lifetime_s
#
# skill_ghost_hunt    arena: 4 ghosts, 2 pills   fitness: skill_ghost_hunt
#                     specialist: baseline_pill_ghost  metric: ghosts_per_life
#
# Gap calculation (each skill, 0 = matches specialist, 1 = much worse)
# ─────────────────────────────────────────────────────────────────────────
# skill_movement:     gap = max(0, 1 - champion_cells / 22.27)
# skill_unstuck:      gap = max(0, 1 - fitness / 9000)   (target fitness = 9000)
# skill_pill_search:  gap = max(0, 1 - fitness/50 / 1.0) (≥1 pill/life)
# skill_ghost_evasion:gap = max(0, 1 - fitness/150 / 2.504)
# skill_ghost_hunt:   gap = max(0, 1 - fitness / 200)    (≥1 ghost/life ≈ fitness 200)
#
# Full-arena criterion
# ─────────────────────────────────────────────────────────────────────────
# The loop switches to stage3_full (4 ghosts, 2 pills, full fitness) only
# when ALL FIVE skill gaps are below GAP_THRESHOLD (default 0.30).  This
# means the champion has reached 70 % of each specialist's performance.
#
# Auto-publish flow
# ─────────────────────────────────────────────────────────────────────────
# After each training round that improves the best genome, the loop:
#   1. Runs a full eval (10 genomes × 500 lives) via eval_top.lua.
#   2. Writes the best genome to web/extinction/champions/b1_<skill>/.
#   3. Updates web/extinction/champions/ranking.json via update_ranking.py.
#   4. Runs all three browser page tests (tools/anntest.sh ×3).
#   5. If all pass, calls ~/portal/scripts/deploy_extinction.sh.
#   6. If any test fails, logs a warning and skips the deploy.
#
# The loop NEVER writes to champion/genome.json (the default champion).
# That is the exclusive responsibility of Extincao-5-local.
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
RANKING="web/extinction/champions/ranking.json"
STATE_FILE="web/extinction/skill_status.json"
DEPLOY_SCRIPT="${HOME}/portal/scripts/deploy_extinction.sh"
MIN_DISK_MB=400
KEEP_RUNS=3
GAP_THRESHOLD="0.30"
BUDGET_PER_SKILL=5000   # player replacements per skill round
EVAL_TOP_N=10           # genomes to evaluate per publish round
EVAL_LIVES=500          # lives per genome during publish eval

# Reference specialist metrics (from ranking.json)
SPEC_MOVEMENT_CELLS="22.27"
SPEC_GHOST_LIFETIME="2.504"
SPEC_PILL_PILLS="1.0"       # target pills/life
SPEC_GHOST_HUNT="200"       # target fitness for ≥1 ghost/life

RUN="nice -n 19 ionice -c 3 luajit"

mkdir -p "$SKILLS_DIR" "$(dirname "$STATE_FILE")" "$(dirname "$RANKING")"
mkdir -p "$SKILLS_DIR/skill_movement" "$SKILLS_DIR/skill_unstuck" \
         "$SKILLS_DIR/skill_pill_search" "$SKILLS_DIR/skill_ghost_evasion" \
         "$SKILLS_DIR/skill_ghost_hunt"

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
    local skill_dir runs r
    for skill_dir in "$SKILLS_DIR"/*/; do
        [ -d "$skill_dir" ] || continue
        runs=$(ls -1t "$skill_dir" 2>/dev/null \
               | grep -v '^best$' | grep -v '^best_pop\.lua$' \
               | grep -v '\.txt$' \
               | tail -n +$((KEEP_RUNS + 1)))
        for r in $runs; do
            echo "[train_skills] pruning old run: ${skill_dir}${r}"
            rm -rf "${skill_dir}${r}"
        done
    done
}

read_pop_count() {
    local pop="${1}/population.lua"
    [ -f "$pop" ] || { echo 0; return; }
    luajit -e "
        local ok, t = pcall(loadfile, '${pop}')
        if not ok or not t then io.write('0\n'); return end
        t = t()
        local n = 0
        if t and t.population then
            for _, g in ipairs(t.population) do n = math.max(n, g.generation or 0) end
        end
        io.write(tostring(n) .. '\n')
    " 2>/dev/null || echo 0
}

float_lt() { awk "BEGIN { exit !($1 < $2) }"; }

# ─── Per-skill state (persisted as plain files) ────────────────────────────
get_gap()   { cat "${SKILLS_DIR}/${1}/gap.txt"          2>/dev/null || echo "1.0"; }
get_rounds(){ cat "${SKILLS_DIR}/${1}/rounds.txt"       2>/dev/null || echo "0";   }
get_best()  { cat "${SKILLS_DIR}/${1}/best_fitness.txt" 2>/dev/null || echo "-1";  }

set_gap()   { echo "$2" > "${SKILLS_DIR}/${1}/gap.txt"; }
set_rounds(){ echo "$2" > "${SKILLS_DIR}/${1}/rounds.txt"; }
set_best()  { echo "$2" > "${SKILLS_DIR}/${1}/best_fitness.txt"; }

# ─── Skill configuration ──────────────────────────────────────────────────
skill_conf() {
    case "$1" in
        skill_movement)      echo "--conf-file tools/train_b1.conf --conf-file tools/train_stage1.conf" ;;
        skill_unstuck)       echo "--conf-file tools/train_b1.conf --conf-file tools/train_skill_unstuck.conf" ;;
        skill_pill_search)   echo "--conf-file tools/train_b1.conf --conf-file tools/train_skill_pill_search.conf" ;;
        skill_ghost_evasion) echo "--conf-file tools/train_b1.conf --conf-file tools/train_stage2.conf" ;;
        skill_ghost_hunt)    echo "--conf-file tools/train_b1.conf --conf-file tools/train_skill_ghost_hunt.conf" ;;
    esac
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

# ─── State writer ─────────────────────────────────────────────────────────
write_state() {
    local mode="$1" current_skill="$2" updated="$3"
    local g_mov="$4"  g_uns="$5"  g_pil="$6"  g_gho="$7"  g_ghh="$8"
    local r_mov="$9"  r_uns="${10}" r_pil="${11}" r_gho="${12}" r_ghh="${13}"
    local b_mov="${14}" b_uns="${15}" b_pil="${16}" b_gho="${17}" b_ghh="${18}"

    cat > "$STATE_FILE" << STATEOF
{
  "_docs": {
    "mode": "'skill' while any gap >= gap_threshold; 'full_arena' when all gaps < gap_threshold",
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
      "best_fitness": ${b_mov},
      "rounds_trained": ${r_mov}
    },
    "skill_unstuck": {
      "specialist_id": null,
      "target": "stuck_ratio < 0.1",
      "gap": ${g_uns},
      "best_fitness": ${b_uns},
      "rounds_trained": ${r_uns}
    },
    "skill_pill_search": {
      "specialist_id": "baseline_pill",
      "gap": ${g_pil},
      "best_fitness": ${b_pil},
      "rounds_trained": ${r_pil}
    },
    "skill_ghost_evasion": {
      "specialist_id": "baseline_pill_ghost",
      "gap": ${g_gho},
      "best_fitness": ${b_gho},
      "rounds_trained": ${r_gho}
    },
    "skill_ghost_hunt": {
      "specialist_id": "baseline_pill_ghost",
      "target": "fitness >= 200 (>= 1 ghost eaten per life)",
      "gap": ${g_ghh},
      "best_fitness": ${b_ghh},
      "rounds_trained": ${r_ghh}
    }
  }
}
STATEOF
}

# ─── Browser test gate ────────────────────────────────────────────────────
# Returns 0 if all three pages pass, 1 otherwise.
run_page_tests() {
    echo "[train_skills] $(stamp)  running browser page tests …"
    local ok=true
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

# ─── Publish a skill's best genome to the ranking ─────────────────────────
# publish_best <skill>
# Runs a full eval, updates ranking.json + champions/, tests, then deploys.
# Returns 0 if published (and deployed), 1 if skipped (no pop / tests failed).
publish_best() {
    local skill="$1"
    local best_pop="${SKILLS_DIR}/${skill}/best_pop.lua"
    [ -f "$best_pop" ] || { echo "[train_skills] publish: no population yet for ${skill}"; return 1; }

    local confs
    confs=$(skill_conf "$skill")
    local pub_dir="${SKILLS_DIR}/${skill}/publish_$$"
    mkdir -p "$pub_dir"

    echo "[train_skills] $(stamp)  publish ${skill}: full eval (${EVAL_TOP_N} genomes × ${EVAL_LIVES} lives)"
    local log
    log=$(luajit tools/eval_top.lua "$best_pop" "$EVAL_TOP_N" "$EVAL_LIVES" \
              "$pub_dir" $confs 2>&1) || true
    echo "$log" | tail -4

    local fitness
    fitness=$(echo "$log" | grep '\[eval_top\] best' \
              | sed 's/.*eval_fitness=\([0-9.]*\).*/\1/' | head -1)
    fitness="${fitness:-0}"

    local genome_src="${pub_dir}/genome.json"
    if [ ! -f "$genome_src" ]; then
        echo "[train_skills] publish: eval_top produced no genome — skipping" >&2
        rm -rf "$pub_dir"; return 1
    fi

    # Write genome to champions/<id>/.
    local entry_id="b1_${skill}"
    local champ_dir="web/extinction/champions/${entry_id}"
    mkdir -p "$champ_dir"
    cp "$genome_src" "${champ_dir}/genome.json"
    [ -f "${pub_dir}/vectors.json" ] && cp "${pub_dir}/vectors.json" "${champ_dir}/vectors.json"

    # Update ranking.json.
    local genome_path="champions/${entry_id}/genome.json"
    local display_name="b1 ${skill} (auto)"
    local n_lives=$(( EVAL_TOP_N * EVAL_LIVES ))
    python3 tools/update_ranking.py \
        "$RANKING" "$entry_id" "$display_name" "$skill" \
        "$genome_path" "$fitness" "$n_lives" \
        && echo "[train_skills] ranking.json updated — entry ${entry_id}  eval_fitness=${fitness}" \
        || { echo "[train_skills] WARNING: ranking.json update failed" >&2; rm -rf "$pub_dir"; return 1; }

    # Update skill_status.json now.
    update_state_all

    # Browser test gate.
    if run_page_tests; then
        # Deploy.
        if [ -x "$DEPLOY_SCRIPT" ]; then
            echo "[train_skills] $(stamp)  deploying via ${DEPLOY_SCRIPT}"
            "$DEPLOY_SCRIPT" \
                && echo "[train_skills] deploy OK" \
                || echo "[train_skills] WARNING: deploy script exited non-zero" >&2
        else
            echo "[train_skills] $(stamp)  deploy script not found at ${DEPLOY_SCRIPT} — skipping deploy"
        fi
    else
        echo "[train_skills] WARNING: page tests failed — NOT deploying" >&2
        rm -rf "$pub_dir"
        return 1
    fi

    rm -rf "$pub_dir"
    return 0
}

# ─── Lightweight eval a skill: update gap and best_fitness ────────────────
eval_skill() {
    local skill="$1"
    local best_pop="${SKILLS_DIR}/${skill}/best_pop.lua"
    [ -f "$best_pop" ] || return 0

    local confs
    confs=$(skill_conf "$skill")
    local tmp_dir="${SKILLS_DIR}/${skill}/eval_$$"
    mkdir -p "$tmp_dir"

    local log
    log=$(luajit tools/eval_top.lua "$best_pop" 5 50 "$tmp_dir" $confs 2>&1) || true

    local fitness
    fitness=$(echo "$log" | grep '\[eval_top\] best' \
              | sed 's/.*eval_fitness=\([0-9.]*\).*/\1/' | head -1)
    fitness="${fitness:-0}"

    local gap="1.0"
    case "$skill" in
        skill_movement)
            local cells_per_life
            cells_per_life=$(awk "BEGIN { printf \"%.4f\", ${fitness}/10 }")
            gap=$(awk "BEGIN { g=1-${cells_per_life}/${SPEC_MOVEMENT_CELLS}; if(g<0)g=0; printf \"%.4f\", g }")
            ;;
        skill_unstuck)
            local target_fitness="9000"
            gap=$(awk "BEGIN { g=1-${fitness}/${target_fitness}; if(g<0)g=0; if(g>1)g=1; printf \"%.4f\", g }")
            ;;
        skill_pill_search)
            local pills_per_life
            pills_per_life=$(awk "BEGIN { printf \"%.4f\", ${fitness}/50 }")
            gap=$(awk "BEGIN { g=1-${pills_per_life}/${SPEC_PILL_PILLS}; if(g<0)g=0; if(g>1)g=1; printf \"%.4f\", g }")
            ;;
        skill_ghost_evasion)
            local lifetime
            lifetime=$(awk "BEGIN { printf \"%.4f\", ${fitness}/150 }")
            gap=$(awk "BEGIN { g=1-${lifetime}/${SPEC_GHOST_LIFETIME}; if(g<0)g=0; printf \"%.4f\", g }")
            ;;
        skill_ghost_hunt)
            gap=$(awk "BEGIN { g=1-${fitness}/${SPEC_GHOST_HUNT}; if(g<0)g=0; if(g>1)g=1; printf \"%.4f\", g }")
            ;;
    esac

    echo "[train_skills] eval ${skill}  eval_fitness=${fitness}  gap=${gap}"
    set_gap "$skill" "$gap"

    local prev_best
    prev_best=$(get_best "$skill")
    if awk "BEGIN { exit !(${fitness} > ${prev_best}) }"; then
        set_best "$skill" "$fitness"
        echo "[train_skills] new best for ${skill}: ${fitness} > ${prev_best}"
        rm -rf "$tmp_dir"
        return 0  # signals "new best found"
    fi

    rm -rf "$tmp_dir"
    return 1  # no improvement
}

# ─── Train one skill round ─────────────────────────────────────────────────
train_skill() {
    local skill="$1"
    local round_id="${SEED}_$(get_rounds "$skill")"
    local run_dir="${SKILLS_DIR}/${skill}/${round_id}"
    local best_pop="${SKILLS_DIR}/${skill}/best_pop.lua"
    local confs
    confs=$(skill_conf "$skill")

    mkdir -p "$run_dir"

    local done_count rem
    if [ -f "${run_dir}/population.lua" ]; then
        done_count=$(read_pop_count "$run_dir")
        rem=$(( BUDGET_PER_SKILL - done_count ))
        if [ "$rem" -le 0 ]; then
            echo "[train_skills] $(stamp)  ${skill}: run already complete"
        else
            echo "[train_skills] $(stamp)  ${skill}: resuming (${done_count} done, ${rem} remaining)"
            $RUN run_headless.lua \
                --seed "$SEED" --players "$rem" --resume "$run_dir" \
                --conf autoplayer_initial_random_population_size=0 \
                $confs
        fi
    elif [ -f "$best_pop" ]; then
        # Vary mutation slightly per round to explore different weight configs.
        local extra_mut
        extra_mut=$(awk "BEGIN { printf \"%.3f\", 0.1 + ($(get_rounds "$skill") % 3) * 0.05 }")
        echo "[train_skills] $(stamp)  ${skill}: starting from best population (mutate_pct=${extra_mut})"
        $RUN run_headless.lua \
            --seed "$SEED" --players "$BUDGET_PER_SKILL" \
            --resume "$best_pop" --clear-history \
            --conf autoplayer_initial_random_population_size=0 \
            --conf "autoplayer_mutate_percentage=${extra_mut}" \
            $confs
        # run_headless writes to runs/neat_b1_<fitness_strategy>/<seed>/
        local strategy_dir="runs/neat_b1_${skill}/${SEED}"
        if [ -d "$strategy_dir" ] && [ ! -f "${run_dir}/population.lua" ]; then
            cp -r "${strategy_dir}/." "${run_dir}/"
        fi
        [ -f "${run_dir}/population.lua" ] && cp "${run_dir}/population.lua" "$best_pop"
    else
        echo "[train_skills] $(stamp)  ${skill}: fresh start"
        $RUN run_headless.lua \
            --seed "$SEED" --players "$BUDGET_PER_SKILL" \
            $confs
        local strategy_dir="runs/neat_b1_${skill}/${SEED}"
        if [ -d "$strategy_dir" ]; then
            cp -r "${strategy_dir}/." "${run_dir}/"
        fi
        [ -f "${run_dir}/population.lua" ] && cp "${run_dir}/population.lua" "$best_pop"
    fi

    local rounds
    rounds=$(( $(get_rounds "$skill") + 1 ))
    set_rounds "$skill" "$rounds"
    echo "[train_skills] $(stamp)  ${skill}: round ${rounds} done"
}

# ─── Helper: collect all current state and write skill_status.json ─────────
update_state_all() {
    local mode="${CURRENT_MODE:-skill}" skill="${CURRENT_SKILL:-}"
    write_state "$mode" "$skill" "$(stamp)" \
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

# ─── Main loop ────────────────────────────────────────────────────────────
CURRENT_MODE="skill"
CURRENT_SKILL=""

echo "[train_skills] $(stamp)  starting skill loop  seed=${SEED}"

while true; do
    check_disk

    # Lightweight eval of all skills to refresh gaps.
    for SKILL in skill_movement skill_unstuck skill_pill_search \
                 skill_ghost_evasion skill_ghost_hunt; do
        eval_skill "$SKILL" || true
    done

    # Check if all gaps are below threshold.
    ALL_READY=true
    for SK in skill_movement skill_unstuck skill_pill_search \
              skill_ghost_evasion skill_ghost_hunt; do
        G=$(get_gap "$SK")
        if ! float_lt "$G" "$GAP_THRESHOLD"; then
            ALL_READY=false; break
        fi
    done

    if $ALL_READY; then
        CURRENT_MODE="full_arena"
        CURRENT_SKILL="stage3_full"
        update_state_all
        echo "[train_skills] $(stamp)  ALL 5 GAPS < ${GAP_THRESHOLD} — running full arena (stage3_full)"

        FULL_DIR="training/skills/full_arena/${SEED}_$(date +%s)"
        mkdir -p "$FULL_DIR"
        START_POP="${SKILLS_DIR}/skill_ghost_evasion/best_pop.lua"

        if [ -f "$START_POP" ]; then
            $RUN run_headless.lua \
                --seed "$SEED" --players "$BUDGET_PER_SKILL" \
                --resume "$START_POP" --clear-history \
                --conf autoplayer_initial_random_population_size=0 \
                --conf-file tools/train_b1.conf \
                --conf-file tools/train_stage3.conf
        else
            $RUN run_headless.lua \
                --seed "$SEED" --players "$BUDGET_PER_SKILL" \
                --conf-file tools/train_b1.conf \
                --conf-file tools/train_stage3.conf
        fi
        prune_skill_runs

    else
        CURRENT_MODE="skill"

        # Pick the skill with the highest gap.
        MAX_GAP="-1"
        CURRENT_SKILL=""
        for SK in skill_movement skill_unstuck skill_pill_search \
                  skill_ghost_evasion skill_ghost_hunt; do
            G=$(get_gap "$SK")
            if awk "BEGIN { exit !(${G} > ${MAX_GAP}) }"; then
                MAX_GAP="$G"; CURRENT_SKILL="$SK"
            fi
        done

        update_state_all
        echo "[train_skills] $(stamp)  gaps: mov=$(get_gap skill_movement)" \
             " uns=$(get_gap skill_unstuck) pil=$(get_gap skill_pill_search)" \
             " gho=$(get_gap skill_ghost_evasion) ghh=$(get_gap skill_ghost_hunt)"
        echo "[train_skills] $(stamp)  selected: ${CURRENT_SKILL} (gap=${MAX_GAP})"

        train_skill "$CURRENT_SKILL"

        # Lightweight eval after training to refresh gap.
        IMPROVED=false
        eval_skill "$CURRENT_SKILL" && IMPROVED=true || true

        # If we got a new best, do a thorough eval and publish.
        if $IMPROVED; then
            publish_best "$CURRENT_SKILL" || true
        fi

        check_disk
        prune_skill_runs
    fi

    # Rotate seed for next round.
    SEED=$(( (SEED + 1) % 1000000 ))
    echo "$SEED" > "$SEED_FILE"
done
