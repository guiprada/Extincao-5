local gs = {}

local qpd = require "qpd.qpd"

local GridActor = require "entities.GridActor"
local GeneticPopulation = require "entities.GeneticPopulation"
local AutoPlayer = require "entities.AutoPlayer"
local AutoPlayer_NEAT = require "entities.AutoPlayer_NEAT"
local Population = require "entities.Population"
local Ghost = require "entities.Ghost"
local Ghost_Genetic = require "entities.Ghost_Genetic"

local ghost_classes = {
	Ghost         = Ghost,
	Ghost_Genetic = Ghost_Genetic,
	-- Ghost_NE   = require "entities.Ghost_NE",   -- future
	-- Ghost_NEAT = require "entities.Ghost_NEAT",  -- future
}
local Pill = require "entities.Pill"
local ANN = require "qpd.ann"
local pop_io = require "qpd.population_io"

--------------------------------------------------------------------------------
local color_array = {}
color_array[1] = qpd.color.gray
color_array[2] = qpd.color.pink
color_array[3] = qpd.color.red
color_array[4] = qpd.color.brown
color_array[5] = qpd.color.violet
color_array[6] = qpd.color.gold
color_array[7] = qpd.color.darkblue
color_array[8] = qpd.color.skyblue
color_array[9] = qpd.color.green
color_array[10] = qpd.color.darkgreen
color_array[11] = qpd.color.purple
color_array[12] = qpd.color.darkpurple
color_array[13] = qpd.color.magenta
color_array[14] = qpd.color.beige
color_array[15] = qpd.color.orange
color_array[16] = qpd.color.lime

local TILESIZE_SPEED_FACTOR = 34

-- Compute the physics-safe max dt given the current tilesize and speed factors.
-- Hard collision-detection limit is strictly less than tilesize/2: two actors
-- approaching each other must not pass through in one step, so combined motion
-- must be strictly < tilesize, i.e. each moves strictly < tilesize/2.
-- We use 4/9 (~0.444) as a safety margin below that hard limit.
-- Multiplying by (1-1e-9) makes max_dt strictly conservative: IEEE 754 rounding
-- can make speed*(tilesize*4/9/speed) land just above tilesize*4/9 otherwise.
local function compute_max_dt(tilesize, autoplayer_speed, ghost_speed)
	local max_speed = qpd.value.max(autoplayer_speed, ghost_speed)
	return (tilesize * 4 / 9) / max_speed * (1 - 1e-9)
end

--------------------------------------------------------------------------------
local function set_ghost_state(state)
	local time = (state == "chasing") and gs.ghost_chase_time
	time = time or ((state == "scattering") and gs.ghost_scatter_time)
	time = time or ((state == "frightened") and gs.pill_effect_time)

	if not time then
		print("[ERROR] - Tried to set invalid ghost state", state)
	else
		gs.ghost_state = state
		gs.ghost_state_timer:reset(time)
		if state == "frightened" then
			gs.got_pill = false
			gs.pill_is_in_effect = false
		end
	end
end

local function reset_ghost_state()
	set_ghost_state("scattering")
end

local ghost_start_positions = {
	{x = 2, y = 2},
	{x = 27, y = 13},
	{x = 2, y = 13},
	{x = 27, y = 2},
}

local function reposition_ghosts()
	for i, ghost in ipairs(gs.GhostPopulation:get_population()) do
		local idx = (i-1)%4 + 1
		local pos = ghost_start_positions[idx]
		ghost:reposition(pos, nil, idx)
	end
end

local function player_caught_callback()
	set_ghost_state("chasing")
	reposition_ghosts()
end

local function change_ghost_state_callback()
	local ghosts = gs.GhostPopulation:get_population()

	if (gs.ghost_state == "scattering") then
	-- if game.ghost_state == "frightened" do nothing
		gs.ghost_state = "chasing"
		for i = 1, #ghosts do
			ghosts[i]:flip_direction()
		end

		gs.ghost_state_timer:reset(gs.ghost_chase_time)
	elseif (gs.ghost_state == "chasing") then
		gs.ghost_state = "scattering"
		for i = 1, #ghosts do
			ghosts[i]:flip_direction()
		end

		gs.ghost_state_timer:reset(gs.ghost_scatter_time)
	end
end

local function got_pill_update_callback(value)
	gs.got_pill = value
end

local function pill_effect_time_left_update_callback(value)
	gs.pill_effect_time_left = value
end

local function add_ghost()
	gs.GhostPopulation:add_active()
end

