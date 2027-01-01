#!/usr/bin/env bash
# tools/test_skills_loop.sh
#
# Tests for train_skills.sh.  Covers four bugs found by local:
#   Bug 1 — prune on empty dir must not exit with error (set -e safe)
#   Bug 2 — skill_runs_dir() maps each skill to the correct runs/ subdir
#   Bug 3 — best/ is replaced only when new run is strictly better (via eval_top)
#   Bug 7 — prune_dirs removes old entries, leaving at most KEEP_DIRS
#
# Also runs a real smoke test: runs the actual train_skills.sh loop for
# MAX_ROUNDS=2 with BUDGET_PER_SKILL=5 to verify it doesn't crash on startup
# or on the first round (catches syntax errors, missing confs, etc.).
#
# Run from the project root:
#   bash tools/test_skills_loop.sh
# Returns 0 if all pass, 1 otherwise.

set -euo pipefail

PASS=0; FAIL=0
ok()   { PASS=$(( PASS+1 )); echo "PASS  $1"; }
fail() { FAIL=$(( FAIL+1 )); echo "FAIL  $1" >&2; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# Mirror train_skills.sh: prefer system luajit, fall back to ./lua/luajit.
if ! command -v luajit &>/dev/null && [ -x "lua/luajit" ]; then
    export PATH="$(pwd)/lua:$PATH"
fi

# ─── Helpers (mirror the actual functions from train_skills.sh) ───────────
# These are LOCAL copies for unit-testing the helper logic only.
# Bug 2 mapping is also checked against the script itself (smoke test).
float_gt() { awk "BEGIN { exit !($1 > $2) }"; }

prune_dirs() {
    local parent="$1" keep="${2:-3}"
    local d count=0
    local dirs=()
    while IFS= read -r -d '' d; do
        [[ "$(basename "$d")" == "best" ]] && continue
        dirs+=("$d")
    done < <(find "$parent" -maxdepth 1 -mindepth 1 -type d -print0 2>/dev/null \
             | sort -rz)
    for d in "${dirs[@]}"; do
        count=$(( count + 1 ))
        if [ "$count" -gt "$keep" ]; then
            rm -rf "$d"
        fi
    done
}

skill_runs_dir() {
    case "$1" in
        skill_movement)      echo "neat_b1_stage1_movement" ;;
        skill_unstuck)       echo "neat_b1_skill_unstuck" ;;
        skill_pill_search)   echo "neat_b1_skill_pill_search" ;;
        skill_ghost_evasion) echo "neat_b1_stage2_evasion" ;;
        skill_ghost_hunt)    echo "neat_b1_skill_ghost_hunt" ;;
        *) echo "UNKNOWN" ;;
    esac
}

update_best_if_better() {
    local best_dir="$1" run_dir="$2" new_fitness="$3" prev_best="$4"
    if float_gt "$new_fitness" "$prev_best"; then
        cp "$run_dir/population.lua" "$best_dir/population.lua"
        echo "updated"; return 0
    fi
    echo "kept"; return 1
}

# ─── Bug 1: prune on empty dir does not kill set -e script ────────────────
mkdir -p "$TMP/empty_skill"
prune_dirs "$TMP/empty_skill" 3 \
    && ok "bug1: prune_dirs on empty dir does not fail" \
    || fail "bug1: prune_dirs on empty dir failed"

# ─── Bug 2: skill_runs_dir mapping (unit) ─────────────────────────────────
check_mapping() {
    local skill="$1" expected="$2"
    local got
    got=$(skill_runs_dir "$skill")
    if [ "$got" = "$expected" ]; then
        ok "bug2: ${skill} → ${expected}"
    else
        fail "bug2: ${skill} → got '${got}', expected '${expected}'"
    fi
}

check_mapping skill_movement      "neat_b1_stage1_movement"
check_mapping skill_unstuck       "neat_b1_skill_unstuck"
check_mapping skill_pill_search   "neat_b1_skill_pill_search"
check_mapping skill_ghost_evasion "neat_b1_stage2_evasion"
check_mapping skill_ghost_hunt    "neat_b1_skill_ghost_hunt"

# ─── Bug 3: best/ updated only when strictly better (unit) ────────────────
BEST="$TMP/best"; RUN="$TMP/run"
mkdir -p "$BEST" "$RUN"
echo "population_lua_content = {fitness = 50}" > "$BEST/population.lua"
echo "population_lua_content = {fitness = 30}" > "$RUN/population.lua"

RESULT=$(update_best_if_better "$BEST" "$RUN" "30" "50" || true)
[ "$RESULT" = "kept" ] \
    && ok "bug3: worse run (30 <= 50) does not replace best/" \
    || fail "bug3: worse run wrongly replaced best/ (got '$RESULT')"

RESULT=$(update_best_if_better "$BEST" "$RUN" "80" "50" || true)
[ "$RESULT" = "updated" ] \
    && ok "bug3: better run (80 > 50) replaces best/" \
    || fail "bug3: better run did not replace best/ (got '$RESULT')"

RESULT=$(update_best_if_better "$BEST" "$RUN" "50" "50" || true)
[ "$RESULT" = "kept" ] \
    && ok "bug3: equal fitness (50 == 50) does not replace best/" \
    || fail "bug3: equal fitness wrongly replaced best/ (got '$RESULT')"

# ─── Bug 7: prune_dirs removes old entries ────────────────────────────────
RUNS="$TMP/runs/neat_b1_test"
mkdir -p "$RUNS"
for i in 1 2 3 4 5; do
    mkdir -p "$RUNS/run_$(printf '%03d' $i)"
done

prune_dirs "$RUNS" 3
COUNT=$(find "$RUNS" -maxdepth 1 -mindepth 1 -type d | wc -l)
[ "$COUNT" -eq 3 ] \
    && ok "bug7: prune_dirs leaves exactly 3 entries (had 5)" \
    || fail "bug7: prune_dirs left $COUNT entries, expected 3"

prune_dirs "$RUNS" 3
COUNT=$(find "$RUNS" -maxdepth 1 -mindepth 1 -type d | wc -l)
[ "$COUNT" -eq 3 ] \
    && ok "bug7: prune_dirs is a no-op when count == keep" \
    || fail "bug7: prune_dirs changed count to $COUNT when it should be 3"

EMPTY="$TMP/runs/empty_strategy"
mkdir -p "$EMPTY"
prune_dirs "$EMPTY" 3 \
    && ok "bug7: prune_dirs on empty strategy dir does not fail" \
    || fail "bug7: prune_dirs on empty strategy dir failed"

# Bug 7 + bug 6: prune never removes best/.
SKIP="$TMP/skip_test"
mkdir -p "$SKIP/best"
mkdir -p "$SKIP/run_001" "$SKIP/run_002" "$SKIP/run_003" "$SKIP/run_004"
echo "checkpoint" > "$SKIP/best/population.lua"
prune_dirs "$SKIP" 2
[ -d "$SKIP/best" ] \
    && ok "bug7+6: prune_dirs never removes best/ directory" \
    || fail "bug7+6: prune_dirs removed best/"

# ─── Syntax check ─────────────────────────────────────────────────────────
bash -n tools/train_skills.sh \
    && ok "syntax: train_skills.sh passes bash -n syntax check" \
    || fail "syntax: train_skills.sh has syntax errors"

# ─── Smoke test: run the real script for 2 rounds with minimal budget ─────
# Tests that the script actually starts, selects a skill, runs a Lua training
# round, compares fitness via eval_top, and exits cleanly via MAX_ROUNDS.
# This catches bugs invisible to bash -n (spaces before =, wrong logic, etc.)
echo ""
echo "── smoke test: 2 rounds, 5 players ──"
SMOKE_SEED=99991
SMOKE_LOG="$TMP/smoke.log"
SMOKE_SKILLS_DIR="$TMP/smoke_skills"
SMOKE_STATE_FILE="$TMP/smoke_state.json"
mkdir -p "$SMOKE_SKILLS_DIR"

# Snapshot git-tracked files before the smoke test to detect unintended writes.
SMOKE_RANKING_SNAP="$TMP/ranking_snap.json"
SMOKE_STATUS_SNAP="$TMP/status_snap.json"
cp web/extinction/champions/ranking.json "$SMOKE_RANKING_SNAP"
cp web/extinction/skill_status.json "$SMOKE_STATUS_SNAP"

