#!/usr/bin/env bash
# tools/train_skills.sh
#
# Autonomous skill-based NEAT training loop for Extincao-5.
#
# ─── Overview ──────────────────────────────────────────────────────────────
#
# Five skills, each with its own population.  On every iteration the loop
# picks the skill with the highest gap and trains it.  When all five gaps
# drop below GAP_THRESHOLD the loop switches to a full-arena stage3 run.
#
# Skills
# ──────
#  skill_movement      arena: 0 ghosts 0 pills   fitness: stage1_movement
#  skill_unstuck       arena: 0 ghosts 0 pills   fitness: skill_unstuck
#  skill_pill_search   arena: 0 ghosts 2 pills   fitness: skill_pill_search
#  skill_ghost_evasion arena: 4 ghosts 0 pills   fitness: stage2_evasion
#  skill_ghost_hunt    arena: 4 ghosts 2 pills   fitness: skill_ghost_hunt
#
# Gap formulas — all in [0, 1]; 0 = matches specialist, 1 = much worse.
# Computed from the per-life metrics emitted by eval_top.lua:
#  skill_movement:      max(0, 1 − cells_per_life   / 30)
#  skill_unstuck:       max(0, 1 − eval_fitness     / 7000)
#  skill_pill_search:   max(0, 1 − pills_per_life   / 1.0)
#  skill_ghost_evasion: max(0, 1 − avg_lifetime_s   / 2.504)
#  skill_ghost_hunt:    max(0, 1 − ghosts_per_life  / 1.0)
#
# Full-arena criterion: all 5 gaps < GAP_THRESHOLD (default 0.30).
#
# Auto-publish flow (after each round that improves the best)
# ────────────────────────────────────────────────────────────
#  1. eval_top.lua: 10 genomes x 500 lives.
#  2. Copy genome to web/extinction/champions/b1_<skill>/ (and portal).
#  3. update_ranking.py: upsert entry in ranking.json (and copy to portal).
#  4. Run three browser pages via tools/anntest.sh (gate).
#  5. If all pass: ~/portal/scripts/deploy_extinction.sh.
#
# NEVER writes champion/genome.json — that is local's exclusive right.
#
# Usage
# ─────
#   bash tools/train_skills.sh          # loops forever; seeds from state file
#   bash tools/train_skills.sh SEED     # start with specific seed
#
# Service: see tools/extincao5-skills.service

set -euo pipefail

# ─── Constants ────────────────────────────────────────────────────────────
SKILLS_DIR="training/skills"
RANKING="web/extinction/champions/ranking.json"
STATE_FILE="web/extinction/skill_status.json"
PORTAL_WEB="${HOME}/portal/web/extinction"
DEPLOY_SCRIPT="${HOME}/portal/scripts/deploy_extinction.sh"
MIN_DISK_MB=400
KEEP_SKILL_RUNS=3   # directories to keep per skill under SKILLS_DIR/<skill>/
KEEP_NEAT_RUNS=3    # directories to keep per strategy under runs/neat_b1_*/
BUDGET_PER_SKILL=5000
EVAL_TOP_N=10
EVAL_LIVES=500
GAP_THRESHOLD="0.30"

# Reference specialist targets for gap calculations.
SPEC_MOVEMENT_CELLS="30"      # cells/life target for no-ghost arena
SPEC_GHOST_LIFETIME="2.504"   # avg lifetime target for ghost-evasion arena
SPEC_PILL_PER_LIFE="1.0"      # pills/life target
SPEC_GHOST_PER_LIFE="1.0"     # ghosts/life target for ghost-hunt arena
SPEC_UNSTUCK_FITNESS="7000"   # cell_changes*10 target (79% motion rate)

RUN="nice -n 19 ionice -c 3 luajit"

mkdir -p "$SKILLS_DIR" "$(dirname "$STATE_FILE")" "$(dirname "$RANKING")"
for SK in skill_movement skill_unstuck skill_pill_search \
          skill_ghost_evasion skill_ghost_hunt; do
    mkdir -p "${SKILLS_DIR}/${SK}"
