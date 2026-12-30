-- tools/check_pill_capture.lua
--
-- Verifies two things about pill capture in the real game:
--   1. player._pills_caught increments when the player reaches a pill cell.
--   2. stage3_full fitness accounts for _pills_caught (50 pts per pill).
-- Uses the real game code path (entities/Pill.lua:collided).
--
-- Exit 0: PASS   Exit 1: FAIL
-- Usage (from project root): luajit tools/check_pill_capture.lua

package.path = "./?.lua;" .. package.path

local _stub_font  = { getHeight = function() return 12 end,
                       getWidth  = function() return 8  end }
local _stub_image = { getDimensions = function() return 32, 32 end,
                       getWidth  = function() return 32 end,
                       getHeight = function() return 32 end }
love = {
	graphics = {
		getWidth   = function()    return 800 end,
		getHeight  = function()    return 600 end,
		newImage   = function()    return _stub_image end,
		newFont    = function()    return _stub_font  end,
		setFont    = function()    end,
		getColor   = function()    return 1, 1, 1, 1 end,
		setColor   = function()    end,
		draw       = function()    end,
		print      = function()    end,
		printf     = function()    end,
		circle     = function()    end,
		line       = function()    end,
		rectangle  = function()    end,
		setCanvas  = function()    end,
		clear      = function()    end,
		present    = function()    end,
	},
	keyboard  = { isDown = function() return false end },
	filesystem = {
		isDirectory       = function() return false end,
		isFile            = function() return false end,
		getDirectoryItems = function() return {}    end,
	},
	window = { setMode = function() end, setTitle = function() end },
}

local qpd = require "qpd.qpd"
qpd.files.load("qpd/services/files.conf")
qpd.files.load("conf/files.conf")
qpd.keymap.load(qpd.files.keymap_conf)
qpd.strings.load(qpd.files.str_en)
qpd.fonts.load(qpd.files.fonts_conf)

-- 1 player, 1 pill, no ghosts so player cannot die during the test.
-- stage3_full fitness mode so the pill bonus is active.
_BATCH_CONF = {
	autoplayer_active_population              = 1,
	autoplayer_initial_random_population_size = 0,
	autoplayer_neat_enable                    = true,
	autoplayer_ann_mode                       = "b1",
	autoplayer_fitness_mode                   = "stage3_full",
	autoplayer_max_steps_per_life             = 0,
	ghost_active_population                   = 0,
	ghost_initial_random_population_size      = 0,
	pill_active_population                    = 1,
	headless                                  = true,
}

local ok, err = xpcall(function()
	local extinction = require "gamestates.extinction"
	extinction.load()

	local player = extinction.AutoPlayerPopulation._population[1]
	local pill   = extinction.pillsPopulation._population[1]
	local dt     = extinction.max_dt

	if not player then
		io.stderr:write("FAIL: no player in population\n")
		os.exit(1)
	end
	if not pill then
		io.stderr:write("FAIL: no pill in population\n")
		os.exit(1)
	end

	-- Reposition the player to the pill's current grid cell.
	-- During the next extinction.update():
	--   1. pillsPopulation:update() registers the pill in the grid.
	--   2. AutoPlayerPopulation:update() registers the player at the same cell.
	--   3. grid.update_collision fires pill:collided(player).
	--   4. Pill:collided → Pill.pills_active → player:got_pill() → _pills_caught++.
	player:reposition({x = pill._cell.x, y = pill._cell.y})

	local initial = player._pills_caught or 0

	for _ = 1, 20 do
		extinction.update(dt)
		if (player._pills_caught or 0) > initial then break end
	end

	local final = player._pills_caught or 0
	if final <= initial then
		io.stderr:write(string.format(
			"FAIL: player._pills_caught = %d after 20 updates (expected > %d)\n",
			final, initial))
		os.exit(1)
	end

	-- Verify the pill bonus reaches stage3_full fitness.
	-- stage3_full = lifetime * 150 + visited * 10 + _pills_caught * 50
	-- With _pills_caught >= 1 the pill contribution is at least 50.
	local staged = require "entities.staged_fitness_modes"
	local player_snapshot = {
		_lifetime            = 0,
		_pills_caught        = final,
		get_lifetime         = function(self) return self._lifetime end,
		get_visited_count    = function() return 0 end,
	}
	staged.stage3_full(player_snapshot)
	local computed = player_snapshot._fitness
	local expected_pill_bonus = final * 50
	if not computed or computed < expected_pill_bonus then
		io.stderr:write(string.format(
			"FAIL: stage3_full fitness = %s but expected >= %d pill bonus\n",
			tostring(computed), expected_pill_bonus))
		os.exit(1)
	end

	print(string.format(
		"PASS: player._pills_caught = %d, stage3_full pill contribution = %d pts",
		final, expected_pill_bonus))
	os.exit(0)
end, debug and debug.traceback or tostring)

if not ok then
	io.stderr:write("FAIL (error): " .. tostring(err) .. "\n")
	os.exit(1)
end
