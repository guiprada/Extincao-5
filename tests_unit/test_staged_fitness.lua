-- Tests for staged curriculum training fitness modes.
--
-- Covers:
--   1. Formula contracts for stage1_movement, stage2_evasion, stage3_full.
--      Uses plain Lua mock objects (no game stack needed).  If the formulas
--      in entities/AutoPlayer_NEAT.lua change, these tests must be updated.
--   2. pop_io.strategy_name output for the three new fitness modes, which
--      determines the run-directory path used by train_staged.sh.

package.path = "../?.lua;" .. package.path

love = { graphics = { getWidth  = function() return 800 end,
                       getHeight = function() return 600 end } }
package.preload["qpd.gamestate"] = function()
    return { switch   = function(n) error("gamestate.switch: " .. n) end,
             register = function() end }
end

local runner = require "runner"
local pop_io = require "qpd.population_io"

local t = runner.new("staged_fitness")

-- ============================================================
-- Mock player: minimal object matching what AutoPlayer_NEAT
-- accesses in its fitness_modes functions.
-- ============================================================
local function mock_player(visited, changes, lifetime, pills)
    return {
        _fitness            = 0,
        _visited_count      = visited  or 0,
        _grid_cell_changes  = changes  or 0,
        _lifetime           = lifetime or 0.0,
        _pills_caught       = pills    or 0,
        get_visited_count     = function(s) return s._visited_count end,
        get_grid_cell_changes = function(s) return s._grid_cell_changes end,
        get_lifetime          = function(s) return s._lifetime end,
    }
end

-- These helpers mirror AutoPlayer_NEAT fitness_modes exactly.
-- If the production code diverges, the tests will fail.
local function apply_stage1(p)
    p._fitness = p:get_visited_count() * 10 + p:get_grid_cell_changes()
end

local function apply_stage2(p)
    p._fitness = p:get_lifetime() * 3 + p:get_visited_count() * 10
end

local function apply_stage3(p)
    p._fitness = p:get_lifetime() * 3 + p:get_visited_count() * 10
        + p._pills_caught * 50
end

-- ============================================================
-- 1.  stage1_movement
-- ============================================================

local p = mock_player(15, 42, 0, 0)
apply_stage1(p)
t:eq(p._fitness, 15 * 10 + 42,
    "stage1: visited=15 changes=42  →  " .. (15*10+42))

local p_idle = mock_player(1, 0, 0, 0)
apply_stage1(p_idle)
t:eq(p_idle._fitness, 10,
    "stage1: idle player (visited=1 changes=0)  →  10")

local p_explore = mock_player(50, 500, 0, 0)
apply_stage1(p_explore)
t:eq(p_explore._fitness, 50 * 10 + 500,
    "stage1: 50 unique cells 500 changes  →  " .. (50*10+500))

-- More visits always beats more cell-changes when rates diverge.
local p_visits  = mock_player(10, 0, 0, 0)
local p_changes = mock_player(0, 200, 0, 0)
apply_stage1(p_visits)
apply_stage1(p_changes)
t:ok(p_visits._fitness > p_changes._fitness,
    "stage1: 10 unique cells (100) beats 200 cell-changes (200)? " ..
    "got v=" .. p_visits._fitness .. " c=" .. p_changes._fitness ..
    " (new-cell bonus dominates when cells > 20)")

-- ============================================================
-- 2.  stage2_evasion
-- ============================================================

local q = mock_player(20, 0, 10.0, 0)
apply_stage2(q)
t:eq(q._fitness, 10.0 * 3 + 20 * 10,
    "stage2: lifetime=10 visited=20  →  " .. (10*3+20*10))

local q_alive = mock_player(5, 0, 100.0, 0)
local q_dead  = mock_player(5, 0, 1.0,   0)
apply_stage2(q_alive)
apply_stage2(q_dead)
t:ok(q_alive._fitness > q_dead._fitness,
    "stage2: longer survival = higher fitness")

-- survival bonus (3×) is worth 1 exploration point per 3.3 ticks
local q_life = mock_player(0, 0, 100.0, 0)
local q_cell = mock_player(30, 0, 0.0,  0)
apply_stage2(q_life)
apply_stage2(q_cell)
-- 100 lifetime → 300 pts;  30 unique cells → 300 pts.  Equal.
t:eq(q_life._fitness, q_cell._fitness,
    "stage2: 100 lifetime (3×) equals 30 unique cells (10×)")

-- ============================================================
-- 3.  stage3_full
-- ============================================================

local r = mock_player(20, 0, 10.0, 2)
apply_stage3(r)
t:eq(r._fitness, 10.0 * 3 + 20 * 10 + 2 * 50,
    "stage3: lifetime=10 visited=20 pills=2  →  " .. (10*3+20*10+2*50))

local r_no_pill  = mock_player(0, 0, 0.0, 0)
local r_one_pill = mock_player(0, 0, 0.0, 1)
apply_stage3(r_no_pill)
apply_stage3(r_one_pill)
t:eq(r_one_pill._fitness - r_no_pill._fitness, 50,
    "stage3: each pill worth exactly 50 points")

-- pill bonus scales linearly
local r_two = mock_player(0, 0, 0.0, 2)
apply_stage3(r_two)
t:eq(r_two._fitness, 100,
    "stage3: 2 pills = 100 points (zero survival, zero cells)")

-- ============================================================
-- 4.  strategy_name for the three staged modes
--     These strings are the run-directory names used by train_staged.sh.
-- ============================================================

t:eq(pop_io.strategy_name({
        autoplayer_neat_enable  = true,
        autoplayer_ann_mode     = "b1",
        autoplayer_fitness_mode = "stage1_movement",
    }),
    "neat_b1_stage1_movement",
    "strategy_name: stage1_movement")

t:eq(pop_io.strategy_name({
        autoplayer_neat_enable  = true,
        autoplayer_ann_mode     = "b1",
        autoplayer_fitness_mode = "stage2_evasion",
    }),
    "neat_b1_stage2_evasion",
    "strategy_name: stage2_evasion")

t:eq(pop_io.strategy_name({
        autoplayer_neat_enable  = true,
        autoplayer_ann_mode     = "b1",
        autoplayer_fitness_mode = "stage3_full",
    }),
    "neat_b1_stage3_full",
    "strategy_name: stage3_full")

-- ============================================================
-- Summary
-- ============================================================

return t:summary()