done

# ─── Helpers ──────────────────────────────────────────────────────────────
stamp() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

float_lt() { awk "BEGIN { exit !($1 < $2) }"; }
float_gt() { awk "BEGIN { exit !($1 > $2) }"; }

# ─── Seed ─────────────────────────────────────────────────────────────────
SEED_FILE="training/skills_seed.txt"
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
    esac
}

# Bug 2 fix: run_headless.lua writes output to runs/<strategy_name>/<seed>/
# where strategy_name = neat_b1_<fitness_mode>.  The fitness mode is set by
# the conf files and is NOT always the same as the skill name.
skill_runs_dir() {
    case "$1" in
        skill_movement)      echo "neat_b1_stage1_movement" ;;
        skill_unstuck)       echo "neat_b1_skill_unstuck" ;;
        skill_pill_search)   echo "neat_b1_skill_pill_search" ;;
        skill_ghost_evasion) echo "neat_b1_stage2_evasion" ;;
        skill_ghost_hunt)    echo "neat_b1_skill_ghost_hunt" ;;
    esac
}

# ─── Disk management ──────────────────────────────────────────────────────
# Bug 1 fix: use find rather than ls|grep so empty dirs never trigger set -e.
prune_dirs() {
    # Keeps the newest $2 subdirectories under $1; removes older ones.
    local parent="$1" keep="${2:-3}"
    local d count=0
    local dirs=()
    while IFS= read -r -d '' d; do
        dirs+=("$d")
    done < <(find "$parent" -maxdepth 1 -mindepth 1 -type d -print0 2>/dev/null \
             | sort -rz)   # newest first (sort by name desc; for timestamps this is newest)
    for d in "${dirs[@]}"; do
        count=$(( count + 1 ))
        if [ "$count" -gt "$keep" ]; then
            echo "[train_skills] pruning: ${d}"
            rm -rf "$d"
        fi
    done
}

# Bug 7 fix: also prune runs/neat_b1_*/<seed> directories which grow
# 3-8 MB per round and were never cleaned before this fix.
prune_runs_dir() {
    local SK runs_subdir
    for SK in skill_movement skill_unstuck skill_pill_search \
              skill_ghost_evasion skill_ghost_hunt; do
        runs_subdir=$(skill_runs_dir "$SK")
        if [ -d "runs/${runs_subdir}" ]; then
            prune_dirs "runs/${runs_subdir}" "$KEEP_NEAT_RUNS"
        fi
    done
}

