-- Tests for staged curriculum training fitness modes.
--
-- Covers:
--   1. Formula contracts for stage1_movement, stage2_evasion, stage3_full.
--      Calls the ACTUAL functions from entities/staged_fitness_modes.lua so
--      these tests stay in sync with production code automatically.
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

-- Load the actual fitness functions — same code that AutoPlayer_NEAT.lua uses.
local staged = require "entities.staged_fitness_modes"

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

-- ============================================================
-- 1.  stage1_movement  (fitness = visited_cells * 10)
--     Cell-changes are intentionally NOT rewarded so the agent
--     cannot gain score by oscillating between two cells.
-- ============================================================

local p = mock_player(15, 42, 0, 0)
staged.stage1_movement(p)
t:eq(p._fitness, 15 * 10,
    "stage1: visited=15 (cell_changes ignored)  →  " .. (15*10))

local p_idle = mock_player(1, 0, 0, 0)
staged.stage1_movement(p_idle)
t:eq(p_idle._fitness, 10,
    "stage1: idle player (visited=1)  →  10")

local p_explore = mock_player(50, 500, 0, 0)
staged.stage1_movement(p_explore)
t:eq(p_explore._fitness, 50 * 10,
    "stage1: 50 unique cells (cell_changes ignored)  →  " .. (50*10))

-- Exploration beats oscillation: visiting 10 new cells (100 pts) beats
-- bouncing back and forth 200 times on 1 cell (10 pts).
local p_novel     = mock_player(10, 0,   0, 0)
local p_oscillate = mock_player(1,  200, 0, 0)
staged.stage1_movement(p_novel)
staged.stage1_movement(p_oscillate)
t:ok(p_novel._fitness > p_oscillate._fitness,
    "stage1: 10 novel cells (" .. p_novel._fitness ..
    ") > 1 cell × 200 changes (" .. p_oscillate._fitness .. ")")

-- Zero inputs → zero fitness (agent that never moves).
local p_zero = mock_player(0, 0, 0, 0)
staged.stage1_movement(p_zero)
t:eq(p_zero._fitness, 0, "stage1: all zero inputs → fitness 0")

-- ============================================================
-- 2.  stage2_evasion  (fitness = lifetime * 3 + visited * 10)
-- ============================================================

local q = mock_player(20, 0, 10.0, 0)
staged.stage2_evasion(q)
t:eq(q._fitness, 10.0 * 3 + 20 * 10,
    "stage2: lifetime=10 visited=20  →  " .. (10*3+20*10))

local q_alive = mock_player(5, 0, 100.0, 0)
local q_dead  = mock_player(5, 0, 1.0,   0)
staged.stage2_evasion(q_alive)
staged.stage2_evasion(q_dead)
t:ok(q_alive._fitness > q_dead._fitness,
    "stage2: longer survival = higher fitness")

-- 100 lifetime × 3 = 300 pts == 30 unique cells × 10 = 300 pts.
local q_life = mock_player(0, 0, 100.0, 0)
local q_cell = mock_player(30, 0, 0.0,  0)
staged.stage2_evasion(q_life)
staged.stage2_evasion(q_cell)
t:eq(q_life._fitness, q_cell._fitness,
    "stage2: 100 lifetime (3×) equals 30 unique cells (10×)")

local q_zero = mock_player(0, 0, 0.0, 0)
staged.stage2_evasion(q_zero)
t:eq(q_zero._fitness, 0, "stage2: all zero inputs → fitness 0")

-- ============================================================
-- 3.  stage3_full  (fitness = lifetime*3 + visited*10 + pills*50)
-- ============================================================

local r = mock_player(20, 0, 10.0, 2)
staged.stage3_full(r)
t:eq(r._fitness, 10.0 * 3 + 20 * 10 + 2 * 50,
    "stage3: lifetime=10 visited=20 pills=2  →  " .. (10*3+20*10+2*50))

local r_no_pill  = mock_player(0, 0, 0.0, 0)
local r_one_pill = mock_player(0, 0, 0.0, 1)
staged.stage3_full(r_no_pill)
staged.stage3_full(r_one_pill)
t:eq(r_one_pill._fitness - r_no_pill._fitness, 50,
    "stage3: each pill worth exactly 50 points")

-- pill bonus scales linearly
local r_two = mock_player(0, 0, 0.0, 2)
staged.stage3_full(r_two)
t:eq(r_two._fitness, 100,
    "stage3: 2 pills = 100 points (zero survival, zero cells)")

local r_zero = mock_player(0, 0, 0.0, 0)
staged.stage3_full(r_zero)
t:eq(r_zero._fitness, 0, "stage3: all zero inputs → fitness 0")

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
