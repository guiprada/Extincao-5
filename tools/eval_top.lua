-- tools/eval_top.lua
--
-- After a training stage ends, evaluates the top N genomes from the final
-- checkpoint for eval_lives lives each (without evolving them) and exports
-- the best to <outdir>/ as genome.json + vectors.json + score.txt.
--
-- This gives a much more reliable fitness estimate than the 3-life training
-- average: winners that scored by luck are exposed, and genuine survivors
-- rise to the top.
--
-- Usage (from project root):
--   luajit tools/eval_top.lua <pop.lua> <top_n> <eval_lives> <outdir> \
--       [--conf-file <file>] ...
--
-- The conf files should match the training stage being evaluated so the
-- game environment (ghosts, pills, fitness mode, step limit) is the same.

package.path = "./?.lua;" .. package.path

-- ============================================================
-- love mock (same as run_headless.lua)
-- ============================================================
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

-- ============================================================
-- Bootstrap services
-- ============================================================
local qpd = require "qpd.qpd"
qpd.files.load("qpd/services/files.conf")
qpd.files.load("conf/files.conf")
qpd.keymap.load(qpd.files.keymap_conf)
qpd.strings.load(qpd.files.str_en)
qpd.fonts.load(qpd.files.fonts_conf)

-- ============================================================
-- Parse args
-- ============================================================
local pop_path   = arg[1]
local top_n      = tonumber(arg[2]) or 50
local eval_lives = tonumber(arg[3]) or 500
local outdir     = arg[4]

if not pop_path or not outdir then
	io.stderr:write(
		"usage: luajit tools/eval_top.lua <pop.lua> <top_n> <eval_lives> <outdir>"
		.. " [--conf-file <file>] ...\n")
	os.exit(2)
end

local _conf_value = require "conf_value"
_BATCH_CONF = {}
-- When true, prints ghost grid positions after the first player death and exits.
-- Used by the integration test to verify ghost-reset behaviour without mocks.
local _verify_ghost_reset = false
-- When set, math.randomseed() is called with this value before the game loads,
-- making ghost/pill initial positions deterministic.  Used by train_skills.sh to
-- compare two populations under exactly the same game conditions (same seed →
-- same starting positions → fair head-to-head score comparison).
local _eval_seed = nil

local i = 5
while arg[i] do
	if arg[i] == "--conf-file" and arg[i+1] then
		local f = io.open(arg[i+1])
		if f then
			for line in f:lines() do
				if not line:match("^%s*%-%-") then
					local key, raw = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
					if key then _BATCH_CONF[key] = _conf_value(raw) end
				end
			end
			f:close()
		end
		i = i + 2
	elseif arg[i] == "--conf" and arg[i+1] then
		local key, raw = arg[i+1]:match("^([^=]+)=(.*)$")
		if key then _BATCH_CONF[key] = _conf_value(raw) end
		i = i + 2
	elseif arg[i] == "--seed" and arg[i+1] then
		_eval_seed = tonumber(arg[i+1])
		i = i + 2
	elseif arg[i] == "--verify-ghost-reset" then
		_verify_ghost_reset = true
		i = i + 1
	else
		i = i + 1
	end
end

-- Evaluation overrides: single player, no random re-init.
-- Lives are tracked by our pop.replace override, not by _lives_per_genome.
_BATCH_CONF.autoplayer_active_population              = 1
_BATCH_CONF.autoplayer_initial_random_population_size = 0
_BATCH_CONF.autoplayer_population_history_size        = top_n + 20
_BATCH_CONF.autoplayer_checkpoint_interval            = 999999  -- no saves during eval

-- ============================================================
-- Load checkpoint and collect top-N candidates
-- ============================================================
local chunk, cerr = loadfile(pop_path)
if not chunk then
	io.stderr:write("[eval_top] cannot load population: " .. tostring(cerr) .. "\n")
	os.exit(1)
end
local pop_data = chunk()
if type(pop_data) ~= "table" or type(pop_data.history) ~= "table" then
	io.stderr:write("[eval_top] " .. pop_path .. ": no history table\n")
	os.exit(1)
end