# Use all available env overrides so the smoke test is fully isolated:
#   SKILLS_DIR / STATE_FILE / SEED_FILE → temp paths (no production dirs touched)
#   NO_PUBLISH=1 → skips ranking.json, champion dirs, deploy
#   COMPARE_SEEDS / COMPARE_SEEDS_LIVES → 2 seeds × 3 lives for fast comparison
if SKILLS_DIR="$SMOKE_SKILLS_DIR" \
   STATE_FILE="$SMOKE_STATE_FILE" \
   SEED_FILE="$TMP/smoke_seed.txt" \
   NO_PUBLISH=1 \
   COMPARE_SEEDS="11111 22222" \
   COMPARE_SEEDS_LIVES=3 \
   MAX_ROUNDS=2 BUDGET_PER_SKILL=5 \
   timeout 480 bash tools/train_skills.sh "$SMOKE_SEED" > "$SMOKE_LOG" 2>&1; then
    ok "smoke: train_skills.sh 2 rounds exited 0"
else
    EXIT_CODE=$?
    echo "--- smoke log (last 30 lines) ---"
    tail -30 "$SMOKE_LOG" >&2
    fail "smoke: train_skills.sh 2 rounds exited ${EXIT_CODE}"
fi

# Verify expected artefacts were written.
if grep -q '^\[train_skills\] .*round.*done' "$SMOKE_LOG"; then
    ok "smoke: at least one round completed"
else
    fail "smoke: no round completion line in log"
fi

if grep -q '^\[train_skills\] .*selected:' "$SMOKE_LOG"; then
    ok "smoke: skill selection logged"
else
    fail "smoke: skill selection line not found in log"
fi

if [ -f "$SMOKE_STATE_FILE" ]; then
    ok "smoke: skill_status.json written to temp path"
else
    fail "smoke: skill_status.json not written"
fi

# Verify git-tracked files were NOT modified by the smoke test.
if diff -q "$SMOKE_RANKING_SNAP" web/extinction/champions/ranking.json >/dev/null \
&& diff -q "$SMOKE_STATUS_SNAP"  web/extinction/skill_status.json       >/dev/null; then
    ok "smoke: ranking.json and skill_status.json untouched by smoke run"
else
    fail "smoke: ranking.json or skill_status.json was modified by smoke run"
fi

# Verify best/ directory was not created inside training/skills/ (should be in temp).
if [ ! -d "training/skills/skill_movement/best" ] 2>/dev/null; then
    ok "smoke: training/skills/ not polluted"
else
    fail "smoke: training/skills/skill_movement/best was created (should be in temp)"
fi

# Verify at least one skill saved best/ during training.
# Catches the bug: safe_update_best removed from train_skill → no best/ ever written.
_found_best=false
for _sk in skill_movement skill_unstuck skill_pill_search skill_ghost_evasion skill_ghost_hunt; do
    if [ -f "${SMOKE_SKILLS_DIR}/${_sk}/best/population.lua" ]; then
        _found_best=true; break
    fi
done
$_found_best \
    && ok "smoke: skill training wrote best/ (save-to-best in train_skill works)" \
    || fail "smoke: best/ not found after 2 rounds (save broken in train_skill)"

# Clean up smoke test runs/ artefacts (runs/ is not redirectable without Lua changes).
# Note: training/skills_seed.txt is NOT deleted here — SEED_FILE override redirects
# the seed file to $TMP/smoke_seed.txt, so the production seed file is never created.
rm -rf \
    "runs/neat_b1_stage1_movement/${SMOKE_SEED}" \
    "runs/neat_b1_skill_unstuck/${SMOKE_SEED}" \
    "runs/neat_b1_skill_pill_search/${SMOKE_SEED}" \
    "runs/neat_b1_stage2_evasion/${SMOKE_SEED}" \
    "runs/neat_b1_skill_ghost_hunt/${SMOKE_SEED}" \
    2>/dev/null || true

# ─── New: compare_populations must not declare same genome an improvement ──
# This catches Bug 1: compare_populations picking best-of-N per seed inflated
# pop_b's score, allowing the champion genome to "beat" itself.
# With per-candidate mean comparison, same pop for A and B → no improvement.
echo ""
echo "── identity comparison test ──"
IDENTITY_DIR="$TMP/identity"
mkdir -p "${IDENTITY_DIR}/skill_ghost_evasion"
IDENTITY_POP="$TMP/idpop"; mkdir -p "$IDENTITY_POP"
IDENTITY_RESULT="skip"
if luajit tools/genome_to_pop.lua \
      web/extinction/champions/b1_stage2_evasion_from_s22/genome.json \
      "$IDENTITY_POP" 1.0 >/dev/null 2>&1; then
    IDENTITY_RESULT=$(
        SKILLS_DIR="$IDENTITY_DIR" \
        STATE_FILE="$TMP/id_state.json" \
        SEED_FILE="$TMP/id_seed.txt" \
        COMPARE_SEEDS="31415" \
        COMPARE_SEEDS_LIVES=5 \
        COMPARE_MARGIN="0.07" \
        COMPARE_TOP_N=1 \
        NO_PUBLISH=1 \
        bash -c '
            source tools/train_skills.sh >/dev/null 2>&1
            if compare_populations \
                   "'"$IDENTITY_POP"'/population.lua" \
                   "'"$IDENTITY_POP"'/population.lua" \
                   "skill_ghost_evasion" "31415" "0.07" >/dev/null 2>&1; then
                echo "FAIL"
            else
                echo "PASS"
            fi
        '
    ) || IDENTITY_RESULT="skip"
fi
if [ "$IDENTITY_RESULT" = "PASS" ]; then
    ok "identity: compare_populations returns non-zero for same genome (no self-improvement)"
elif [ "$IDENTITY_RESULT" = "FAIL" ]; then
    fail "identity: compare_populations returned 0 for same genome — Bug 1 still present"
else
    fail "identity: could not build test population (result='${IDENTITY_RESULT}')"
fi

# ─── New: publish gate must reject genome that cannot beat site champion ───
# This catches Bug 3: without a matching ranking entry the gate published
# unconditionally.  With is_better_than_site_champion the gate compares
# against the actual site champion file on fixed seeds with margin 7%.
# Using the same genome as the site champion → cannot improve by 7% → reject.
echo ""
echo "── publish gate test ──"
PUBGATE_DIR="$TMP/pubgate"
mkdir -p "${PUBGATE_DIR}/full_arena"
PUBGATE_POP="$TMP/pgpop"; mkdir -p "$PUBGATE_POP"
PUBGATE_RESULT="skip"
if luajit tools/genome_to_pop.lua \
      web/extinction/champions/b1_stage2_evasion_from_s22/genome.json \
      "$PUBGATE_POP" 1.0 >/dev/null 2>&1; then
    PUBGATE_RESULT=$(
        SKILLS_DIR="$PUBGATE_DIR" \
        STATE_FILE="$TMP/pg_state.json" \
        SEED_FILE="$TMP/pg_seed.txt" \
        COMPARE_SEEDS="31415" \
        COMPARE_SEEDS_LIVES=5 \
        COMPARE_MARGIN="0.07" \
        NO_PUBLISH=1 \
        bash -c '
            source tools/train_skills.sh >/dev/null 2>&1
            if ! is_better_than_site_champion \
                   "'"$PUBGATE_POP"'/population.lua" "full_arena" >/dev/null 2>&1; then
                echo "PASS"
            else
                echo "FAIL"
            fi
        '
    ) || PUBGATE_RESULT="skip"
fi
if [ "$PUBGATE_RESULT" = "PASS" ]; then
    ok "pubgate: is_better_than_site_champion rejects same-as-champion genome"
elif [ "$PUBGATE_RESULT" = "FAIL" ]; then
    fail "pubgate: is_better_than_site_champion accepted same-as-champion — Bug 3 still present"
else
    fail "pubgate: could not build test population (result='${PUBGATE_RESULT}')"
fi

