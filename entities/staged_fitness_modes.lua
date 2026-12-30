-- Fitness modes for staged curriculum training.
-- Self-contained: no game-stack dependencies so this file is importable
-- directly in the unit-test environment (tests_unit/).
--
-- AutoPlayer_NEAT.lua requires this module and registers each function
-- into its local fitness_modes table.  The tests require the same module
-- and call the functions directly — if the formula changes here, both
-- production code and tests stay in sync automatically.

local staged = {}

-- Stage 1 — no ghosts, no pills.
-- Reward only novel cells visited.  Cell-changes (going back and forth
-- between two cells) are intentionally NOT rewarded so the agent cannot
-- score by oscillating.
function staged.stage1_movement(self)
	self._fitness = self:get_visited_count() * 10
end

-- Stage 2 — ghosts active, no pills.
-- Reward survival time + novel cells so the agent stays alive AND explores.
-- Survival weight (150) is ~15× cells (10) so surviving 1 extra second beats
-- visiting 15 extra cells — the agent should prioritise ghost avoidance.
function staged.stage2_evasion(self)
	self._fitness = self:get_lifetime() * 150 + self:get_visited_count() * 10
end

-- Stage 3 — full game (ghosts + pills).
-- Reward survival + exploration + pill collection.
function staged.stage3_full(self)
	self._fitness = self:get_lifetime() * 150 + self:get_visited_count() * 10
		+ self._pills_caught * 50
end

-- Skill: pill search — no ghosts, 2 pills.
-- Primary incentive is pill collection; exploration is secondary.
-- Compared against the baseline_pill specialist.
function staged.skill_pill_search(self)
	self._fitness = self._pills_caught * 50 + self:get_visited_count() * 5
end

-- Skill: unstuck — no ghosts, no pills.
-- Rewards constant motion: penalise every tick spent in the same cell.
-- stuck_ticks = updates - grid_cell_changes.
-- Compared against the baseline specialist (which has max_stuck_s ≈ 0.19 s).
function staged.skill_unstuck(self)
	local stuck_ticks = self:get_update_count() - self:get_grid_cell_changes()
	self._fitness = self:get_visited_count() * 10 - stuck_ticks
end

return staged
