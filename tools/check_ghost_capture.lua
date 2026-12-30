-- tools/check_ghost_capture.lua
--
-- Verifies that when a frightened ghost collides with the player,
-- the player's _ghosts_caught counter increments.
-- Uses the real game code path (entities/Ghost.lua:collided).
--
-- Exit 0: PASS   Exit 1: FAIL
-- Usage (from project root): luajit tools/check_ghost_capture.lua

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

-- 1 player, 1 ghost (frightened state collision scenario).
_BATCH_CONF = {
	autoplayer_active_population              = 1,
	autoplayer_initial_random_population_size = 0,
	autoplayer_neat_enable                    = true,
	autoplayer_ann_mode                       = "b1",
	autoplayer_fitness_mode                   = "stage2_evasion",
	autoplayer_max_steps_per_life             = 0,
	ghost_active_population                   = 1,
	ghost_initial_random_population_size      = 0,
	ghost_state_reset_on_autoplayer_capture   = false,
	headless                                  = true,
}

local ok, err = xpcall(function()
	local extinction = require "gamestates.extinction"
	extinction.load()

	local player = extinction.AutoPlayerPopulation._population[1]
	local ghosts = extinction.GhostPopulation:get_population()
	local ghost  = ghosts[1]
	local dt     = extinction.max_dt

	if not player then
		io.stderr:write("FAIL: no player in population\n")
		os.exit(1)
	end
	if not ghost then
		io.stderr:write("FAIL: no ghost in population\n")
		os.exit(1)
	end

	-- Ensure both actors are active.
	player._is_active = true
	ghost._is_active  = true

	-- Set game ghost state to frightened.
	-- Ghost.set_state(extinction.ghost_state) is called each update, so
	-- setting extinction.ghost_state = "frightened" makes the collision
	-- handler enter the "eat ghost / notify player" branch.
	extinction.ghost_state = "frightened"

	-- Reposition ghost to the player's current cell.
	-- Ghost:update() checks distance to player; same cell = distance 0 < tilesize.
	ghost:reposition({x = player._cell.x, y = player._cell.y})

	local initial = player._ghosts_caught or 0

	for _ = 1, 20 do
		extinction.update(dt)
		if (player._ghosts_caught or 0) > initial then break end
	end

	local final = player._ghosts_caught or 0
	if final > initial then
		print(string.format("PASS: player._ghosts_caught = %d (was %d)", final, initial))
		os.exit(0)
	else
		io.stderr:write(string.format(
			"FAIL: player._ghosts_caught = %d after 20 updates (expected > %d)\n",
			final, initial))
		os.exit(1)
	end
end, debug and debug.traceback or tostring)

if not ok then
	io.stderr:write("FAIL (error): " .. tostring(err) .. "\n")
	os.exit(1)
end