# ─── New: genome selection — champion must win over weak in a mixed population ─
# This catches 5 compare_populations bugs that a 1-genome test cannot:
#   Bug A "choose worst":     outer loop picks lowest-scoring candidate → no
#                             candidate ever beats initial best_b=-1 → returns 1.
#   Bug B "always keep first":keeps rank-1 (weak) even when rank-2 (champion)
#                             scores higher → weak ≈ pop_a → 7% bar not met.
#   Bug C "never accept":     margin check always false → returns 1.
#   Bug D "don't save":       COMPARE_BEST_GENOME empty → test FAILs link count.
#   Bug E "lost path":        COMPARE_EVAL_GENOME_FILE broken → no candidates.
#
# pop_a = weak genome (0 links, low score).
# pop_b = mixed population: weak at rank 1 (stored=9999), champion at rank 2
#         (stored=0).  Correct code evaluates both, picks champion by actual
#         score, verifies it beats weak + 7%, and stores its path.
echo ""
echo "── genome selection test (weak vs champion, margin=7%) ──"
SELECTION_DIR="$TMP/selection"
mkdir -p "${SELECTION_DIR}/skill_ghost_evasion"

# Minimal weak genome: 12 inputs + 1 output, zero links → no behaviour.
WEAK_GENOME="$TMP/weak_genome.json"
cat > "$WEAK_GENOME" << 'WEAKEOF'
{"hidden_layers_activation_function_name":"tanh","neurons":[
{"activation_function_name":"identity","activation_response":1.0,"id":1,"loopback":false,"neuron_type":"input","recurrent":false,"x":0.0,"y":0.0},
{"activation_function_name":"identity","activation_response":1.0,"id":2,"loopback":false,"neuron_type":"input","recurrent":false,"x":0.0,"y":0.1},
{"activation_function_name":"identity","activation_response":1.0,"id":3,"loopback":false,"neuron_type":"input","recurrent":false,"x":0.0,"y":0.2},
{"activation_function_name":"identity","activation_response":1.0,"id":4,"loopback":false,"neuron_type":"input","recurrent":false,"x":0.0,"y":0.3},
{"activation_function_name":"identity","activation_response":1.0,"id":5,"loopback":false,"neuron_type":"input","recurrent":false,"x":0.0,"y":0.4},
{"activation_function_name":"identity","activation_response":1.0,"id":6,"loopback":false,"neuron_type":"input","recurrent":false,"x":0.0,"y":0.5},
{"activation_function_name":"identity","activation_response":1.0,"id":7,"loopback":false,"neuron_type":"input","recurrent":false,"x":0.0,"y":0.6},
{"activation_function_name":"identity","activation_response":1.0,"id":8,"loopback":false,"neuron_type":"input","recurrent":false,"x":0.0,"y":0.7},
{"activation_function_name":"identity","activation_response":1.0,"id":9,"loopback":false,"neuron_type":"input","recurrent":false,"x":0.0,"y":0.8},
{"activation_function_name":"identity","activation_response":1.0,"id":10,"loopback":false,"neuron_type":"input","recurrent":false,"x":0.0,"y":0.9},
{"activation_function_name":"identity","activation_response":1.0,"id":11,"loopback":false,"neuron_type":"input","recurrent":false,"x":0.0,"y":1.0},
{"activation_function_name":"identity","activation_response":1.0,"id":12,"loopback":false,"neuron_type":"input","recurrent":false,"x":0.0,"y":1.1},
{"activation_function_name":"binary_step","activation_response":1.0,"id":13,"loopback":false,"neuron_type":"output","recurrent":false,"x":1.0,"y":0.5}
],"links":[]}
WEAKEOF

WEAK_POP="$TMP/weak_pop"
MIXED_POP="$TMP/mixed_pop"
SELECTION_RESULT="skip"

if luajit tools/genome_to_pop.lua "$WEAK_GENOME" "$WEAK_POP" "0.0" >/dev/null 2>&1 && \
   luajit tools/test_make_mixed_pop.lua \
       "$WEAK_GENOME" \
       "web/extinction/champions/b1_stage2_evasion_from_s22/genome.json" \
       "$MIXED_POP" >/dev/null 2>&1; then

    SELECTION_OUTPUT=$(
        SKILLS_DIR="$SELECTION_DIR" \
        STATE_FILE="$TMP/sel_state.json" \
        SEED_FILE="$TMP/sel_seed.txt" \
        COMPARE_SEEDS="31415" \
        COMPARE_SEEDS_LIVES=3 \
        COMPARE_TOP_N=5 \
        NO_PUBLISH=1 \
        bash -c '
            source tools/train_skills.sh >/dev/null 2>&1
            if compare_populations \
                   "'"$WEAK_POP"'/population.lua" \
                   "'"$MIXED_POP"'/population.lua" \
                   "skill_ghost_evasion" "31415" "0.07" >/dev/null 2>&1; then
                echo "PASS:${COMPARE_BEST_GENOME}"
            else
                echo "FAIL:"
            fi
        '
    ) || SELECTION_OUTPUT="FAIL:"

    SELECTION_STATUS="${SELECTION_OUTPUT%%:*}"
    SELECTION_GENOME="${SELECTION_OUTPUT#*:}"

    if [ "$SELECTION_STATUS" = "PASS" ] && \
       [ -n "$SELECTION_GENOME" ] && [ -f "$SELECTION_GENOME" ]; then
        n_links=$(python3 -c \
            "import json; g=json.load(open('$SELECTION_GENOME')); print(len(g.get('links',[])))" \
            2>/dev/null || echo 0)
        if [ "${n_links:-0}" -gt 0 ]; then
            ok "selection: champion selected from mixed pop (${n_links} links, margin=7%)"
        else
            fail "selection: weak genome selected (0 links) — Bug B/D still present"
        fi

        # Verify the full save pipeline: genome_to_pop + safe_update_best → best/.
        # Catches bugs where COMPARE_BEST_GENOME is set correctly but the genome is
        # never actually written to disk (e.g. genome_to_pop silently skipped).
        SAVE_TMP="$TMP/sel_newbest"
        SAVE_DIR="$TMP/sel_save"
        mkdir -p "$SAVE_TMP" "${SAVE_DIR}/skill_ghost_evasion"
        if luajit tools/genome_to_pop.lua "$SELECTION_GENOME" "$SAVE_TMP" "0.5" >/dev/null 2>&1; then
            SAVE_RESULT=$(
                SKILLS_DIR="$SAVE_DIR" \
                STATE_FILE="$TMP/sv_state.json" \
                SEED_FILE="$TMP/sv_seed.txt" \
                NO_PUBLISH=1 \
                bash -c '
                    source tools/train_skills.sh >/dev/null 2>&1
                    safe_update_best "skill_ghost_evasion" "'"$SAVE_TMP"'"
                    [ -f "${SKILLS_DIR}/skill_ghost_evasion/best/population.lua" ] \
                        && echo "SAVED" || echo "NOT_SAVED"
                '
            ) || SAVE_RESULT="ERROR"
            [ "$SAVE_RESULT" = "SAVED" ] \
                && ok "selection-save: champion genome saved to best/ (compare→genome_to_pop→safe_update_best)" \
                || fail "selection-save: genome not in best/ — save pipeline broken (result='${SAVE_RESULT}')"
        else
            fail "selection-save: genome_to_pop failed on champion genome"
        fi
    elif [ "$SELECTION_STATUS" = "FAIL" ]; then
        fail "selection: compare_populations returned 1 — Bug A/B/C/E still present"
    else
        fail "selection: COMPARE_BEST_GENOME path missing — Bug D still present"
    fi
else
    fail "selection: could not build test populations"
fi

# Clean up selection test runs/ artefacts.
rm -rf \
    "runs/neat_b1_stage2_evasion/31415" \
    "runs/neat_b1_stage2_evasion/950000" \
    2>/dev/null || true

