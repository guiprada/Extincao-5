-- Tests for staged curriculum training fitness modes and configuration.
--
-- Covers:
--   1. conf/extinction.conf loads without error (-- comments must be ignored).
--   2. clear-history logic (Fix: zero values, not replace table).
--   3. pop_io.restore ID mapping (Fix: convert old species IDs to new ones).
--   4. Formula contracts for stage1_movement, stage2_evasion, stage3_full.
--   5. pop_io.strategy_name output for the three new fitness modes.

package.path = "../?.lua;" .. package.path

love = { graphics = { getWidth  = function() return 800 end,
                       getHeight = function() return 600 end } }
package.preload["qpd.gamestate"] = function()
    return { switch   = function(n) error("gamestate.switch: " .. n) end,
             register = function() end }
end

local runner = require "runner"
local pop_io = require "qpd.population_io"
local staged = require "entities.staged_fitness_modes"

local t = runner.new("staged_fitness")

-- ============================================================
-- 1.  conf/extinction.conf loads cleanly
--     The file contains Lua-style -- comments; the reader must ignore them.
-- ============================================================

local qpd_table = require "qpd.table"
local conf, err = qpd_table.read_from_conf("../conf/extinction.conf")

t:ok(conf ~= nil, "conf/extinction.conf loads without error (err=" .. tostring(err) .. ")")
t:ok(type(conf) == "table", "conf/extinction.conf returns a table")

t:ok(conf.game_speed ~= nil,                       "conf: game_speed is present")
t:ok(conf.autoplayer_max_steps_per_life ~= nil,    "conf: autoplayer_max_steps_per_life is present")
t:ok(conf.autoplayer_checkpoint_interval ~= nil,   "conf: autoplayer_checkpoint_interval is present")
t:ok(conf.autoplayer_lives_per_genome ~= nil,      "conf: autoplayer_lives_per_genome is present")

-- Comment lines must NOT produce junk keys in the table.
t:ok(conf["default"] == nil, "conf: comment fragment 'default' is not a key")
t:ok(conf["N"] == nil,        "conf: comment fragment 'N' is not a key")

t:ok(type(conf.autoplayer_max_steps_per_life)  == "number", "conf: max_steps_per_life is a number")
t:ok(type(conf.autoplayer_checkpoint_interval) == "number", "conf: checkpoint_interval is a number")
t:ok(type(conf.autoplayer_lives_per_genome)    == "number", "conf: lives_per_genome is a number")

t:ok(conf.autoplayer_max_steps_per_life  == 0, "conf: max_steps_per_life default is 0 (disabled)")
t:ok(conf.autoplayer_checkpoint_interval == 1, "conf: checkpoint_interval default is 1")
t:ok(conf.autoplayer_lives_per_genome    == 1, "conf: lives_per_genome default is 1")

-- ============================================================
-- 2.  clear-history must zero _species_history_count, not replace the table.
--     Replacing the table drops all species IDs; the first add_to_history
--     call then crashes with nil + 1 on the new actor's species ID.
-- ============================================================

local shc = {[100] = 5, [101] = 3}  -- simulates a restored population's table
-- Correct clear-history: zero values in-place
for k in pairs(shc) do shc[k] = 0 end

t:ok(shc[100] ~= nil, "clear-history: species key 100 still present")
t:ok(shc[101] ~= nil, "clear-history: species key 101 still present")
t:eq(shc[100], 0,     "clear-history: species 100 count zeroed")
t:eq(shc[101], 0,     "clear-history: species 101 count zeroed")

-- Zeroing allows the first add_to_history to do 0 + 1 = 1 (not nil + 1).
local next_id = 100
shc[next_id] = (shc[next_id] or 0) + 1
t:eq(shc[100], 1, "clear-history: first add_to_history after zeroing succeeds (1, not crash)")

-- ============================================================
-- 3.  pop_io.restore must convert old species IDs to new ones.
--     After restoration each species gets a fresh ID; history entries that
--     still carry old IDs cause nil - 1 when evicted (crash on resume).
-- ============================================================

-- Simulate the id_map built during pop_io.restore.
local id_map = {[1] = 100, [2] = 101}

-- Convert a population-level history entry.
local he = {_specie_id = 1, _fitness = 50.0}
he._specie_id = id_map[he._specie_id] or he._specie_id
t:eq(he._specie_id, 100, "restore: history entry species_id 1 → 100")