local function save_config_to_file(file_path, config_table)
	local file, err = io.open(file_path, "w")
	if file then
		for key, value in pairs(config_table) do
			file:write(key .. " = " .. tostring(value) .. "\n")
		end
	else
		print("[ERROR] - extinction.load() - failed to save configurations used", err)
	end
end

--------------------------------------------------------------------------------
function gs.load(map_file_path)
	gs.width = love.graphics.getWidth()
	gs.height = love.graphics.getHeight()
	gs.paused = false

	-- load game.conf settings
	local extinction_conf = qpd.table.read_from_conf(qpd.files.extinction_conf)
	local games_conf = qpd.table.read_from_conf(qpd.files.games_conf)
	gs.game_conf = {}
	if extinction_conf and games_conf then
		qpd.table.merge(gs.game_conf, extinction_conf)
		qpd.table.merge(gs.game_conf, games_conf)
	end
	-- Batch overrides: set by run_headless.lua via --conf flags.
	if _BATCH_CONF then
		qpd.table.merge(gs.game_conf, _BATCH_CONF)
	end
	if not gs.game_conf then
		print("Failed to read games.conf or extinction.conf")
	else
		gs.headless = gs.game_conf.headless or false
		gs.game_speed = gs.game_conf.game_speed or 100
		gs.default_zoom = gs.game_conf.default_zoom

		if gs.game_conf.enable_new_speciation == true then
			GeneticPopulation:set_new_speciation(true)
		end

		gs.game_fixed_distance_per_update = gs.game_conf.game_fixed_distance_per_update

		gs.fps = qpd.fps.new()

		-- paused
		gs.paused_text = qpd.text_box.new(
			qpd.strings.paused,
			"huge",
			0,
			2*gs.height/4,
			gs.width,
			"center",
			qpd.color.red)

		-- read map file
		local map_file_path = qpd.files.map_extinction
		gs.map_matrix = qpd.matrix.read_from_file(map_file_path, ',')

		-- create a gs.cell_set
		gs.cell_set = {}
		-- initiate gs.cell_set
		for index, value in ipairs(color_array) do
			gs.cell_set[index] = qpd.cell_color.new(value)
		end

		-- add sprites
		local brick_sprite = love.graphics.newImage(qpd.files.spr_brick)
		gs.cell_set[#gs.cell_set+1] = qpd.cell_sprite.new(brick_sprite)
		gs.cell_set[#gs.cell_set+1] = gs.cell_set[#gs.cell_set]

		-- create the on_screen tilemap_view
		gs.tilemap_view = qpd.tilemap_view.new(gs.map_matrix, gs.cell_set, gs.width, gs.height)

		-- set camera zoom
		-- gs.qpd.tilemap_view.camera:set_scale(gs.default_zoom)

		-- set ANN learning rate
		ANN.set_learning_rate(gs.game_conf.autoplayer_ann_learning_rate)

		if gs.game_conf.autoplayer_ann_initial_weights then
			ANN.set_initialize_value(gs.game_conf.autoplayer_ann_initial_weights)
		end

		if gs.game_conf.autoplayer_ann_random_spread then
			ANN.set_randon_spread(gs.game_conf.autoplayer_ann_random_spread)
		end

		-- create grid
		local collisions = {}
		collisions[0] = false
		for i = 1, #gs.cell_set, 1 do
			collisions[i] = true
		end
		gs.grid = qpd.grid.new(gs.map_matrix, collisions)

		-- seed with a known value
		gs.game_conf.seed = _BATCH_SEED or gs.game_conf.seed or os.time()
		qpd.random.seed(gs.game_conf.seed)

		-- Build run directory: runs/<strategy>/<seed>/
		local strategy    = pop_io.strategy_name(gs.game_conf)
		gs._run_dir       = "runs/" .. strategy .. "/" .. tostring(gs.game_conf.seed)
		if package.config:sub(1,1) == "\\" then
			os.execute('mkdir "' .. gs._run_dir:gsub("/", "\\") .. '" 2>nul')
		else
			os.execute('mkdir -p "' .. gs._run_dir .. '"')
		end
		gs._last_saved_count      = 0
		gs._checkpoint_interval   = gs.game_conf.autoplayer_checkpoint_interval or 50

		-- Keep logs/ working as before (data files land in the run dir now).
		local this_log_path = gs._run_dir .. "/run"

		-- Create a logger
		local event_logger_file_path = this_log_path .. ".data"
		local event_logger_columns = {"timestamp", "actor_id", "actor_type", "event_type", "other", "cell_x", "cell_y", "updates", "no_pill_updates", "visited_count", "grid_cell_changes", "collision_count", "lifetime", "genes"}
		local event_logger = qpd.logger:new(event_logger_file_path, event_logger_columns, 10)

		-- Initialze GridActor
		GridActor.init(gs.grid, gs.tilemap_view.tilesize, event_logger)

		gs.tilesize_adjusted_speed = gs.game_speed * gs.tilemap_view.tilesize / TILESIZE_SPEED_FACTOR

		-- pills
		gs.got_pill = false
		gs.pill_is_in_effect = false
		Pill.init(
			gs.grid,
			got_pill_update_callback,
			pill_effect_time_left_update_callback
		)
		gs.pill_effect_time = gs.game_conf.pill_effect_time
		gs.pillsPopulation = Population:new(
			Pill,
			gs.game_conf.pill_active_population,
			{pill_effect_time = gs.pill_effect_time}
		)

		-- Initialize Ghosts
		gs.ghost_chase_time = gs.game_conf.ghost_chase_time
		gs.ghost_scatter_time = gs.game_conf.ghost_scatter_time
		gs.ghost_speed_factor = gs.game_conf.ghost_speed_factor
		gs.ghost_sequential_home = gs.game_conf.ghost_sequential_home

		local GhostClass = ghost_classes[gs.game_conf.ghost_class] or Ghost

		if gs.game_conf.ghost_shuffle_try_order then
			GhostClass.set_shuffle_try_order(true)
		end

		gs.ghost_state_timer = qpd.timer.new(gs.ghost_scatter_time, change_ghost_state_callback)
		reset_ghost_state()
		-- print(gs.ghost_state)
		-- gs.ghost_states = {"scattering", "chasing", "frightened"}
		GhostClass.init(
			gs.grid,
			gs.ghost_state,
			gs.game_conf.ghost_target_spread,
			gs.game_conf.ghost_fear_spread,
			gs.game_conf.ghost_fear_on,
			gs.game_conf.ghost_chase_feared_on,
			gs.game_conf.ghost_scatter_feared_on
		)

		if gs.game_conf.ghost_population_target_offset_array then
			local ghost_population_target_offset_array = qpd.table.read_from_string(gs.game_conf.ghost_population_target_offset_array)
			gs.GhostPopulation = GeneticPopulation:new(
				GhostClass,
				#ghost_population_target_offset_array,
				0,
				0
			)
			local ghost_population = gs.GhostPopulation:get_population()
			for i, target in ipairs(ghost_population_target_offset_array) do
				ghost_population[i]:set_target_offset(target)
			end
		else
			gs.GhostPopulation = GeneticPopulation:new(
				GhostClass,
				gs.game_conf.ghost_active_population,
				gs.game_conf.ghost_initial_random_population_size or 0,
				gs.game_conf.ghost_population_history_size or 0
			)
		end

		if GhostClass.set_sibling_ghosts then
			GhostClass.set_sibling_ghosts(gs.GhostPopulation:get_population())
		end

		if GhostClass.set_pills then
			GhostClass.set_pills(gs.pillsPopulation:get_population())
		end

		Ghost.set_fitness_mode(gs.game_conf.ghost_fitness_mode)

		if gs.game_conf.ghost_state_reset_on_autoplayer_capture then
			for i, ghost in ipairs(gs.GhostPopulation) do
				local target_offset = ghost:get_target_offset()
				local direction = "right"
				local pos = {x = 2, y = 6}
				if i%2 == 0 then
					pos.x = 26
					direction = "left"
				end
			end
		end

		reposition_ghosts()

		-- Initalize Autoplayer
		gs.autoplayer_speed_factor = gs.game_conf.autoplayer_speed_factor

		if gs.game_conf.autoplayer_neat_enable then
			AutoPlayer_NEAT.init(
				gs.game_conf.autoplayer_search_path_length,
				gs.game_conf.autoplayer_mutate_chance,
				gs.game_conf.autoplayer_mutate_percentage,
				gs.game_conf.autoplayer_neat_add_neuron_chance,
				gs.game_conf.autoplayer_neat_add_link_chance,
				gs.game_conf.autoplayer_neat_loopback_link_chance,
				gs.game_conf.autoplayer_ann_layers,
				gs.game_conf.autoplayer_ann_mode,
				gs.game_conf.autoplayer_crossover,
				gs.game_conf.autoplayer_fitness_mode,
				gs.game_conf.autoplayer_neat_speciate,
				gs.game_conf.autoplayer_initial_links,
				gs.game_conf.autoplayer_fully_connected,
				gs.game_conf.autoplayer_neat_negative_weight_initialization,
				gs.game_conf.autoplayer_neat_add_neuron_with_unit_activation,
				gs.game_conf.autoplayer_start_idle,
				gs.game_conf.autoplayer_start_on_center,
				gs.game_conf.autoplayer_max_steps_per_life
			)
			gs.AutoPlayerPopulation = GeneticPopulation:new(
				AutoPlayer_NEAT,
				gs.game_conf.autoplayer_active_population,
				gs.game_conf.autoplayer_initial_random_population_size,
				gs.game_conf.autoplayer_population_history_size,
				gs.game_conf.autoplayer_neat_specie_threshold,
				gs.game_conf.ghost_state_reset_on_autoplayer_capture and player_caught_callback or nil
			)
			gs.AutoPlayerPopulation:set_neat_selection(true)
			local lpg = gs.game_conf.autoplayer_lives_per_genome
			if lpg and lpg > 1 then
				gs.AutoPlayerPopulation._lives_per_genome = lpg
			end
		else
			AutoPlayer.init(
				gs.game_conf.autoplayer_search_path_length,
				gs.game_conf.autoplayer_mutate_chance,
				gs.game_conf.autoplayer_mutate_percentage,
				gs.game_conf.autoplayer_ann_layers or false,
				gs.game_conf.autoplayer_ann_mode,
				gs.game_conf.autoplayer_crossover,
				gs.game_conf.autoplayer_ann_backpropagation,
				gs.game_conf.autoplayer_fitness_mode,
				gs.game_conf.autoplayer_collision_purge or false,
				gs.game_conf.autoplayer_rotate_purge or false,
				gs.game_conf.autoplayer_ann_initial_bias,
				gs.game_conf.autoplayer_start_idle,
				gs.game_conf.autoplayer_start_on_center
			)
			gs.AutoPlayerPopulation = GeneticPopulation:new(
				AutoPlayer,
				gs.game_conf.autoplayer_active_population,
				gs.game_conf.autoplayer_initial_random_population_size,
				gs.game_conf.autoplayer_population_history_size,
				nil,
				gs.game_conf.ghost_state_reset_on_autoplayer_capture and player_caught_callback or nil
			)
		end

		-- max dt
		gs.max_dt = compute_max_dt(gs.tilemap_view.tilesize, gs.autoplayer_speed_factor * gs.tilesize_adjusted_speed, gs.ghost_speed_factor * gs.tilesize_adjusted_speed)
		gs.game_conf.max_dt = gs.max_dt

		-- save configuration used
		save_config_to_file(this_log_path .. ".conf", gs.game_conf)


		-- define keyboard actions
		gs.actions_keyup = {}
		gs.actions_keyup[qpd.keymap.keys.exit] =
			function ()
				qpd.gamestate.switch("menu")
			end

		gs.actions_keyup[qpd.keymap.keys.pause] =
			function ()
				if gs.paused then
					gs.paused = false
				else
					gs.paused = true
				end
			end
		gs.actions_keyup['-'] =
			function ()
				if gs.game_speed > 10 then
					gs.game_speed = gs.game_speed - 10
				else
					gs.game_speed = 0.1
				end
				gs.tilesize_adjusted_speed = gs.game_speed * gs.tilemap_view.tilesize / TILESIZE_SPEED_FACTOR
				gs.max_dt = compute_max_dt(gs.tilemap_view.tilesize, gs.autoplayer_speed_factor * gs.tilesize_adjusted_speed, gs.ghost_speed_factor * gs.tilesize_adjusted_speed)
				print("speed:", gs.game_speed)
			end
		gs.actions_keyup['s'] =
			function ()
				if gs.game_speed < 10 then
					gs.game_speed = 10
				end
				if gs.game_speed < 150 then
					gs.game_speed = gs.game_speed + 10
				end
				gs.tilesize_adjusted_speed = gs.game_speed * gs.tilemap_view.tilesize / TILESIZE_SPEED_FACTOR
				gs.max_dt = compute_max_dt(gs.tilemap_view.tilesize, gs.autoplayer_speed_factor * gs.tilesize_adjusted_speed, gs.ghost_speed_factor * gs.tilesize_adjusted_speed)
				print("speed:", gs.game_speed)
			end
		gs.actions_keyup['g'] =
			function ()
				add_ghost()
				print("active ghost added!")
			end
		-- gs.actions_keyup['f'] =
		-- 	function ()
		-- 		gs.game_fixed_distance_per_update = not gs.game_fixed_distance_per_update
		-- 	end
		gs.actions_keyup['h'] =
			function ()
				gs.headless = not gs.headless
			end
	end
end

function gs.draw()
	gs.tilemap_view.camera:draw(
		function ()
			gs.tilemap_view:draw()
			gs.pillsPopulation:draw()
			gs.AutoPlayerPopulation:draw()
			gs.GhostPopulation:draw(gs.ghost_state)
		end)

	gs.fps:draw()
	love.graphics.print(
		gs.AutoPlayerPopulation:get_count(),
		200,
		0)

	if gs.game_conf.autoplayer_neat_enable then
		love.graphics.print(
			"NEAT",
			250,
			0)
	end

	if gs.game_conf.autoplayer_fitness_mode then
		love.graphics.print(
			gs.game_conf.autoplayer_fitness_mode,
			350,
			0)
	end

	love.graphics.print(
		gs.game_conf.autoplayer_ann_mode,
		600,
		0)

	love.graphics.print(
		gs.game_conf.seed,
		750,
		0)


	if gs.paused then
		gs.paused_text:draw()
	end
end

function gs.update(dt)
	-- center camera
	-- gs.tilemap_view:follow(dt, gs.player.speed_factor, gs.player:get_center())
	if not gs.paused then
		-- Clamp dt to max_dt so each physics step stays within the safe
		-- envelope (speed*dt <= tilesize/2).  At high game_speed the
		-- interactive game runs visually slower than real-time, but each
		-- step the AI sees is physically valid and matches headless behaviour
		-- (headless runner always passes max_dt as dt).
		-- Sub-stepping was tried but breaks AI space-time continuity: the AI
		-- would observe N ticks per wall-clock frame instead of one, which
		-- changes training dynamics and is not what the network was designed for.
		if gs.game_fixed_distance_per_update or dt > gs.max_dt then
			dt = gs.max_dt
		end

		local ghost_speed      = gs.ghost_speed_factor      * gs.tilesize_adjusted_speed
		local autoplayer_speed = gs.autoplayer_speed_factor * gs.tilesize_adjusted_speed

		-- clear grid collisions
		gs.grid:clear_collisions()

		--pill
		gs.pillsPopulation:update(dt, 0)

		if (gs.got_pill == true) and (gs.pill_is_in_effect == false) then
			gs.pill_is_in_effect = true
			gs.ghost_state = "frightened"
			gs.ghost_state_timer:stop()
			-- Ghost.set_speed(gs.ghost_speed * gs.ghost_speed_boost)

			local ghosts = gs.GhostPopulation:get_population()
			for i=1, #ghosts, 1 do
				ghosts[i]:flip_direction()
			end
		elseif (gs.pill_is_in_effect == true) and (gs.got_pill == false) then
			gs.pill_is_in_effect = false
			gs.ghost_state = "scattering"

			-- Ghost.set_speed(gs.ghost_speed)
			gs.ghost_state_timer:reset()
			gs.ghost_state_timer:start()
		end

		-- game.ghost_state timer
		gs.ghost_state_timer:update(dt)

		-- set ghost state
		Ghost.set_state(gs.ghost_state)
		gs.GhostPopulation:update(dt, ghost_speed, gs.AutoPlayerPopulation:get_population())

		gs.AutoPlayerPopulation:update(dt, autoplayer_speed, gs.ghost_state)

		-- Checkpoint every autoplayer_checkpoint_interval player replacements.
		if gs.game_conf.autoplayer_neat_enable and gs._run_dir then
			local count = gs.AutoPlayerPopulation._count
			if count - gs._last_saved_count >= gs._checkpoint_interval then
				gs._last_saved_count = count
				pop_io.save(gs._run_dir, gs.AutoPlayerPopulation)
			end
		end
	end
end

function gs.keypressed(key, scancode, isrepeat)
end

function gs.keyreleased(key, scancode)
	local func = gs.actions_keyup[key]

	if func then
		func()
	end
end

function gs.resize(w, h)
	gs.width = w
	gs.height = h

	qpd.fonts.resize(gs.width, gs.height)

	gs.paused_text:resize(0, gs.height/2, gs.width)

	gs.tilemap_view:resize(gs.width, gs.height)

	GridActor.set_tilesize(gs.tilemap_view.tilesize)
	gs.tilesize_adjusted_speed = gs.game_speed * gs.tilemap_view.tilesize / TILESIZE_SPEED_FACTOR
	gs.max_dt = compute_max_dt(gs.tilemap_view.tilesize, gs.autoplayer_speed_factor * gs.tilesize_adjusted_speed, gs.ghost_speed_factor * gs.tilesize_adjusted_speed)

end

function gs.unload()
	-- Final population checkpoint on clean exit.
	if gs.game_conf and gs.game_conf.autoplayer_neat_enable
			and gs.AutoPlayerPopulation and gs._run_dir then
		pop_io.save(gs._run_dir, gs.AutoPlayerPopulation)
	end
	-- the callbacks are saved by the gamestate
	gs = {}
end

return gs