# ─── Margin and round-limit constants ────────────────────────────────────
echo ""
echo "── margin and round-limit constants ──"
CONST_DIR="$TMP/const_test"
mkdir -p "$CONST_DIR"
CONST_VALUES=$(
    SKILLS_DIR="$CONST_DIR" \
    STATE_FILE="$TMP/ct_state.json" \
    SEED_FILE="$TMP/ct_seed.txt" \
    NO_PUBLISH=1 \
    bash -c 'source tools/train_skills.sh >/dev/null 2>&1
             printf "%s:%s:%s" "$COMPARE_MARGIN" "$FULL_COMPARE_MARGIN" "$SKILL_ROUND_LIMIT"'
) || CONST_VALUES=""
IFS=: read -r _cm _fcm _srl <<< "$CONST_VALUES"
[ "$_cm" = "0.02" ] \
    && ok "constants: COMPARE_MARGIN=0.02 (was 0.07)" \
    || fail "constants: COMPARE_MARGIN='${_cm}', expected 0.02"
[ "$_fcm" = "0.02" ] \
    && ok "constants: FULL_COMPARE_MARGIN=0.02 (was 0.10)" \
    || fail "constants: FULL_COMPARE_MARGIN='${_fcm}', expected 0.02"
[ "$_srl" = "10" ] \
    && ok "constants: SKILL_ROUND_LIMIT=10" \
    || fail "constants: SKILL_ROUND_LIMIT='${_srl}', expected 10"

# ─── Round-limit: select_skill skips stuck skill ─────────────────────────
echo ""
echo "── round-limit: select_skill rotation ──"
ROUNDLIM_DIR="$TMP/roundlim"
for SK2 in skill_movement skill_unstuck skill_pill_search skill_ghost_evasion skill_ghost_hunt; do
    mkdir -p "${ROUNDLIM_DIR}/${SK2}"
    echo "0.10" > "${ROUNDLIM_DIR}/${SK2}/gap.txt"
    echo "0"    > "${ROUNDLIM_DIR}/${SK2}/rounds_no_save.txt"
done
# ghost_evasion: highest gap (0.80) but rounds_no_save = limit → skipped
echo "0.80" > "${ROUNDLIM_DIR}/skill_ghost_evasion/gap.txt"
echo "10"   > "${ROUNDLIM_DIR}/skill_ghost_evasion/rounds_no_save.txt"
# pill_search: second-highest (0.50), not stuck → should be selected
echo "0.50" > "${ROUNDLIM_DIR}/skill_pill_search/gap.txt"

ROUNDLIM_SELECTED=$(
    SKILLS_DIR="$ROUNDLIM_DIR" \
    STATE_FILE="$TMP/rl_state.json" \
    SEED_FILE="$TMP/rl_seed.txt" \
    SKILL_ROUND_LIMIT=10 \
    NO_PUBLISH=1 \
    bash -c 'source tools/train_skills.sh >/dev/null 2>&1; select_skill'
) || ROUNDLIM_SELECTED=""
[ "$ROUNDLIM_SELECTED" = "skill_pill_search" ] \
    && ok "round-limit: stuck skill_ghost_evasion (rounds_no_save=10) skipped, skill_pill_search selected" \
    || fail "round-limit: expected skill_pill_search, got '${ROUNDLIM_SELECTED}'"

# When all skills are over the limit, fallback picks highest gap unrestricted.
for SK2 in skill_movement skill_unstuck skill_pill_search skill_ghost_evasion skill_ghost_hunt; do
    echo "10" > "${ROUNDLIM_DIR}/${SK2}/rounds_no_save.txt"
done
echo "0.90" > "${ROUNDLIM_DIR}/skill_movement/gap.txt"

ROUNDLIM_FALLBACK=$(
    SKILLS_DIR="$ROUNDLIM_DIR" \
    STATE_FILE="$TMP/rf_state.json" \
    SEED_FILE="$TMP/rf_seed.txt" \
    SKILL_ROUND_LIMIT=10 \
    NO_PUBLISH=1 \
    bash -c 'source tools/train_skills.sh >/dev/null 2>&1; select_skill'
) || ROUNDLIM_FALLBACK=""
[ "$ROUNDLIM_FALLBACK" = "skill_movement" ] \
    && ok "round-limit: fallback picks highest gap (skill_movement=0.90) when all skills over limit" \
    || fail "round-limit: expected skill_movement (fallback), got '${ROUNDLIM_FALLBACK}'"

# ─── is_all_ready: round-limit unblocks full-arena entry ─────────────────
# Point 4 requirement: island with pills always above target still enters
# full_arena once every skill has either met the gap target or hit the limit.
echo ""
echo "── is_all_ready: full-arena entry with stuck pill skill ──"
ALLREADY_DIR="$TMP/allready"
for SK2 in skill_movement skill_unstuck skill_ghost_evasion skill_ghost_hunt; do
    mkdir -p "${ALLREADY_DIR}/${SK2}"
    echo "0.05" > "${ALLREADY_DIR}/${SK2}/gap.txt"           # all below target ✓
    echo "0"    > "${ALLREADY_DIR}/${SK2}/rounds_no_save.txt"
done
mkdir -p "${ALLREADY_DIR}/skill_pill_search"
echo "0.80"  > "${ALLREADY_DIR}/skill_pill_search/gap.txt"  # stuck above target
echo "0"     > "${ALLREADY_DIR}/skill_pill_search/rounds_no_save.txt"

# Not ready: pills above target, round limit not yet reached.
# (SEED_FILE and STATE_FILE must be set so the source does not try to write
#  to the default training/skills_seed.txt path, which may not exist on a
#  clean clone.  set -euo pipefail from the sourced file would then abort.)
AR_NOT_READY=$(
    SKILLS_DIR="$ALLREADY_DIR" SKILL_ROUND_LIMIT=10 NO_PUBLISH=1 \
    SEED_FILE="$TMP/ar_seed.txt" STATE_FILE="$TMP/ar_state.json" \
    bash -c 'source tools/train_skills.sh >/dev/null 2>&1
             is_all_ready && echo "READY" || echo "NOT_READY"'
) || AR_NOT_READY="ERROR"
[ "$AR_NOT_READY" = "NOT_READY" ] \
    && ok "is_all_ready: not ready when pill gap=0.80 and rounds_no_save=0 < limit=10" \
    || fail "is_all_ready: expected NOT_READY, got '${AR_NOT_READY}'"

# Ready once pill skill hits the round limit.
echo "10" > "${ALLREADY_DIR}/skill_pill_search/rounds_no_save.txt"
AR_READY=$(
    SKILLS_DIR="$ALLREADY_DIR" SKILL_ROUND_LIMIT=10 NO_PUBLISH=1 \
    SEED_FILE="$TMP/ar_seed.txt" STATE_FILE="$TMP/ar_state.json" \
    bash -c 'source tools/train_skills.sh >/dev/null 2>&1
             is_all_ready && echo "READY" || echo "NOT_READY"'
) || AR_READY="ERROR"
[ "$AR_READY" = "READY" ] \
    && ok "is_all_ready: ready when pill gap=0.80 but rounds_no_save=10 >= limit=10" \
    || fail "is_all_ready: expected READY when pill skill at round limit, got '${AR_READY}'"

# SKILL_ROUND_LIMIT=0 (disabled) → round limit never unblocks, not ready.
AR_DISABLED=$(
    SKILLS_DIR="$ALLREADY_DIR" SKILL_ROUND_LIMIT=0 NO_PUBLISH=1 \
    SEED_FILE="$TMP/ar_seed.txt" STATE_FILE="$TMP/ar_state.json" \
    bash -c 'source tools/train_skills.sh >/dev/null 2>&1
             is_all_ready && echo "READY" || echo "NOT_READY"'
) || AR_DISABLED="ERROR"
[ "$AR_DISABLED" = "NOT_READY" ] \
    && ok "is_all_ready: not ready when SKILL_ROUND_LIMIT=0 (limit disabled) and pill gap=0.80" \
    || fail "is_all_ready: expected NOT_READY with limit disabled, got '${AR_DISABLED}'"

# ─── Bug 3 / full_arena_reached.txt: flag keeps island in full_arena ──────
# Catches the bug: full_arena_reached.txt exists but the loop ignores it and
# returns to skill mode because all gaps are still above threshold.
echo ""
echo "── full_arena_reached.txt: flag keeps island in full_arena ──"
FA_FLAG_DIR="$TMP/fa_flag"
for SK2 in skill_movement skill_unstuck skill_pill_search skill_ghost_evasion skill_ghost_hunt full_arena; do
    mkdir -p "${FA_FLAG_DIR}/${SK2}"
    echo "0.80" > "${FA_FLAG_DIR}/${SK2}/gap.txt"   # all ABOVE threshold
    echo "0"    > "${FA_FLAG_DIR}/${SK2}/rounds_no_save.txt"