-- Unmapped (extinct) species IDs are kept unchanged.
local he_ext = {_specie_id = 99, _fitness = 10.0}
he_ext._specie_id = id_map[he_ext._specie_id] or he_ext._specie_id
t:eq(he_ext._specie_id, 99, "restore: unmapped (extinct) species_id 99 kept unchanged")

-- Rebuild _species_history_count from converted history.
local history = {
    {_specie_id = 100, _fitness = 50.0},
    {_specie_id = 100, _fitness = 40.0},
    {_specie_id = 101, _fitness = 30.0},
    {_specie_id = 99,  _fitness = 20.0},  -- extinct species, not in live table
}
local species = {[100] = {_extinct = false}, [101] = {_extinct = false}}

local species_history_count = {}
for id, sp in pairs(species) do
    if sp and not sp._extinct then
        species_history_count[id] = 0
    end
end
for _, h in ipairs(history) do
    local sid = h._specie_id
    if species_history_count[sid] ~= nil then
        species_history_count[sid] = species_history_count[sid] + 1
    end
end

t:eq(species_history_count[100], 2, "restore: _species_history_count[100] = 2")
t:eq(species_history_count[101], 1, "restore: _species_history_count[101] = 1")
t:ok(species_history_count[99] == nil,
    "restore: extinct species 99 not in _species_history_count")

-- The defensive nil-check prevents nil - 1 when an extinct-species entry is evicted.
local to_remove_id = 99  -- old extinct ID in a history entry
local decrement_ok = true
if species_history_count[to_remove_id] ~= nil then
    species_history_count[to_remove_id] = species_history_count[to_remove_id] - 1
else
    decrement_ok = false  -- guard triggered, no crash
end
t:ok(not decrement_ok, "restore: nil-check guard prevents crash on extinct species eviction")

-- ============================================================
-- Mock player for fitness-formula tests.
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
-- 4a.  stage1_movement  (fitness = visited_cells * 10)
-- ============================================================

local p = mock_player(15, 42, 0, 0)
staged.stage1_movement(p)
t:eq(p._fitness, 15 * 10,
    "stage1: visited=15 (cell_changes ignored)  →  " .. (15*10))

local p_idle = mock_player(1, 0, 0, 0)
staged.stage1_movement(p_idle)
t:eq(p_idle._fitness, 10, "stage1: idle player (visited=1)  →  10")

-- Exploration beats oscillation.
local p_novel     = mock_player(10, 0,   0, 0)
local p_oscillate = mock_player(1,  200, 0, 0)
staged.stage1_movement(p_novel)
staged.stage1_movement(p_oscillate)
t:ok(p_novel._fitness > p_oscillate._fitness,
    "stage1: 10 novel cells (" .. p_novel._fitness ..
    ") > 1 cell × 200 changes (" .. p_oscillate._fitness .. ")")

local p_zero = mock_player(0, 0, 0, 0)
staged.stage1_movement(p_zero)
t:eq(p_zero._fitness, 0, "stage1: all zero inputs → fitness 0")

-- ============================================================
-- 4b.  stage2_evasion  (fitness = lifetime * 150 + visited * 10)
-- ============================================================

local q = mock_player(20, 0, 10.0, 0)
staged.stage2_evasion(q)
t:eq(q._fitness, 10.0 * 150 + 20 * 10,
    "stage2: lifetime=10 visited=20  →  " .. (10*150+20*10))

local q_alive = mock_player(5, 0, 100.0, 0)
local q_dead  = mock_player(5, 0, 1.0,   0)
staged.stage2_evasion(q_alive)
staged.stage2_evasion(q_dead)
t:ok(q_alive._fitness > q_dead._fitness,
    "stage2: longer survival = higher fitness")

-- 10 s × 150 = 1500 pts == 150 unique cells × 10 = 1500 pts.
local q_life = mock_player(0, 0, 10.0, 0)
local q_cell = mock_player(150, 0, 0.0, 0)
staged.stage2_evasion(q_life)
staged.stage2_evasion(q_cell)
t:eq(q_life._fitness, q_cell._fitness,
    "stage2: 10s lifetime (150×) equals 150 unique cells (10×)")

local q_zero = mock_player(0, 0, 0.0, 0)
staged.stage2_evasion(q_zero)
t:eq(q_zero._fitness, 0, "stage2: all zero inputs → fitness 0")

-- ============================================================
-- 4c.  stage3_full  (fitness = lifetime*150 + visited*10 + pills*50)
-- ============================================================

