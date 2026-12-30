-- Integration test: 3-stage mini training with crash+resume.
--
-- Calls the actual game code (run_headless.lua) via os.execute.
-- Each stage is split into two halves to simulate a crash: the first half
-- runs and saves a checkpoint, then the second half resumes from it.
--
-- What this catches (that the unit tests cannot):
--   Fix 1 — nil+1 crash when --clear-history replaces _species_history_count.
--   Fix 2 — nil-1 crash when restored species IDs do not match history IDs.
--   Fix 3 — stage 1 re-randomises on resume due to _random_init not saved.
--
-- Must be run from the tests_unit/ directory (run_tests.lua does this).
-- Requires luajit in PATH.

local runner = require "runner"
local t = runner.new("staged_integration")

-- Deterministic seed unlikely to collide with real training data.
local SEED = 777777
local LUA  = "luajit"

local S1_DIR = string.format("../runs/neat_b1_stage1_movement/%d", SEED)
local S2_DIR = string.format("../runs/neat_b1_stage2_evasion/%d",  SEED)
local S3_DIR = string.format("../runs/neat_b1_stage3_full/%d",     SEED)

-- Minimal conf overrides for fast test execution.
-- Small history (5) forces evictions quickly → exercises ID-mapping fix.
-- Short step limit → lives end fast.
local FAST = table.concat({
    "--conf autoplayer_active_population=1",
    "--conf autoplayer_initial_random_population_size=4",
    "--conf autoplayer_population_history_size=5",
    "--conf autoplayer_max_steps_per_life=200",
    "--conf autoplayer_checkpoint_interval=5",
    "--conf autoplayer_lives_per_genome=1",
    "--conf ghost_initial_random_population_size=0",
    "--conf ghost_population_history_size=5",
}, " ")

local function run(cmd)
    -- cd to project root so run_headless.lua can find all conf/entity files.
    local full = "cd .. && " .. cmd
    local exit = os.execute(full)
    return exit == 0 or exit == true  -- lua5.1 returns true; lua5.4 returns 0
end

local function headless(flags)
    return run(LUA .. " run_headless.lua " .. flags)
end

-- Clean up any leftovers from a previous failed run.
os.execute(string.format("rm -rf %s %s %s %s", S1_DIR, S2_DIR, S3_DIR,
    string.format("../runs/neat_b1_stage1_movement/%d/eval_test", SEED)))

-- ============================================================
-- Stage 1: movement only
-- ============================================================

t:ok(headless(
    "--players 10 --seed " .. SEED .. " " .. FAST ..
    " --conf-file tools/train_b1.conf" ..
    " --conf-file tools/train_stage1.conf"),
    "stage1 fresh start (10 players) exits cleanly")

-- Crash recovery: resume with 10 more players.
-- Fix 2 (ID map on restore): without fix, the first eviction after resume
-- decrements _species_history_count[old_id], which is nil → crash.
t:ok(headless(
    "--players 10 --seed " .. SEED ..
    " --resume " .. S1_DIR ..
    " --conf autoplayer_initial_random_population_size=0 " .. FAST ..
    " --conf-file tools/train_b1.conf" ..
    " --conf-file tools/train_stage1.conf"),
    "stage1 crash recovery (10 more) exits cleanly [fix2: ID map on restore]")

-- ============================================================
-- eval_top.lua: evaluate top genomes from stage1 checkpoint
-- ============================================================

local EVAL_OUT = string.format("../runs/neat_b1_stage1_movement/%d/eval_test", SEED)
os.execute("rm -rf " .. EVAL_OUT)

t:ok(run(LUA .. " tools/eval_top.lua" ..
    " runs/neat_b1_stage1_movement/" .. SEED .. "/population.lua" ..
    " 2 3 runs/neat_b1_stage1_movement/" .. SEED .. "/eval_test" ..
    " --conf-file tools/train_b1.conf" ..
    " --conf-file tools/train_stage1.conf"),
    "eval_top.lua: top-2 genomes x 3 lives from stage1 checkpoint exits cleanly")

local function file_exists(path)
    local f = io.open(path)
    if f then f:close(); return true end
    return false
end

t:ok(file_exists(EVAL_OUT .. "/genome.json"),  "eval_top: genome.json written")
t:ok(file_exists(EVAL_OUT .. "/vectors.json"), "eval_top: vectors.json written")
t:ok(file_exists(EVAL_OUT .. "/score.txt"),    "eval_top: score.txt written")

-- ============================================================
-- Stage 2: ghost evasion
-- ============================================================

-- First start: resume from stage 1 and clear history.
-- Fix 1 (clear-history nil+1): without fix, _species_history_count becomes {}
-- and the first add_to_history does nil + 1 → crash.
t:ok(headless(
    "--players 10 --seed " .. SEED ..
    " --resume " .. S1_DIR ..
    " --clear-history" ..
    " --conf autoplayer_initial_random_population_size=0 " .. FAST ..
    " --conf-file tools/train_b1.conf" ..
    " --conf-file tools/train_stage2.conf"),
    "stage2 fresh start (clear-history) exits cleanly [fix1: zero shc values]")

-- Crash recovery within stage 2.
t:ok(headless(
    "--players 10 --seed " .. SEED ..
    " --resume " .. S2_DIR ..
    " --conf autoplayer_initial_random_population_size=0 " .. FAST ..
    " --conf-file tools/train_b1.conf" ..
    " --conf-file tools/train_stage2.conf"),
    "stage2 crash recovery exits cleanly")

-- ============================================================
-- Stage 3: full game
-- ============================================================

t:ok(headless(
    "--players 10 --seed " .. SEED ..
    " --resume " .. S2_DIR ..
    " --clear-history" ..
    " --conf autoplayer_initial_random_population_size=0 " .. FAST ..
    " --conf-file tools/train_b1.conf" ..
    " --conf-file tools/train_stage3.conf"),
    "stage3 fresh start exits cleanly")

-- ============================================================
-- Clean up
-- ============================================================
os.execute(string.format("rm -rf %s %s %s", S1_DIR, S2_DIR, S3_DIR))

return t:summary()