prune_skill_runs() {
    local SK
    for SK in skill_movement skill_unstuck skill_pill_search \
              skill_ghost_evasion skill_ghost_hunt; do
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
    "best_fitness": "best eval_fitness seen for this skill so far",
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

# ─── Lightweight eval: refresh gap and best_fitness for one skill ──────────
TRAIN_IMPROVED=false

eval_skill() {
    local skill="$1"
    local best_dir="${SKILLS_DIR}/${skill}/best"
    [ -d "$best_dir" ] && [ -f "${best_dir}/population.lua" ] || return 0

    local confs
    confs=$(skill_conf "$skill")
    local tmp_dir="${SKILLS_DIR}/${skill}/eval_$$"
    mkdir -p "$tmp_dir"

    local log
    log=$(luajit tools/eval_top.lua "${best_dir}/population.lua" 5 50 \
              "$tmp_dir" $confs 2>&1) || true
    rm -rf "$tmp_dir"

    local best_line
    best_line=$(echo "$log" | grep '^\[eval_top\] best' | head -1)
    [ -n "$best_line" ] || return 0

    local fitness cells lifetime pills ghosts gap
    fitness =$(parse_metric "$best_line" "eval_fitness")
    cells   =$(parse_metric "$best_line" "cells_per_life")
    lifetime=$(parse_metric "$best_line" "avg_lifetime_s")
    pills   =$(parse_metric "$best_line" "pills_per_life")
    ghosts  =$(parse_metric "$best_line" "ghosts_per_life")

    # Bug 6 fix: gaps use direct per-life metrics, not proxies from fitness.
    case "$skill" in
        skill_movement)
            # Bug 6 fix: compare cells/life against a no-ghost arena target.
            gap=$(awk "BEGIN { g=1-${cells}/${SPEC_MOVEMENT_CELLS}; \
                               if(g<0)g=0; printf \"%.4f\",g }")
            ;;
        skill_unstuck)
            # Bug 5 fix: target 7000 is within the map's reachable range (~8840).
            gap=$(awk "BEGIN { g=1-${fitness}/${SPEC_UNSTUCK_FITNESS}; \
                               if(g<0)g=0; if(g>1)g=1; printf \"%.4f\",g }")
            ;;
        skill_pill_search)
            # Bug 6 fix: use pills/life directly so exploration alone cannot
            # close the gap without eating a pill.
            gap=$(awk "BEGIN { g=1-${pills}/${SPEC_PILL_PER_LIFE}; \
                               if(g<0)g=0; if(g>1)g=1; printf \"%.4f\",g }")
            ;;
        skill_ghost_evasion)
            gap=$(awk "BEGIN { g=1-${lifetime}/${SPEC_GHOST_LIFETIME}; \
                               if(g<0)g=0; printf \"%.4f\",g }")
            ;;
        skill_ghost_hunt)
            # Bug 6 fix: use ghosts/life directly.
            gap=$(awk "BEGIN { g=1-${ghosts}/${SPEC_GHOST_PER_LIFE}; \
                               if(g<0)g=0; if(g>1)g=1; printf \"%.4f\",g }")
            ;;
        *) gap="1.0" ;;
    esac

    echo "[train_skills] eval ${skill}  eval_fitness=${fitness}" \
         " cells=${cells} lifetime=${lifetime} pills=${pills} ghosts=${ghosts}" \
         " gap=${gap}"
    set_gap "$skill" "$gap"

    local prev_best
    prev_best=$(get_best "$skill")
    if float_gt "${fitness:-0}" "${prev_best}"; then
        set_best "$skill" "$fitness"
        echo "[train_skills] new best for ${skill}: ${fitness} > ${prev_best}"
        return 0   # signals "new best"
    fi
    return 1
}