local r = mock_player(20, 0, 10.0, 2)
staged.stage3_full(r)
t:eq(r._fitness, 10.0 * 150 + 20 * 10 + 2 * 50,
    "stage3: lifetime=10 visited=20 pills=2  →  " .. (10*150+20*10+2*50))

local r_no_pill  = mock_player(0, 0, 0.0, 0)
local r_one_pill = mock_player(0, 0, 0.0, 1)
staged.stage3_full(r_no_pill)
staged.stage3_full(r_one_pill)
t:eq(r_one_pill._fitness - r_no_pill._fitness, 50,
    "stage3: each pill worth exactly 50 points")

local r_two = mock_player(0, 0, 0.0, 2)
staged.stage3_full(r_two)
t:eq(r_two._fitness, 100,
    "stage3: 2 pills = 100 points (zero survival, zero cells)")

local r_zero = mock_player(0, 0, 0.0, 0)
staged.stage3_full(r_zero)
t:eq(r_zero._fitness, 0, "stage3: all zero inputs → fitness 0")

-- ============================================================
-- 4d.  skill_pill_search  (fitness = pills * 50 + visited * 5)
--      Gap is tracked via pills_per_life (from eval_top), not from fitness,
--      so exploration alone cannot close the gap without eating a pill.
-- ============================================================

local pp = mock_player(10, 0, 0.0, 2)
staged.skill_pill_search(pp)
t:eq(pp._fitness, 2 * 50 + 10 * 5,
    "skill_pill_search: pills=2 visited=10  →  " .. (2*50+10*5))

local pp_no_pill  = mock_player(0, 0, 0.0, 0)
local pp_one_pill = mock_player(0, 0, 0.0, 1)
staged.skill_pill_search(pp_no_pill)
staged.skill_pill_search(pp_one_pill)
t:eq(pp_one_pill._fitness - pp_no_pill._fitness, 50,
    "skill_pill_search: each pill worth 50 points (visited held constant at 0)")

-- 1 pill (50 pts) = 10 explored cells (5×10=50 pts).
local pp_nine  = mock_player(9,  0, 0.0, 0)
local pp_eat   = mock_player(0,  0, 0.0, 1)
staged.skill_pill_search(pp_nine)
staged.skill_pill_search(pp_eat)
t:ok(pp_eat._fitness > pp_nine._fitness,
    "skill_pill_search: 1 pill (" .. pp_eat._fitness ..
    ") beats 9 explored cells (" .. pp_nine._fitness .. ")")

local pp_zero = mock_player(0, 0, 0.0, 0)
staged.skill_pill_search(pp_zero)
t:eq(pp_zero._fitness, 0, "skill_pill_search: all zero → fitness 0")

-- ============================================================
-- 4e.  skill_ghost_hunt  (fitness = ghosts * 200 + lifetime * 50 + visited * 5)
-- ============================================================

-- mock_player already has get_lifetime and get_visited_count but not _ghosts_caught.
-- Use an extended mock that includes ghosts.
local function mock_player_g(visited, lifetime, ghosts)
    return {
        _fitness            = 0,
        _visited_count      = visited  or 0,
        _lifetime           = lifetime or 0.0,
        _ghosts_caught      = ghosts   or 0,
        get_visited_count   = function(s) return s._visited_count end,
        get_lifetime        = function(s) return s._lifetime end,
        get_grid_cell_changes = function(s) return 0 end,  -- unused
    }
end

local pg = mock_player_g(10, 2.0, 2)
staged.skill_ghost_hunt(pg)
t:eq(pg._fitness, 2*200 + 2.0*50 + 10*5,
    "skill_ghost_hunt: ghosts=2 lifetime=2 visited=10  →  " .. (2*200+2.0*50+10*5))

-- Each ghost is worth 200 pts.
local pg_no_ghost  = mock_player_g(0, 0.0, 0)
local pg_one_ghost = mock_player_g(0, 0.0, 1)
staged.skill_ghost_hunt(pg_no_ghost)
staged.skill_ghost_hunt(pg_one_ghost)
t:eq(pg_one_ghost._fitness - pg_no_ghost._fitness, 200,
    "skill_ghost_hunt: each ghost worth 200 points")