-- Sort history entries by training fitness (best first).
local hist = {}
for _, e in ipairs(pop_data.history) do
	if e.genome then hist[#hist+1] = e end
end
table.sort(hist, function(a, b) return (a.fitness or 0) > (b.fitness or 0) end)

local candidates = {}
for idx = 1, math.min(top_n, #hist) do
	candidates[idx] = hist[idx]
end

if #candidates == 0 then
	io.stderr:write("[eval_top] no candidates with genomes in history\n")
	os.exit(1)
end

print(string.format("[eval_top] evaluating top %d genomes for %d lives each",
	#candidates, eval_lives))

-- ============================================================
-- Load game and run evaluations
-- ============================================================
local ok, err = xpcall(function()

	-- Fix 2: Set _BATCH_SEED so extinction.lua uses it for qpd.random.seed()
	-- (see gamestates/extinction.lua line ~227: gs.game_conf.seed = _BATCH_SEED or ...).
	-- This makes ghost/pill initial positions and all in-game random calls
	-- deterministic for this invocation.  When compare_populations() calls eval_top
	-- with the same --seed for both old and new populations, the game randomness
	-- cancels out and the score difference is purely from the genome.
	if _eval_seed then _BATCH_SEED = _eval_seed end

	-- Fix 8: Disable population checkpoint saves during eval.  eval_top writes
	-- its own genome.json/vectors.json to outdir; the game's saves would create
	-- files in runs/ that accumulate to ~1 MB per publish round.
	local _pop_io = require "qpd.population_io"
	_pop_io.save = function() return true end

	local extinction = require "gamestates.extinction"
	extinction.load()

	local pop  = extinction.AutoPlayerPopulation
	local ann_module = require "qpd.ann_neat"
	local dt   = extinction.max_dt

	-- Zero _random_init in case the population constructor set it.
	pop._random_init = 0

	-- Clear population history so eval entries are stored without competing
	-- against the training history (which may have higher scores by luck).
	pop._history             = {}
	pop._history_fitness_sum = 0
	if pop._species_history_count then
		for k in pairs(pop._species_history_count) do
			pop._species_history_count[k] = 0
		end
	end

	local actor = pop._population[1]

	local eval_results = {}

	for idx, candidate in ipairs(candidates) do
		local ann          = ann_module.from_genome_data(candidate.genome)
		local life_count   = 0
		local fitness_sum  = 0.0
		local cells_sum    = 0.0
		local lifetime_sum = 0.0
		local pills_sum    = 0.0
		local ghosts_sum   = 0.0
		local genome_done  = false

		-- Fix 6: max_stuck_s = longest time the agent stayed in the SAME GRID CELL
		-- without moving to an adjacent cell.  Tracked by watching actor._cell.x/y
		-- (not get_visited_count which also increments when revisiting old cells,
		-- giving inflated stuck times of 14 s instead of the real ~6 s).
		-- life_cell_x/y/tick reset at the start of each life (in pop.replace).
		-- ticks must be declared here (before pop.replace) so the closure captures
		-- it as an upvalue; it is reset to 0 just before the eval loop.
		local max_stuck_ticks  = 0
		local life_cell_x      = -1  -- cell.x at last position change
		local life_cell_y      = -1  -- cell.y at last position change
		local life_cell_tick   = 0   -- absolute tick of last position change
		local ticks            = 0   -- upvalue for pop.replace closure

		-- Override replace on the instance: re-inject same genome, no NEAT crossover.
		-- Called by Population:update() whenever the actor's _is_active becomes false.
		-- The injected genome has no species, so the normal add_to_history() would
		-- crash at _species_history_count[nil] + 1. This bypass avoids that entirely.
		-- _player_caught_callback resets ghost positions between lives, matching the
		-- normal multi-life training behaviour (ghost_state_reset_on_autoplayer_capture).
		-- Without this call ghosts stay near the kill site, inflating scores 27-72%.
		pop.replace = function(self_pop, i)
			local a = self_pop._population[i]
			life_count   = life_count   + 1
			fitness_sum  = fitness_sum  + (a._fitness or 0)
			-- Read per-life stats before reset() clears them.
			cells_sum    = cells_sum    + (a:get_visited_count() or 0)
			lifetime_sum = lifetime_sum + (a:get_lifetime()      or 0.0)
			pills_sum    = pills_sum    + (a._pills_caught        or 0)
			ghosts_sum   = ghosts_sum   + (a._ghosts_caught       or 0)
			-- Fix 6: measure stuck gap at end of life (last cell-move → death).
			do
				local gap = ticks - life_cell_tick
				if gap > max_stuck_ticks then max_stuck_ticks = gap end
			end
			genome_done = life_count >= eval_lives
			if self_pop._player_caught_callback then
				self_pop:_player_caught_callback()
			end
			-- Print ghost grid positions after callback for integration test.
			-- Output read by --verify-ghost-reset; only emitted for the first death.
			if _verify_ghost_reset and life_count == 1 then
				local ghosts = extinction.GhostPopulation:get_population()
				for gi, g in ipairs(ghosts) do
					io.write(string.format("[ghost_reset] ghost%d %d %d\n",
						gi, g._cell.x, g._cell.y))
				end
				io.flush()
			end
			a:reset({ann = ann})
			a._fitness          = 0
			a._life_count_done  = 0
			a._life_fitness_sum = 0.0
			-- Fix 6: reset per-life cell tracking for the new life that starts now.
			life_cell_x    = -1
			life_cell_y    = -1
			life_cell_tick = ticks
		end

		-- Inject genome for first life.
		actor:reset({ann = ann})
		actor._fitness          = 0
		actor._life_count_done  = 0
		actor._life_fitness_sum = 0.0
		-- Fix 6: initialise cell tracking for the first life.
		life_cell_x    = -1
		life_cell_y    = -1
		life_cell_tick = 0

		-- Safety: 50000 ticks per life maximum (much more than any real game needs).
		local max_ticks = eval_lives * 50000
		ticks = 0  -- reset the upvalue declared above (not a new local)
		while not genome_done and ticks < max_ticks do
			extinction.update(dt)
			ticks = ticks + 1
			-- Fix 6: track time in the same grid cell (not time without new cell).
			local cx = actor._cell.x
			local cy = actor._cell.y
			if cx ~= life_cell_x or cy ~= life_cell_y then
				local gap = ticks - life_cell_tick
				if gap > max_stuck_ticks then max_stuck_ticks = gap end
				life_cell_x    = cx
				life_cell_y    = cy
				life_cell_tick = ticks
			end
		end
		-- Fix 6: final gap from last cell-move to end of last life.
		do
			local gap = ticks - life_cell_tick
			if gap > max_stuck_ticks then max_stuck_ticks = gap end
		end

		local n = life_count > 0 and life_count or 1
		local avg_fitness = fitness_sum  / n
		eval_results[idx] = {
			eval_fitness     = avg_fitness,
			cells_per_life   = cells_sum    / n,
			avg_lifetime_s   = lifetime_sum / n,
			pills_per_life   = pills_sum    / n,
			ghosts_per_life  = ghosts_sum   / n,
			max_stuck_s      = max_stuck_ticks * dt,   -- Fix 3
			training_fitness = candidate.fitness or 0,
			genome           = candidate.genome,
		}

		io.write(string.format("[eval_top] %d/%d  train=%.4f  eval=%.4f\n",
			idx, #candidates, candidate.fitness or 0, avg_fitness))
		io.flush()
	end

	extinction.unload()

	-- ============================================================
	-- Pick best by eval fitness and export
	-- ============================================================
	table.sort(eval_results, function(a, b) return a.eval_fitness > b.eval_fitness end)
	local best = eval_results[1]

	print(string.format(
		"[eval_top] best  eval_fitness=%.6f"..
		"  cells_per_life=%.2f  avg_lifetime_s=%.3f"..
		"  pills_per_life=%.3f  ghosts_per_life=%.3f"..
		"  max_stuck_s=%.3f"..
		"  training_fitness=%.6f",
		best.eval_fitness,
		best.cells_per_life, best.avg_lifetime_s,
		best.pills_per_life, best.ghosts_per_life,
		best.max_stuck_s or 0,
		best.training_fitness))

	-- Build ANN for the best genome (needed for vectors).
	local best_ann    = ann_module.from_genome_data(best.genome)
	local best_genome = best_ann:get_genome()

	-- ---- JSON encoding (from tools/export_genome.lua) ----
	local function enc_number(v)
		if v ~= v then error("JSON: NaN") end
		if v == math.huge or v == -math.huge then error("JSON: Inf") end
		local s = string.format("%.17g", v)
		assert(tonumber(s) == v, "JSON: %.17g did not round-trip")
		return s
	end
	local function enc_string(v)
		return '"' .. v:gsub('[%c"\\]', function(c)
			local m = {['"']='\"',['\\']='\\\\',['\n']='\\n',['\r']='\\r',
			           ['\t']='\\t',['\b']='\\b',['\f']='\\f'}
			return m[c] or string.format('\\u%04x', c:byte())
		end) .. '"'
	end
	local function is_array(t)
		local n = 0
		for k in pairs(t) do if type(k) ~= "number" then return false end; n=n+1 end
		for j=1,n do if t[j]==nil then return false end end
		return true, n
	end
	local encode
	encode = function(v, indent)
		indent = indent or ""
		local ni = indent .. "  "
		local tv = type(v)
		if v == nil then return "null" end
		if tv == "boolean" then return tostring(v) end
		if tv == "number" then return enc_number(v) end
		if tv == "string" then return enc_string(v) end
		if tv ~= "table" then error("JSON: cannot encode "..tv) end
		local arr, n = is_array(v)
		if arr then
			if n==0 then return "[]" end
			local p={}; for j=1,n do p[j]=ni..encode(v[j],ni) end
			return "[\n"..table.concat(p,",\n").."\n"..indent.."]"
		end
		local keys={}; for k in pairs(v) do
			assert(type(k)=="string","JSON: object key must be string")
			keys[#keys+1]=k
		end
		table.sort(keys)
		if #keys==0 then return "{}" end
		local p={}
		for j,k in ipairs(keys) do p[j]=ni..enc_string(k)..": "..encode(v[k],ni) end
		return "{\n"..table.concat(p,",\n").."\n"..indent.."}"
	end

	-- ---- Input vectors (from tools/export_genome.lua) ----
	local n_inputs  = best_genome:get_n_inputs()
	local n_outputs = best_genome:get_n_outputs()
	local n_vectors = 50

	local function make_vectors(ni, nv)
		local vecs = {}
		local function push(label, vals) vecs[#vecs+1] = {label=label, inputs=vals} end
		local function filled(x) local t={} for _=1,ni do t[#t+1]=x end return t end
		push("zeros",    filled(0))
		push("ones",     filled(1))
		push("neg_ones", filled(-1))
		for j=1, math.min(ni,4) do
			local t=filled(0); t[j]=1; push("one_hot_"..j, t)
		end
		push("zeros_again", filled(0))
		push("ones_again",  filled(1))
		local seed=20261219
		local function next_rand()
			seed=(1103515245*seed+12345)%2147483648
			return (seed/2147483648)*2-1
		end
		while #vecs < nv do
			local t={}; for _=1,ni do t[#t+1]=next_rand() end
			push("lcg_"..#vecs, t)
		end
		return vecs
	end

	local vectors = make_vectors(n_inputs, n_vectors)

	-- Count links and collisions.
	local n_enabled, n_disabled, n_recurrent, n_y_col = 0, 0, 0, 0
	for _, lg in ipairs(best_genome._links) do
		if lg:is_enabled() then n_enabled=n_enabled+1 else n_disabled=n_disabled+1 end
		if lg:is_recurrent() then n_recurrent=n_recurrent+1 end
	end
	do
		local seen={}
		for _, ng in ipairs(best_genome._neurons) do
			local k=tostring(ng:get_x())..":"..tostring(ng:get_y())
			if seen[k] then n_y_col=n_y_col+1 end; seen[k]=true
		end
	end

	-- Neuron visit order.
	local neuron_order={}
	for _, layer in ipairs(best_ann._layers) do
		for _, neuron in ipairs(layer) do neuron_order[#neuron_order+1]=neuron:get_id() end
	end

	-- Forward pass through all vectors.
	for _, v in ipairs(vectors) do
		local outs = best_ann:get_outputs(v.inputs)
		local copy={}; for j=1,n_outputs do copy[j]=outs[j] end
		v.outputs = copy
		local state={}; local k=0
		for _, layer in ipairs(best_ann._layers) do
			for _, neuron in ipairs(layer) do
				k=k+1; state[k]=neuron:get_output()
			end
		end
		v.activations = state
	end

	-- Write output files.
	local function write_file(path, text)
		local f, fe = io.open(path, "w")
		if not f then error("cannot write "..path..": "..tostring(fe)) end
		f:write(text); f:close()
		return #text
	end

	-- Make sure outdir exists.
	os.execute('mkdir -p "' .. outdir .. '"')

	local meta = {
		source_population = pop_path,
		eval_fitness      = best.eval_fitness,
		training_fitness  = best.training_fitness,
		eval_lives        = eval_lives,
		top_n_evaluated   = #candidates,
		n_inputs          = n_inputs,
		n_outputs         = n_outputs,
		first_layer_size  = #best_ann._layers[1],
		last_layer_size   = #best_ann._layers[#best_ann._layers],
		n_layers          = #best_ann._layers,
		n_neurons         = best_genome:get_neuron_count(),
		n_links_enabled   = n_enabled,
		n_links_disabled  = n_disabled,
		n_links_recurrent = n_recurrent,
		n_y_collisions    = n_y_col,
		neuron_order      = neuron_order,
	}

	local gb = write_file(outdir.."/genome.json",  encode(best.genome).."\n")
	local vb = write_file(outdir.."/vectors.json",
		encode({meta=meta, vectors=vectors}).."\n")
	write_file(outdir.."/score.txt", string.format("%.6f", best.eval_fitness).."\n")

	print(string.format("[eval_top] wrote genome.json (%d bytes)  vectors.json (%d bytes)",
		gb, vb))
	print(string.format("[eval_top] inputs/outputs %d/%d  layers %d  neurons %d",
		n_inputs, n_outputs, #best_ann._layers, best_genome:get_neuron_count()))

end, debug and debug.traceback or tostring)

if not ok then
	io.stderr:write("[eval_top] error: " .. tostring(err) .. "\n")
	os.exit(1)
end