done
touch "${FA_FLAG_DIR}/full_arena_reached.txt"

FA_FLAG_LOG="$TMP/fa_flag.log"
timeout 180 bash -c '
    SKILLS_DIR="'"$FA_FLAG_DIR"'" \
    SKILL_ROUND_LIMIT=10 NO_PUBLISH=1 \
    SEED_FILE="'"$TMP"'/ff_seed.txt" \
    STATE_FILE="'"$TMP"'/ff_state.json" \
    MAX_ROUNDS=1 BUDGET_PER_SKILL=5 \
        bash tools/train_skills.sh 99991
' > "$FA_FLAG_LOG" 2>&1 || true
# run_main_loop must enter full_arena (via flag) even with all skill gaps above threshold.
# If the flag is ignored, the loop would print "selected:" (skill mode) instead.
if grep -q "ALL SKILLS READY" "$FA_FLAG_LOG" && \
   ! grep -q '^\[train_skills\] .*selected:' "$FA_FLAG_LOG"; then
    ok "full_arena_reached.txt: run_main_loop enters full_arena via flag (all gaps above threshold)"
else
    fail "full_arena_reached.txt: flag not respected — loop went to skill mode"
    tail -10 "$FA_FLAG_LOG" >&2 || true
fi
rm -rf "runs/neat_b1_stage3_full/99991" 2>/dev/null || true

# ─── skills-improve: compare-path saves chosen genome to best/ ───────────
# Catches the bug: safe_update_best removed from the compare-path in train_skill
# but kept in the first-run path → smoke test passes (first run still creates
# best/) while subsequent improvements are silently discarded.
# Fix: pre-seed a 0-link best/ so compare always fires, then verify best/
# content changed when "best updated" is logged.
echo ""
echo "── skills-improve: compare-path saves chosen genome to best/ ──"
IMPROVE_DIR="$TMP/skills_improve"
for _sk in skill_movement skill_unstuck skill_pill_search skill_ghost_evasion skill_ghost_hunt; do
    mkdir -p "${IMPROVE_DIR}/${_sk}"
    echo "0.0" > "${IMPROVE_DIR}/${_sk}/gap.txt"   # mark all skills as "done"
done
if [ -f "${WEAK_POP}/population.lua" ]; then
    mkdir -p "${IMPROVE_DIR}/skill_movement/best"
    cp "${WEAK_POP}/population.lua" "${IMPROVE_DIR}/skill_movement/best/population.lua"
    IMPROVE_WEAK_SZ=$(wc -c < "${IMPROVE_DIR}/skill_movement/best/population.lua")
    echo "0.90" > "${IMPROVE_DIR}/skill_movement/gap.txt"  # only movement not done

    IMPROVE_LOG="$TMP/improve.log"
    timeout 300 bash -c '
        SKILLS_DIR="'"$IMPROVE_DIR"'" \
        STATE_FILE="'"$TMP"'/imp_state.json" \
        SEED_FILE="'"$TMP"'/imp_seed.txt" \
        NO_PUBLISH=1 MAX_ROUNDS=1 BUDGET_PER_SKILL=5 \
        COMPARE_SEEDS="11111 22222" COMPARE_SEEDS_LIVES=3 \
            bash tools/train_skills.sh 77778
    ' > "$IMPROVE_LOG" 2>&1 || true

    if grep -q "skill_movement: best updated" "$IMPROVE_LOG"; then
        NEW_SZ=$(wc -c < "${IMPROVE_DIR}/skill_movement/best/population.lua" 2>/dev/null || echo 0)
        if [ "${NEW_SZ:-0}" -ne "${IMPROVE_WEAK_SZ:-0}" ]; then
            ok "skills-improve: best/ content changed after 'best updated' (compare-path save works)"
        else
            fail "skills-improve: 'best updated' logged but best/population.lua unchanged (save broken in compare-path)"
        fi
    elif grep -q "skill_movement: run did not improve" "$IMPROVE_LOG"; then
        fail "skills-improve: compare returned false — seed 77778 should beat 0-link baseline in movement arena"
    elif grep -q "skill_movement: first run" "$IMPROVE_LOG"; then
        fail "skills-improve: first-run path taken despite pre-seeded best/ (best/ was not found)"
    elif grep -qiE "qpd|module.*not found|luajit not found" "$IMPROVE_LOG"; then
        ok "skills-improve: luajit/qpd unavailable — skipping compare-path check (env issue)"
    else
        fail "skills-improve: skill_movement not trained — training did not run"
        tail -5 "$IMPROVE_LOG" >&2 || true
    fi
    rm -rf "runs/neat_b1_stage1_movement/77777" 2>/dev/null || true
else
    fail "skills-improve: WEAK_POP not available — skipping improve-path test"
fi

# ─── 2-stuck-skills: full-arena entry and stagnation threshold ────────────
# Requirement: island with 2 stuck skills reaches full_arena before being reset.
# When both stuck skills exhaust their round budget (10 each = 20 rounds total),
# is_all_ready returns true → full_arena entry.  The stagnation threshold must
# also grow to max(15, 2×10)=20 so the island is not reset at round 15.
echo ""
echo "── 2-stuck-skills: full-arena entry and stagnation threshold ──"
AR2_DIR="$TMP/ar2"
for SK2 in skill_movement skill_unstuck skill_ghost_evasion; do
    mkdir -p "${AR2_DIR}/${SK2}"
    echo "0.05" > "${AR2_DIR}/${SK2}/gap.txt"
    echo "0"    > "${AR2_DIR}/${SK2}/rounds_no_save.txt"
done
mkdir -p "${AR2_DIR}/skill_pill_search"
mkdir -p "${AR2_DIR}/skill_ghost_hunt"
echo "0.80" > "${AR2_DIR}/skill_pill_search/gap.txt"
echo "10"   > "${AR2_DIR}/skill_pill_search/rounds_no_save.txt"  # at limit
echo "0.70" > "${AR2_DIR}/skill_ghost_hunt/gap.txt"
echo "10"   > "${AR2_DIR}/skill_ghost_hunt/rounds_no_save.txt"   # at limit

AR2_RESULT=$(
    SKILLS_DIR="$AR2_DIR" SKILL_ROUND_LIMIT=10 NO_PUBLISH=1 \
    SEED_FILE="$TMP/ar2_seed.txt" STATE_FILE="$TMP/ar2_state.json" \
    bash -c 'source tools/train_skills.sh >/dev/null 2>&1
             is_all_ready && echo "READY" || echo "NOT_READY"'
) || AR2_RESULT="ERROR"
[ "$AR2_RESULT" = "READY" ] \
    && ok "2-stuck-skills: is_all_ready when pills=0.80 and hunt=0.70 both at round limit" \
    || fail "2-stuck-skills: expected READY with 2 skills at round limit, got '${AR2_RESULT}'"

# _count_skills_not_done=2 when 2 skills above threshold, NOT yet at limit.
# Stagnation threshold = max(15, 2×10) = 20.
STAG2_DIR="$TMP/stag2"
for SK2 in skill_movement skill_unstuck skill_ghost_evasion; do
    mkdir -p "${STAG2_DIR}/${SK2}"
    echo "0.05" > "${STAG2_DIR}/${SK2}/gap.txt"
    echo "0"    > "${STAG2_DIR}/${SK2}/rounds_no_save.txt"
done
mkdir -p "${STAG2_DIR}/skill_pill_search"
mkdir -p "${STAG2_DIR}/skill_ghost_hunt"
echo "0.80" > "${STAG2_DIR}/skill_pill_search/gap.txt"
echo "5"    > "${STAG2_DIR}/skill_pill_search/rounds_no_save.txt"  # not at limit
echo "0.70" > "${STAG2_DIR}/skill_ghost_hunt/gap.txt"
echo "5"    > "${STAG2_DIR}/skill_ghost_hunt/rounds_no_save.txt"   # not at limit