# ─── Train one skill round ─────────────────────────────────────────────────
# Bug 2 fix: use skill_runs_dir() to find the actual runs/ output directory.
# Bug 3 fix: --resume takes the best/ directory (not population.lua file);
#            only copy to best/ when the new run is strictly better.
train_skill() {
    local skill="$1"
    TRAIN_IMPROVED=false
    local best_dir="${SKILLS_DIR}/${skill}/best"
    local confs runs_subdir run_out_dir
    confs=$(skill_conf "$skill")
    runs_subdir=$(skill_runs_dir "$skill")
    run_out_dir="runs/${runs_subdir}/${SEED}"
    mkdir -p "$run_out_dir"

    if [ -d "$best_dir" ] && [ -f "${best_dir}/population.lua" ]; then
        echo "[train_skills] $(stamp)  ${skill}: resume from best"
        # Bug 3 fix: pass directory (not the population.lua file) to --resume.
        $RUN run_headless.lua \
            --seed "$SEED" --players "$BUDGET_PER_SKILL" \
            --resume "$best_dir" --clear-history \
            --conf autoplayer_initial_random_population_size=0 \
            $confs
    else
        echo "[train_skills] $(stamp)  ${skill}: fresh start"
        $RUN run_headless.lua \
            --seed "$SEED" --players "$BUDGET_PER_SKILL" \
            $confs
    fi

    # run_headless.lua wrote to runs/<runs_subdir>/<seed>/.
    # Bug 3 fix: only replace best/ if the new run is strictly better.
    if [ -f "${run_out_dir}/population.lua" ]; then
        local new_fitness prev_best
        new_fitness=$(luajit -e "
            local ok, t = pcall(loadfile, '${run_out_dir}/population.lua')
            if not ok or not t then io.write('0'); return end
            t = t()
            local b = -math.huge
            for _, g in ipairs(t and t.population or {}) do
                if (g.fitness or 0) > b then b = g.fitness end
            end
            if b == -math.huge then b = 0 end
            io.write(tostring(b))
        " 2>/dev/null || echo "0")
        prev_best=$(get_best "$skill")
        if float_gt "${new_fitness}" "${prev_best}"; then
            mkdir -p "$best_dir"
            cp -r "${run_out_dir}/." "${best_dir}/"
            set_best "$skill" "$new_fitness"
            echo "[train_skills] $(stamp)  ${skill}: best updated  ${new_fitness} > ${prev_best}"
            TRAIN_IMPROVED=true
        else
            echo "[train_skills] $(stamp)  ${skill}: run did not improve (${new_fitness} <= ${prev_best})"
        fi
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

# ─── Publish a skill's best genome to ranking and deploy ─────────────────
# Bug 4 fix: copy files into the portal web dir before calling deploy, so
# deploy_extinction.sh finds the latest versions.
publish_best() {
    local skill="$1"
    local best_dir="${SKILLS_DIR}/${skill}/best"
    [ -d "$best_dir" ] && [ -f "${best_dir}/population.lua" ] || {
        echo "[train_skills] publish: no best population yet for ${skill}"
        return 1
    }

    local confs
    confs=$(skill_conf "$skill")
    local pub_dir="${SKILLS_DIR}/${skill}/publish_$$"
    mkdir -p "$pub_dir"

    echo "[train_skills] $(stamp)  publish ${skill}: full eval (${EVAL_TOP_N}x${EVAL_LIVES} lives)"
    local log best_line fitness cells lifetime pills ghosts
    log=$(luajit tools/eval_top.lua "${best_dir}/population.lua" \
              "$EVAL_TOP_N" "$EVAL_LIVES" "$pub_dir" $confs 2>&1) || true
    echo "$log" | tail -4

    best_line=$(echo "$log" | grep '^\[eval_top\] best' | head -1)
    fitness =$(parse_metric "$best_line" "eval_fitness")
    cells   =$(parse_metric "$best_line" "cells_per_life")
    lifetime=$(parse_metric "$best_line" "avg_lifetime_s")
    pills   =$(parse_metric "$best_line" "pills_per_life")
    ghosts  =$(parse_metric "$best_line" "ghosts_per_life")

    local genome_src="${pub_dir}/genome.json"
    if [ ! -f "$genome_src" ]; then
        echo "[train_skills] publish: eval_top produced no genome — skipping" >&2
        rm -rf "$pub_dir"; return 1
    fi

    local entry_id="b1_${skill}"
    local champ_dir="web/extinction/champions/${entry_id}"
    mkdir -p "$champ_dir"
    cp "$genome_src" "${champ_dir}/genome.json"
    [ -f "${pub_dir}/vectors.json" ] && \
        cp "${pub_dir}/vectors.json" "${champ_dir}/vectors.json" || true

    local genome_path="champions/${entry_id}/genome.json"
    local display_name="b1 ${skill} (auto)"
    local n_lives=$(( EVAL_TOP_N * EVAL_LIVES ))

    # Bug 8 fix: pass the direct per-life metrics to update_ranking.py so
    # the ranking entry has cells/lifetime/pills/ghosts filled in.
    python3 tools/update_ranking.py \
        "$RANKING" "$entry_id" "$display_name" "$skill" \
        "$genome_path" "$fitness" "$n_lives" \
        "$cells" "$lifetime" "$pills" "$ghosts" \
        && echo "[train_skills] ranking.json updated: ${entry_id}  eval_fitness=${fitness}" \
        || { echo "[train_skills] WARNING: ranking.json update failed" >&2; rm -rf "$pub_dir"; return 1; }

    update_state_all

    # Bug 4 fix: mirror the files the portal serves before running deploy.
    if [ -d "$PORTAL_WEB" ]; then
        echo "[train_skills] $(stamp)  copying to portal"
        mkdir -p "${PORTAL_WEB}/champions/${entry_id}"
        cp "${champ_dir}/genome.json"   "${PORTAL_WEB}/champions/${entry_id}/genome.json"
        [ -f "${champ_dir}/vectors.json" ] && \
            cp "${champ_dir}/vectors.json" "${PORTAL_WEB}/champions/${entry_id}/vectors.json" || true
        cp "$RANKING"    "${PORTAL_WEB}/champions/ranking.json"
        cp "$STATE_FILE" "${PORTAL_WEB}/skill_status.json"
    else
        echo "[train_skills] portal web dir not found at ${PORTAL_WEB} — skipping mirror"
    fi

    if run_page_tests; then
        if [ -x "$DEPLOY_SCRIPT" ]; then
            echo "[train_skills] $(stamp)  deploying"
            "$DEPLOY_SCRIPT" \
                && echo "[train_skills] deploy OK" \
                || echo "[train_skills] WARNING: deploy exited non-zero" >&2
        else
            echo "[train_skills] deploy script absent — no deploy"
        fi
    else
        echo "[train_skills] WARNING: page tests failed — NOT deploying" >&2
        rm -rf "$pub_dir"
        return 1
    fi

    rm -rf "$pub_dir"
    return 0
}

# ─── Main loop ────────────────────────────────────────────────────────────
CURRENT_MODE="skill"
CURRENT_SKILL=""

echo "[train_skills] $(stamp)  starting skill loop  seed=${SEED}"

while true; do
    check_disk

    # Refresh gaps for all skills.
    for SK in skill_movement skill_unstuck skill_pill_search \
              skill_ghost_evasion skill_ghost_hunt; do
        eval_skill "$SK" || true
    done

    # Check full-arena criterion.
    ALL_READY=true
    for SK in skill_movement skill_unstuck skill_pill_search \
              skill_ghost_evasion skill_ghost_hunt; do
        if ! float_lt "$(get_gap "$SK")" "$GAP_THRESHOLD"; then
            ALL_READY=false; break
        fi
    done

    if $ALL_READY; then
        CURRENT_MODE="full_arena"; CURRENT_SKILL="stage3_full"
        update_state_all
        echo "[train_skills] $(stamp)  ALL 5 GAPS < ${GAP_THRESHOLD} — running full arena"
        $RUN run_headless.lua \
            --seed "$SEED" --players "$BUDGET_PER_SKILL" \
            --conf-file tools/train_b1.conf \
            --conf-file tools/train_stage3.conf
        prune_skill_runs
        prune_runs_dir
    else
        CURRENT_MODE="skill"

        # Pick the skill with the highest gap.
        MAX_GAP="-1"; CURRENT_SKILL=""
        for SK in skill_movement skill_unstuck skill_pill_search \
                  skill_ghost_evasion skill_ghost_hunt; do
            G=$(get_gap "$SK")
            if float_gt "$G" "$MAX_GAP"; then MAX_GAP="$G"; CURRENT_SKILL="$SK"; fi
        done

        update_state_all
        echo "[train_skills] $(stamp)  selected: ${CURRENT_SKILL} (gap=${MAX_GAP})"

        train_skill "$CURRENT_SKILL"

        # Quick re-eval after training to refresh the gap.
        eval_skill "$CURRENT_SKILL" && TRAIN_IMPROVED=true || true

        if $TRAIN_IMPROVED; then
            publish_best "$CURRENT_SKILL" || true
        fi

        check_disk
        prune_skill_runs
        prune_runs_dir
    fi

    SEED=$(( (SEED + 1) % 1000000 ))
    echo "$SEED" > "$SEED_FILE"
done