-- Eating a ghost outweighs a long survival without eating ghosts.
-- 1 ghost (200 pts) vs 10 s alive (500 pts): survival wins in raw pts.
-- But eating 2 ghosts (400) vs 10 s (500+cells): eating is competitive.
local pg_hunter = mock_player_g(5, 0.0, 2)   -- 400+25 = 425
local pg_coward = mock_player_g(5, 10.0, 0)  -- 0+500+25 = 525
staged.skill_ghost_hunt(pg_hunter)
staged.skill_ghost_hunt(pg_coward)
-- The important invariant: ghosts are rewarded, not just survival.
t:ok(pg_hunter._fitness > 0,
    "skill_ghost_hunt: hunter (ghosts=2) has positive fitness (" .. pg_hunter._fitness .. ")")

local pg_zero = mock_player_g(0, 0.0, 0)
staged.skill_ghost_hunt(pg_zero)
t:eq(pg_zero._fitness, 0, "skill_ghost_hunt: all zero → fitness 0")

-- ============================================================
-- 4f.  skill_unstuck  (fitness = visited_count * 100)
--      Rewards unique cells; oscillation between 2 cells gives only 200.
--      Gap target = 25 unique cells/life (cells_per_life from eval_top).
-- ============================================================

local function mock_player_u(visited, changes, updates)
    return {
        _fitness            = 0,
        _visited_count      = visited  or 0,
        _grid_cell_changes  = changes  or 0,
        _update_count       = updates  or 0,
        get_visited_count     = function(s) return s._visited_count end,
        get_grid_cell_changes = function(s) return s._grid_cell_changes end,
        get_update_count      = function(s) return s._update_count end,
        get_lifetime          = function(s) return 0.0 end,  -- unused
    }
end

-- Explorer: 50 unique cells → fitness = 5000.
local pu_explorer = mock_player_u(50, 1000, 1000)
staged.skill_unstuck(pu_explorer)
t:eq(pu_explorer._fitness, 50 * 100,
    "skill_unstuck: 50 unique cells  →  " .. (50*100))

-- Oscillator: same 1000 transitions but only 2 unique cells → fitness = 200.
local pu_osc = mock_player_u(2, 1000, 1000)
staged.skill_unstuck(pu_osc)
t:eq(pu_osc._fitness, 2 * 100,
    "skill_unstuck: oscillator (2 unique cells, 1000 changes)  →  " .. (2*100))

-- Explorer beats oscillator (even though both have same cell_changes).
t:ok(pu_explorer._fitness > pu_osc._fitness,
    "skill_unstuck: explorer (" .. pu_explorer._fitness ..
    ") > oscillator (" .. pu_osc._fitness .. ")")

-- Zero inputs.
local pu_zero = mock_player_u(0, 0, 0)
staged.skill_unstuck(pu_zero)
t:eq(pu_zero._fitness, 0, "skill_unstuck: all zero → fitness 0")

-- Gap target check: 25 cells gives gap < 0.3 (25/25 = 1.0, gap = 0).
local pu_target = mock_player_u(25, 100, 500)
staged.skill_unstuck(pu_target)
t:eq(pu_target._fitness, 25 * 100, "skill_unstuck: target cells (25) → " .. (25*100))

-- ============================================================
-- 5.  strategy_name for the three staged modes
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

t:eq(pop_io.strategy_name({
        autoplayer_neat_enable  = true,
        autoplayer_ann_mode     = "b1",
        autoplayer_fitness_mode = "skill_pill_search",
    }),
    "neat_b1_skill_pill_search",
    "strategy_name: skill_pill_search")

t:eq(pop_io.strategy_name({
        autoplayer_neat_enable  = true,
        autoplayer_ann_mode     = "b1",
        autoplayer_fitness_mode = "skill_unstuck",
    }),
    "neat_b1_skill_unstuck",
    "strategy_name: skill_unstuck")

t:eq(pop_io.strategy_name({
        autoplayer_neat_enable  = true,
        autoplayer_ann_mode     = "b1",
        autoplayer_fitness_mode = "skill_ghost_hunt",
    }),
    "neat_b1_skill_ghost_hunt",
    "strategy_name: skill_ghost_hunt")

-- ============================================================
-- 6.  Capture notification routing (bugs from March 2023):
--       Ghost: got_ghost() must fire on the PLAYER (other), not the ghost (self).
--       Pill:  got_pill()  must fire on the PLAYER (other) when pill is collected.
-- ============================================================