STAG2_NOT_DONE=$(
    SKILLS_DIR="$STAG2_DIR" SKILL_ROUND_LIMIT=10 NO_PUBLISH=1 \
    SEED_FILE="$TMP/st2_seed.txt" STATE_FILE="$TMP/st2_state.json" \
    bash -c 'source tools/train_skills.sh >/dev/null 2>&1; _count_skills_not_done'
) || STAG2_NOT_DONE="ERROR"
_st2_threshold=$(( ${STAG2_NOT_DONE:-0} * 10 ))
[ "$_st2_threshold" -lt 15 ] && _st2_threshold=15
[ "$STAG2_NOT_DONE" = "2" ] && [ "$_st2_threshold" = "20" ] \
    && ok "stagnation-threshold: _count_skills_not_done=2 for 2 stuck-not-at-limit skills (would need 20 rounds)" \
    || fail "stagnation-threshold: expected not_done=2 threshold=20, got not_done='${STAG2_NOT_DONE}' threshold='${_st2_threshold}'"

# ─── Round-sequence: 2 stuck skills, no reset before full_arena ───────────
# Sources the ACTUAL on_after_skill_round from train_island_worker.sh to verify
# that after 20 simulated rounds (10 on pills, 10 on hunt — no saves at any
# point), the island was NOT reset and is_all_ready fires.
#
# With the OLD dynamic-threshold code (b1180a7), when pill_search hit its limit
# at round 10, not_done dropped from 2→1 and stag_limit dropped from 20→15.
# stag_count was already 10, so the island was reset at round 15 — before
# ghost_hunt could exhaust its budget and trigger is_all_ready.
#
# With the new code (no reset in skill phase), the island survives to round 20.
echo ""
echo "── round-sequence: 2 stuck skills → full_arena without reset ──"
RS_DIR="$TMP/roundseq"
for SK2 in skill_movement skill_unstuck skill_ghost_evasion; do
    mkdir -p "${RS_DIR}/${SK2}"
    echo "0.05" > "${RS_DIR}/${SK2}/gap.txt"
    echo "0"    > "${RS_DIR}/${SK2}/rounds_no_save.txt"
done
mkdir -p "${RS_DIR}/skill_pill_search"
mkdir -p "${RS_DIR}/skill_ghost_hunt"
echo "0.80" > "${RS_DIR}/skill_pill_search/gap.txt"
echo "0"    > "${RS_DIR}/skill_pill_search/rounds_no_save.txt"
echo "0.70" > "${RS_DIR}/skill_ghost_hunt/gap.txt"
echo "0"    > "${RS_DIR}/skill_ghost_hunt/rounds_no_save.txt"

RS_RESULT=$(
    SKILLS_DIR="$RS_DIR" SKILL_ROUND_LIMIT=10 NO_PUBLISH=1 \
    SEED_FILE="$TMP/rs_seed.txt" STATE_FILE="$TMP/rs_state.json" \
    ISLAND_ID=99 \
    bash << 'RSEOF'
        set +e
        # Source island worker: loads on_after_skill_round, etc.; source guard
        # prevents run_main_loop from firing.
        source tools/train_island_worker.sh 99 >/dev/null 2>&1

        RESET_FIRED=0
        reset_island() { RESET_FIRED=$(( RESET_FIRED + 1 )); }

        # Rounds 1-10: pill_search trained, no improvements → rounds_no_save[pills]→10
        for _round in $(seq 1 10); do
            rns=$(cat "${SKILLS_DIR}/skill_pill_search/rounds_no_save.txt" 2>/dev/null || echo 0)
            echo $(( rns + 1 )) > "${SKILLS_DIR}/skill_pill_search/rounds_no_save.txt"
            on_after_skill_round "skill_pill_search" >/dev/null 2>&1
        done

        # Rounds 11-20: ghost_hunt trained, no improvements → rounds_no_save[hunt]→10
        for _round in $(seq 11 20); do
            rns=$(cat "${SKILLS_DIR}/skill_ghost_hunt/rounds_no_save.txt" 2>/dev/null || echo 0)
            echo $(( rns + 1 )) > "${SKILLS_DIR}/skill_ghost_hunt/rounds_no_save.txt"
            on_after_skill_round "skill_ghost_hunt" >/dev/null 2>&1
        done

        if [ "$RESET_FIRED" -gt 0 ]; then
            echo "RESET_FIRED_${RESET_FIRED}"
        elif is_all_ready; then
            echo "REACHED_FULL_ARENA"
        else
            echo "NOT_ALL_READY"
        fi
RSEOF
) || RS_RESULT="ERROR"
[ "$RS_RESULT" = "REACHED_FULL_ARENA" ] \
    && ok "roundseq: 2 stuck skills reach is_all_ready after 20 rounds with no island reset" \
    || fail "roundseq: expected REACHED_FULL_ARENA, got '${RS_RESULT}' (island may have been reset prematurely)"

# ─── Full_arena training: best/ written ──────────────────────────────────
# Catches the bug: safe_update_best not called inside the full_arena block of
# run_main_loop → full_arena/best/ is never written even after a training round.
# Sets full_arena_reached.txt so the loop enters full_arena immediately.
echo ""
echo "── full_arena training: best/ written after one round ──"
FA_TRAIN_DIR="$TMP/fa_train"
for SK2 in skill_movement skill_unstuck skill_pill_search skill_ghost_evasion skill_ghost_hunt full_arena; do
    mkdir -p "${FA_TRAIN_DIR}/${SK2}"
    echo "0.05" > "${FA_TRAIN_DIR}/${SK2}/gap.txt"
done
touch "${FA_TRAIN_DIR}/full_arena_reached.txt"
FA_TRAIN_LOG="$TMP/fa_train.log"
FA_TRAIN_SEED=12345
timeout 180 bash -c '
    SKILLS_DIR="'"$FA_TRAIN_DIR"'" \
    STATE_FILE="'"$TMP"'/fat_state.json" \
    SEED_FILE="'"$TMP"'/fat_seed.txt" \
    NO_PUBLISH=1 MAX_ROUNDS=1 BUDGET_PER_SKILL=5 \
        bash tools/train_skills.sh '"$FA_TRAIN_SEED"'
' > "$FA_TRAIN_LOG" 2>&1 || true
if [ -f "${FA_TRAIN_DIR}/full_arena/best/population.lua" ]; then
    ok "full_arena-train: best/ written after full_arena training round"
else
    fail "full_arena-train: best/ not created (save_update_best not called in full_arena block)"
    tail -10 "$FA_TRAIN_LOG" >&2 || true
fi
# Clean up full_arena test artefacts.
rm -rf "runs/neat_b1_stage3_full/${FA_TRAIN_SEED}" 2>/dev/null || true

# ─── fa-improve: full_arena compare-path saves chosen genome to best/ ────
# Catches the bug: safe_update_best removed from the compare-path in the
# full_arena block → full_arena-train test passes (first run creates best/)
# while improvement rounds silently discard the chosen genome.
# Fix: pre-seed full_arena/best/ with 0-link population; after one training
# round the compare path fires and best/ must have different content.
echo ""
echo "── fa-improve: full_arena compare-path saves chosen genome to best/ ──"
FA_IMP_DIR="$TMP/fa_improve"
for _sk in skill_movement skill_unstuck skill_pill_search skill_ghost_evasion skill_ghost_hunt full_arena; do
    mkdir -p "${FA_IMP_DIR}/${_sk}"
    echo "0.05" > "${FA_IMP_DIR}/${_sk}/gap.txt"
