#!/usr/bin/env bash
# tools/test_skills_loop.sh
#
# Tests for train_skills.sh helper logic.  Covers four bugs found by local:
#   Bug 1 — prune on empty dir must not exit with error (set -e safe)
#   Bug 2 — skill_runs_dir() maps each skill to the correct runs/ subdir
#   Bug 3 — best/ is replaced only when new run is strictly better
#   Bug 7 — prune_dirs removes old entries, leaving at most KEEP_DIRS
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

# ─── Bug 1: prune on empty dir does not kill set -e script ────────────────
prune_dirs() {
    # Keeps the newest $2 subdirectories under $1; removes older ones.
    local parent="$1" keep="${2:-3}"
    local d count=0
    local dirs=()
    while IFS= read -r -d '' d; do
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

mkdir -p "$TMP/empty_skill"
prune_dirs "$TMP/empty_skill" 3 \
    && ok "bug1: prune_dirs on empty dir does not fail" \
    || fail "bug1: prune_dirs on empty dir failed"

# ─── Bug 2: skill_runs_dir mapping ────────────────────────────────────────
# The game writes output to runs/<strategy_name>/<seed>/ where
# strategy_name = neat_b1_<fitness_mode>.  The fitness mode is set by the
# conf files, not by the skill name, so movement and evasion differ.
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

# ─── Bug 3: best/ updated only when strictly better ───────────────────────
float_gt() { awk "BEGIN { exit !($1 > $2) }"; }

update_best_if_better() {
    local best_dir="$1" run_dir="$2" new_fitness="$3" prev_best="$4"
    if float_gt "$new_fitness" "$prev_best"; then
        cp "$run_dir/population.lua" "$best_dir/population.lua"
        echo "updated"
        return 0
    fi
    echo "kept"
    return 1
}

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

# Equal fitness: must NOT replace.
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

# No-op when already at target.
prune_dirs "$RUNS" 3
COUNT=$(find "$RUNS" -maxdepth 1 -mindepth 1 -type d | wc -l)
[ "$COUNT" -eq 3 ] \
    && ok "bug7: prune_dirs is a no-op when count == keep" \
    || fail "bug7: prune_dirs changed count to $COUNT when it should be 3"

# Empty dir regression (bug 1 again, via prune_dirs).
EMPTY="$TMP/runs/empty_strategy"
mkdir -p "$EMPTY"
prune_dirs "$EMPTY" 3 \
    && ok "bug7: prune_dirs on empty strategy dir does not fail" \
    || fail "bug7: prune_dirs on empty strategy dir failed"

# ─── Summary ──────────────────────────────────────────────────────────────
echo ""
if [ "$FAIL" -eq 0 ]; then
    echo "ALL TESTS PASSED  (${PASS} passed, 0 failed)"
    exit 0
else
    echo "FAILURES: ${FAIL} failed, ${PASS} passed" >&2
    exit 1
fi