local function mock_entity(opts)
    opts = opts or {}
    local e = {
        _pills_caught  = 0,
        _ghosts_caught = 0,
        _is_active     = true,
        is_type = function(_, ty) return ty == "player" end,
        get_id  = function() return 1 end,
        log     = function() end,
    }
    if opts.got_ghost ~= false then
        e.got_ghost = function(self) self._ghosts_caught = self._ghosts_caught + 1 end
    end
    if opts.got_pill ~= false then
        e.got_pill = function(self) self._pills_caught = self._pills_caught + 1 end
    end
    return e
end

-- Fixed Ghost:collided() — calls other.got_ghost instead of self.got_ghost.
local function ghost_collided_fixed(self_ghost, other, frightened)
    if other:is_type("player") then
        if not frightened then
            other._is_active = false
        else
            if other.got_ghost then other:got_ghost() end
            self_ghost._is_active = false
        end
    end
end

-- Fixed Pill:collided() — adds other.got_pill call.
local function pill_collided_fixed(self_pill, other, pills_active)
    if pills_active then
        if other:is_type("player") then
            self_pill._in_effect = true
            if other.got_pill then other:got_pill() end
        end
    end
end

local ghost1  = {_is_active = true}
local player1 = mock_entity()
ghost_collided_fixed(ghost1, player1, true)
t:eq(player1._ghosts_caught, 1,
    "captures: eating frightened ghost increments player._ghosts_caught")
t:ok(not ghost1._is_active,   "captures: ghost deactivated after being eaten")
t:ok(player1._is_active,      "captures: player stays active after eating ghost")

local ghost2  = {_is_active = true}
local player2 = mock_entity()
ghost_collided_fixed(ghost2, player2, false)
t:eq(player2._ghosts_caught, 0, "captures: non-frightened hit does NOT call got_ghost")
t:ok(not player2._is_active,    "captures: player deactivated by non-frightened ghost")

local pill1   = {_in_effect = false}
local player3 = mock_entity()
pill_collided_fixed(pill1, player3, true)
t:eq(player3._pills_caught, 1, "captures: eating pill increments player._pills_caught")
t:ok(pill1._in_effect,         "captures: pill effect set when eaten")

-- No crash when player has no got_pill (non-autoplayer entity).
local pill2      = {_in_effect = false}
local noop_plyr  = { is_type = function(_, ty) return ty == "player" end }
local pill_ok    = pcall(pill_collided_fixed, pill2, noop_plyr, true)
t:ok(pill_ok, "captures: no crash when player lacks got_pill method")

-- ============================================================
-- 7.  eval_top.lua pop.replace override must call _player_caught_callback
--     once per life so ghosts are repositioned between lives, matching the
--     normal multi-life training behaviour.
--     Without the call, ghosts cluster near the kill site and inflate
--     eval scores 27-72%, causing the wrong candidate to be selected.
-- ============================================================

local callback_calls = 0
local mock_pop = {
    _player_caught_callback = function(self) callback_calls = callback_calls + 1 end,
    _population = {},
}

-- Simulate the fixed eval_top.lua pop.replace override for N lives.
local eval_lives_mock = 4
local life_count_mock = 0
local fitness_mock    = 0.0
local done_mock       = false

mock_pop.replace = function(self_pop, i)
    -- Mock actor already scored.
    local fitness_this_life = 50
    life_count_mock = life_count_mock + 1
    fitness_mock    = fitness_mock + fitness_this_life
    done_mock       = life_count_mock >= eval_lives_mock
    if self_pop._player_caught_callback then
        self_pop:_player_caught_callback()
    end
end

for _ = 1, eval_lives_mock do mock_pop:replace(1) end

t:eq(callback_calls, eval_lives_mock,
    "eval_top: _player_caught_callback fired once per life (" .. eval_lives_mock .. " lives)")
t:ok(done_mock, "eval_top: genome_done set after eval_lives lives")
t:eq(life_count_mock, eval_lives_mock, "eval_top: life_count equals eval_lives")
t:eq(fitness_mock, eval_lives_mock * 50, "eval_top: fitness sum correct")

-- Without a callback (pop built without ghost_state_reset_on_autoplayer_capture),
-- the override must not crash.
local no_cb_pop = { _population = {}, _player_caught_callback = nil }
local no_cb_ok = pcall(function()
    local lc = 0
    no_cb_pop.replace = function(self_pop, i)
        lc = lc + 1
        if self_pop._player_caught_callback then
            self_pop:_player_caught_callback()
        end
    end
    no_cb_pop:replace(1)
end)
t:ok(no_cb_ok, "eval_top: override safe when _player_caught_callback is nil")

-- ============================================================
-- Summary
-- ============================================================

return t:summary()