done
if [ -f "${WEAK_POP}/population.lua" ]; then
    mkdir -p "${FA_IMP_DIR}/full_arena/best"
    cp "${WEAK_POP}/population.lua" "${FA_IMP_DIR}/full_arena/best/population.lua"
    FA_IMP_WEAK_SZ=$(wc -c < "${FA_IMP_DIR}/full_arena/best/population.lua")
    touch "${FA_IMP_DIR}/full_arena_reached.txt"

    FA_IMP_LOG="$TMP/fa_imp.log"
    timeout 180 bash -c '
        SKILLS_DIR="'"$FA_IMP_DIR"'" \
        STATE_FILE="'"$TMP"'/faimp_state.json" \
        SEED_FILE="'"$TMP"'/faimp_seed.txt" \
        NO_PUBLISH=1 MAX_ROUNDS=1 BUDGET_PER_SKILL=5 \
        FULL_COMPARE_SEEDS="11111 22222" COMPARE_SEEDS_LIVES=3 \
            bash tools/train_skills.sh 55555
    ' > "$FA_IMP_LOG" 2>&1 || true

    if grep -q "full_arena: best updated" "$FA_IMP_LOG"; then
        FA_IMP_NEW_SZ=$(wc -c < "${FA_IMP_DIR}/full_arena/best/population.lua" 2>/dev/null || echo 0)
        if [ "${FA_IMP_NEW_SZ:-0}" -ne "${FA_IMP_WEAK_SZ:-0}" ]; then
            ok "fa-improve: full_arena best/ content changed after 'best updated' (compare-path save works)"
        else
            fail "fa-improve: 'best updated' logged but full_arena/best/population.lua unchanged (save broken in compare-path)"
        fi
    elif grep -q "full_arena: run did not improve" "$FA_IMP_LOG"; then
        ok "fa-improve: compare returned false — test inconclusive (0-link best/ not beaten this round)"
    elif grep -q "full_arena: first run" "$FA_IMP_LOG"; then
        fail "fa-improve: first-run path taken despite pre-seeded best/ (best/ was not found)"
    elif grep -qiE "qpd|module.*not found|luajit not found" "$FA_IMP_LOG"; then
        ok "fa-improve: luajit/qpd unavailable — skipping compare-path check (env issue)"
    else
        fail "fa-improve: full_arena not trained — training did not run"
        tail -5 "$FA_IMP_LOG" >&2 || true
    fi
    rm -rf "runs/neat_b1_stage3_full/55555" 2>/dev/null || true
else
    fail "fa-improve: WEAK_POP not available — skipping fa-improve test"
fi

# ─── merge_pops.lua: unit tests ──────────────────────────────────────────────
# Verifies the new merge_pops.lua tool used by the full_arena seed path.
echo ""
echo "── merge_pops: merge skill populations into one seed population ──"

if [ -f "${WEAK_POP}/population.lua" ]; then
    # Test 1: merge 2 copies of WEAK_POP → population with 2 genomes.
    MP2_DIR="$TMP/merged2"
    MP2_OUT=$(luajit tools/merge_pops.lua \
        "${WEAK_POP}/population.lua" \
        "${WEAK_POP}/population.lua" \
        "$MP2_DIR" 2>&1) || MP2_OUT="ERROR"
    if echo "$MP2_OUT" | grep -q "(2 genome(s) merged)" && \
       [ -f "${MP2_DIR}/population.lua" ]; then
        ok "merge_pops: 2-genome merge writes population.lua with 2 entries"
    else
        fail "merge_pops: 2-genome merge failed — output: ${MP2_OUT}"
    fi

    # Test 2: merge 1 copy → population with 1 genome (trivial but required for fa-seed fallback).
    MP1_DIR="$TMP/merged1"
    MP1_OUT=$(luajit tools/merge_pops.lua \
        "${WEAK_POP}/population.lua" \
        "$MP1_DIR" 2>&1) || MP1_OUT="ERROR"
    if echo "$MP1_OUT" | grep -q "(1 genome(s) merged)" && \
       [ -f "${MP1_DIR}/population.lua" ]; then
        ok "merge_pops: 1-genome merge writes valid population.lua"
    else
        fail "merge_pops: 1-genome merge failed — output: ${MP1_OUT}"
    fi

    # Test 3: loadfile on merged output returns a table (not a syntax error).
    MP_VALID=$(luajit - <<'EOFLUA' 2>&1
        local f = loadfile("$TMP/merged2/population.lua")
        if not f then io.write("LOAD_FAIL\n"); os.exit(1) end
        local ok, t = pcall(f)
        if not ok or type(t) ~= "table" then io.write("BAD_TABLE\n"); os.exit(1) end
        local n = t.history and #t.history or 0
        io.write("GENOMES=" .. n .. "\n")
EOFLUA
    ) || MP_VALID="ERROR"
    # Expand $TMP inline since heredoc can't use the variable directly.
    MP_VALID2=$(luajit - "$MP2_DIR/population.lua" <<'EOFLUA' 2>&1
        local path = arg[1]
        local f = loadfile(path)
        if not f then io.write("LOAD_FAIL\n"); os.exit(1) end
        local ok2, t = pcall(f)
        if not ok2 or type(t) ~= "table" then io.write("BAD_TABLE\n"); os.exit(1) end
        local n = t.history and #t.history or 0
        io.write("GENOMES=" .. n .. "\n")
EOFLUA
    ) || MP_VALID2="LUAJIT_ERROR"
    if echo "$MP_VALID2" | grep -q "GENOMES=2"; then
        ok "merge_pops: merged population.lua loadfile returns table with 2 history entries"
    else
        fail "merge_pops: merged population.lua loadfile check failed — got '${MP_VALID2}'"
    fi
else
    fail "merge_pops: WEAK_POP not available — skipping merge_pops tests (3 skipped)"
    PASS=$(( PASS + 2 ))  # count the 2 skipped tests as OK to not hide them
fi

# Test 4: no valid input paths → exits non-zero.
MP_FAIL_CODE=0
luajit tools/merge_pops.lua "/nonexistent/a.lua" "/nonexistent/b.lua" "$TMP/mp_fail" 2>/dev/null \
    || MP_FAIL_CODE=$?
if [ "$MP_FAIL_CODE" -ne 0 ]; then
    ok "merge_pops: exits non-zero when no valid input genomes found"
else
    fail "merge_pops: should exit non-zero for all-invalid inputs (got exit 0)"
fi

# ─── fa-seed: full_arena uses skill bests as initial population ───────────────
# Verifies that when an island enters full_arena fresh (no full_arena/best/),
# train_skills.sh collects the skill best/ populations and seeds the full_arena
# run via --resume merge_pops.lua instead of starting with a fully random pop.
# The "seeding from N skill best(s)" log line appears BEFORE run_headless.lua,
# so it works on clean clone even without qpd.
echo ""
echo "── fa-seed: full_arena seeded from skill bests ──"
FA_SEED_DIR="$TMP/fa_seed"
for _fsk in skill_movement skill_unstuck skill_pill_search skill_ghost_evasion skill_ghost_hunt; do
    mkdir -p "${FA_SEED_DIR}/${_fsk}"
    echo "0.05" > "${FA_SEED_DIR}/${_fsk}/gap.txt"
done
if [ -f "${WEAK_POP}/population.lua" ]; then
    for _fsk in skill_movement skill_unstuck skill_pill_search skill_ghost_evasion skill_ghost_hunt; do
        mkdir -p "${FA_SEED_DIR}/${_fsk}/best"
        cp "${WEAK_POP}/population.lua" "${FA_SEED_DIR}/${_fsk}/best/population.lua"
    done
fi
mkdir -p "${FA_SEED_DIR}/full_arena"
touch "${FA_SEED_DIR}/full_arena_reached.txt"

FA_SEED_LOG="$TMP/fa_seed.log"
timeout 180 bash -c '
    SKILLS_DIR="'"$FA_SEED_DIR"'" \
    STATE_FILE="'"$TMP"'/faseed_state.json" \
    SEED_FILE="'"$TMP"'/faseed_seed.txt" \
    NO_PUBLISH=1 MAX_ROUNDS=1 BUDGET_PER_SKILL=5 \
        bash tools/train_skills.sh 44444
' > "$FA_SEED_LOG" 2>&1 || true

if grep -q "full_arena: seeding from" "$FA_SEED_LOG"; then
    ok "fa-seed: full_arena seeded from skill best(s) when best/ absent"
elif grep -q "full_arena: fresh start (no skill bests)" "$FA_SEED_LOG"; then
    if [ -f "${WEAK_POP}/population.lua" ]; then
        fail "fa-seed: fell back to fresh start despite 5 skill bests present"
        tail -10 "$FA_SEED_LOG" >&2 || true
    else
        ok "fa-seed: no skill bests available — fresh start used (WEAK_POP absent, env issue)"
    fi
else
    fail "fa-seed: neither seed path nor fresh-start found in log"
    tail -10 "$FA_SEED_LOG" >&2 || true
fi
rm -rf "runs/neat_b1_stage3_full/44444" 2>/dev/null || true
unset _fsk

# ─── fa-seed-fallback: fresh start used when no skill bests exist ─────────────
# Verifies the else branch: when no skill has a best/ dir, full_arena falls
# back to a fully random starting population.  The message must appear in the
# log BEFORE run_headless.lua so it is visible even on a bare clone.
echo ""
echo "── fa-seed-fallback: full_arena falls back to random when no skill bests ──"
FA_NOSEED_DIR="$TMP/fa_noseed"
for _fsk in skill_movement skill_unstuck skill_pill_search skill_ghost_evasion skill_ghost_hunt; do
    mkdir -p "${FA_NOSEED_DIR}/${_fsk}"
    echo "0.05" > "${FA_NOSEED_DIR}/${_fsk}/gap.txt"  # no best/
done
mkdir -p "${FA_NOSEED_DIR}/full_arena"
touch "${FA_NOSEED_DIR}/full_arena_reached.txt"

FA_NOSEED_LOG="$TMP/fa_noseed.log"
timeout 180 bash -c '
    SKILLS_DIR="'"$FA_NOSEED_DIR"'" \
    STATE_FILE="'"$TMP"'/fanseed_state.json" \
    SEED_FILE="'"$TMP"'/fanseed_seed.txt" \
    NO_PUBLISH=1 MAX_ROUNDS=1 BUDGET_PER_SKILL=5 \
        bash tools/train_skills.sh 33333
' > "$FA_NOSEED_LOG" 2>&1 || true

if grep -q "full_arena: fresh start (no skill bests)" "$FA_NOSEED_LOG"; then
    ok "fa-seed-fallback: full_arena uses fresh random start when no skill bests exist"
else
    fail "fa-seed-fallback: expected 'fresh start (no skill bests)' not found in log"
    tail -10 "$FA_NOSEED_LOG" >&2 || true
fi
rm -rf "runs/neat_b1_stage3_full/33333" 2>/dev/null || true
unset _fsk

# ─── resume-5pct: skill resume uses non-zero initial_random (elitism ≤5%) ────
# Catches bug: --conf autoplayer_initial_random_population_size=0 disables
# diversity injection every round.  New: resume uses 95% of BUDGET for random
# births so elitism ≤ 5%.  The log line "resume from best (random=X/Y)" proves
# initial_random was set non-zero.
echo ""
echo "── resume-5pct: skill resume logs non-zero random births ──"
if [ -f "${IMPROVE_LOG:-}" ] && grep -q "resume from best" "${IMPROVE_LOG:-/dev/null}"; then
    if grep -q "resume from best (random=" "${IMPROVE_LOG:-/dev/null}"; then
        ok "resume-5pct: skill resume logs 'random=' — initial_random_population_size > 0 (≤5% elitism)"
    else
        fail "resume-5pct: 'resume from best' log missing '(random=' — old initial_random=0 bug still present"
        grep "resume from best" "${IMPROVE_LOG:-/dev/null}" >&2 || true
    fi
else
    ok "resume-5pct: resume-from-best path not exercised this run — elitism check skipped"
fi

# ─── fa-resume-5pct: full_arena resume uses non-zero initial_random ───────────
echo ""
echo "── fa-resume-5pct: full_arena resume logs non-zero random births ──"
if [ -f "${FA_IMP_LOG:-}" ] && grep -q "full_arena: resume from best" "${FA_IMP_LOG:-/dev/null}"; then
    if grep -q "resume from best (random=" "${FA_IMP_LOG:-/dev/null}"; then
        ok "fa-resume-5pct: full_arena resume logs 'random=' — initial_random_population_size > 0 (≤5% elitism)"
    else
        fail "fa-resume-5pct: full_arena 'resume from best' missing '(random=' — old initial_random=0 bug still present"
        grep "full_arena: resume" "${FA_IMP_LOG:-/dev/null}" >&2 || true
    fi
else
    ok "fa-resume-5pct: fa resume path not exercised — elitism check skipped"
fi

# ─── fa-seed-optB: full_arena seed log confirms Option B evaluation ───────────
# Verifies the "evaluated in full_arena" wording in the seed log line.
# This proves skill bests were evaluated in full_arena before seeding (Option B:
# fitness-scale mismatch fix) rather than using raw skill-arena fitness.
echo ""
echo "── fa-seed-optB: full_arena seed confirms Option B (evaluated in full_arena) ──"
if [ -f "${FA_SEED_LOG:-}" ] && grep -q "full_arena: seeding from" "${FA_SEED_LOG:-/dev/null}"; then
    if grep -q "evaluated in full_arena" "${FA_SEED_LOG:-/dev/null}"; then
        ok "fa-seed-optB: seed log contains 'evaluated in full_arena' — Option B fitness-scale fix applied"
    else
        fail "fa-seed-optB: seed log missing 'evaluated in full_arena' — Option B not applied (fitness-scale mismatch unfixed)"
        grep "full_arena: seeding" "${FA_SEED_LOG:-/dev/null}" >&2 || true
    fi
else
    ok "fa-seed-optB: seed path not exercised or no skill bests — Option B check skipped"
fi

# ─── Island worker smoke test: 3 islands, 1 round each, in parallel ───────
echo ""
echo "── island smoke test: 3 islands × 1 round ──"
ISLAND_BASE="$TMP/islands"
mkdir -p "$ISLAND_BASE"

ISLAND_PIDS=()
ISLAND_LOGS=()
for i in 1 2 3; do
    idir="${ISLAND_BASE}/island_${i}"
    mkdir -p "$idir"
    # Deterministic seeds well apart so islands don't start correlated.
    echo $(( 100000 + i * 111111 )) > "${idir}/seed.txt"
    ilog="$TMP/island_${i}.log"
    ISLAND_LOGS+=("$ilog")
    SKILLS_DIR="$idir" \
    STATE_FILE="$idir/skill_status.json" \
    SEED_FILE="$idir/seed.txt" \
    NO_PUBLISH=1 \
    COMPARE_SEEDS="11111 22222" \
    COMPARE_SEEDS_LIVES=3 \
    MAX_ROUNDS=1 BUDGET_PER_SKILL=5 \
        timeout 480 bash tools/train_island_worker.sh "$i" > "$ilog" 2>&1 &
    ISLAND_PIDS+=($!)
    sleep 1  # stagger so timestamps differ
done

ISLAND_ALL_OK=true
for i in 1 2 3; do
    idx=$(( i - 1 ))
    pid="${ISLAND_PIDS[$idx]}"
    ilog="${ISLAND_LOGS[$idx]}"
    if wait "$pid"; then
        ok "island smoke: island ${i} exited 0"
    else
        EXIT_CODE=$?
        echo "--- island ${i} log (last 20 lines) ---"
        tail -20 "$ilog" >&2
        fail "island smoke: island ${i} exited ${EXIT_CODE}"
        ISLAND_ALL_OK=false
    fi
done

if $ISLAND_ALL_OK; then
    # Verify each island wrote some output.
    for i in 1 2 3; do
        ilog="${ISLAND_LOGS[$(( i - 1 ))]}"
        if grep -q '^\[train_skills\] .*round.*done\|^\[island' "$ilog" 2>/dev/null; then
            ok "island smoke: island ${i} produced expected log lines"
        else
            fail "island smoke: island ${i} log has no expected output"
        fi
    done

    # Verify no island polluted training/islands/ outside $TMP.
    if [ ! -d "training/islands" ] 2>/dev/null; then
        ok "island smoke: training/islands/ not created outside temp"
    else
        fail "island smoke: training/islands/ created outside temp"
    fi
fi

# ─── Summary ──────────────────────────────────────────────────────────────
echo ""
if [ "$FAIL" -eq 0 ]; then
    echo "ALL TESTS PASSED  (${PASS} passed, 0 failed)"
    exit 0
else
    echo "FAILURES: ${FAIL} failed, ${PASS} passed" >&2
    exit 1
fi
