-- tools/export_genome.lua
--
-- Exports one genome from a population checkpoint as JSON, together with a
-- sequence of golden input/output vectors produced by THIS Lua network.
--
-- The vectors are the contract: a JS port is correct when, replaying the same
-- sequence from a fresh network, it reproduces every output within epsilon.
--
-- Usage (from the project root):
--   luajit tools/export_genome.lua <population.lua> <outdir> [n_vectors]
--
-- Writes <outdir>/genome.json and <outdir>/vectors.json
--
-- The vectors are an ORDERED SEQUENCE, not a set: a genome with recurrent
-- links is stateful, so feeding the same input twice may give different
-- outputs. Replaying in order from a fresh network is what pins that down.

package.path = "./?.lua;" .. package.path

-- love is only reached on ANN's gamestate error paths; stub what they touch.
love = { graphics = { getWidth = function() return 800 end,
                      getHeight = function() return 600 end } }
package.preload["qpd.gamestate"] = function()
	return { switch = function(name) error('gamestate.switch("' .. name .. '") called') end,
	         register = function() end }
end

local ANN = require "qpd.ann_neat"

-- ============================================================
-- JSON encoding
-- ============================================================
-- Keys are written SORTED so the output is byte-reproducible across runs.
-- Numbers are written with %.17g and the result is PARSED BACK AND COMPARED:
-- a format that cannot round-trip a double would make an epsilon comparison
-- meaningless, so it fails loudly here instead.

local function enc_number(v)
	if v ~= v then error("JSON: NaN cannot be encoded") end
	if v == math.huge or v == -math.huge then error("JSON: infinity cannot be encoded") end
	local s = string.format("%.17g", v)
	local back = tonumber(s)
	if back ~= v then
		error(string.format("JSON: %%.17g did not round-trip (%s -> %s -> %s)",
			tostring(v), s, tostring(back)))
	end
	return s
end

local function enc_string(v)
	local out = v:gsub('[%c"\\]', function(c)
		local map = {['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n',
		             ['\r'] = '\\r', ['\t'] = '\\t', ['\b'] = '\\b', ['\f'] = '\\f'}
		return map[c] or string.format('\\u%04x', c:byte())
	end)
	return '"' .. out .. '"'
end

local function is_array(t)
	local n = 0
	for k in pairs(t) do
		if type(k) ~= "number" then return false end
		n = n + 1
	end
	for i = 1, n do
		if t[i] == nil then return false end
	end
	return true, n
end

local encode
function encode(v, indent)
	indent = indent or ""
	local nindent = indent .. "  "
	local tv = type(v)

	if v == nil then return "null" end
	if tv == "boolean" then return tostring(v) end
	if tv == "number" then return enc_number(v) end
	if tv == "string" then return enc_string(v) end
	if tv ~= "table" then error("JSON: cannot encode a " .. tv) end

	local arr, n = is_array(v)
	if arr then
		if n == 0 then return "[]" end
		local parts = {}
		for i = 1, n do parts[i] = nindent .. encode(v[i], nindent) end
		return "[\n" .. table.concat(parts, ",\n") .. "\n" .. indent .. "]"
	end

	local keys = {}
	for k in pairs(v) do
		if type(k) ~= "string" then error("JSON: object key must be a string, got " .. type(k)) end
		keys[#keys + 1] = k
	end
	table.sort(keys)
	if #keys == 0 then return "{}" end
	local parts = {}
	for i, k in ipairs(keys) do
		parts[i] = nindent .. enc_string(k) .. ": " .. encode(v[k], nindent)
	end
	return "{\n" .. table.concat(parts, ",\n") .. "\n" .. indent .. "}"
end

-- ============================================================
-- input vectors
-- ============================================================
-- Deterministic by construction. The explicit values are written into
-- vectors.json, so the JS side never has to reproduce this generator --
-- it reads the inputs and checks only the outputs.

local function make_vectors(n_inputs, n_vectors)
	local vectors = {}

	local function push(label, values)
		vectors[#vectors + 1] = { label = label, inputs = values }
	end

	local function filled(x)
		local t = {}
		for i = 1, n_inputs do t[i] = x end
		return t
	end

	-- edge cases first: these are where an activation function or a missing
	-- bias term shows up most clearly.
	push("zeros", filled(0))
	push("ones", filled(1))
	push("neg_ones", filled(-1))

	-- one-hot vectors isolate a single input path through the network
	for i = 1, math.min(n_inputs, 4) do
		local t = filled(0)
		t[i] = 1
		push("one_hot_" .. i, t)
	end

	-- repeat an earlier vector: with recurrent links the output MUST differ
	-- from the first time it was fed, which is how statefulness is pinned.
	push("zeros_again", filled(0))
	push("ones_again", filled(1))

	-- a deterministic LCG fills the rest with spread-out values
	local seed = 20261219
	local function next_rand()
		seed = (1103515245 * seed + 12345) % 2147483648
		return (seed / 2147483648) * 2 - 1   -- [-1, 1)
	end
	while #vectors < n_vectors do
		local t = {}
		for i = 1, n_inputs do t[i] = next_rand() end
		push("lcg_" .. (#vectors + 1), t)
	end

	return vectors
end

-- ============================================================
-- main
-- ============================================================

local pop_path  = arg[1]
local outdir    = arg[2]
local n_vectors = tonumber(arg[3]) or 24

if not pop_path or not outdir then
	io.stderr:write("usage: luajit tools/export_genome.lua <population.lua> <outdir> [n_vectors]\n")
	os.exit(2)
end

local chunk, err = loadfile(pop_path)
if not chunk then
	io.stderr:write("ERROR: cannot load population: " .. tostring(err) .. "\n")
	os.exit(1)
end
local pop = chunk()
if type(pop) ~= "table" or type(pop.history) ~= "table" or #pop.history == 0 then
	io.stderr:write("ERROR: " .. pop_path .. " has no non-empty history table\n")
	os.exit(1)
end

-- champion = highest fitness in the saved history
local best, best_i = nil, nil
for i, entry in ipairs(pop.history) do
	if entry.genome and (not best or entry.fitness > best.fitness) then
		best, best_i = entry, i
	end
end
if not best then
	io.stderr:write("ERROR: no history entry carries a genome\n")
	os.exit(1)
end

local genome_data = best.genome
local ann = ANN.from_genome_data(genome_data)
local genome = ann:get_genome()

local n_inputs  = genome:get_n_inputs()
local n_outputs = genome:get_n_outputs()

-- Count what the forward pass will actually see, so a mismatch between the
-- genome's declared inputs and its first layer cannot pass unnoticed.
local first_layer_size = #ann._layers[1]
local last_layer_size  = #ann._layers[#ann._layers]

local n_recurrent, n_enabled, n_disabled = 0, 0, 0
for _, lg in ipairs(genome._links) do
	if lg:is_enabled() then n_enabled = n_enabled + 1 else n_disabled = n_disabled + 1 end
	if lg:is_recurrent() then n_recurrent = n_recurrent + 1 end
end

-- y-collision check: Lua's table.sort is NOT stable and JS's IS, so two
-- neurons sharing (x, y) could be ordered differently by the two ports.
local n_y_collisions = 0
do
	local seen = {}
	for _, ng in ipairs(genome._neurons) do
		local key = tostring(ng:get_x()) .. ":" .. tostring(ng:get_y())
		if seen[key] then n_y_collisions = n_y_collisions + 1 end
		seen[key] = true
	end
end

local vectors = make_vectors(n_inputs, n_vectors)

-- The order every neuron's activation is recorded in: layer by layer, and
-- within a layer by y -- the same order the forward pass visits them.
local neuron_order = {}
for _, layer in ipairs(ann._layers) do
	for _, neuron in ipairs(layer) do
		neuron_order[#neuron_order + 1] = neuron:get_id()
	end
end

-- Replay the sequence through ONE network instance, in order.
--
-- ⛔ `outputs` alone is a WEAK contract. An output neuron whose activation is
-- binary_step quantizes to exactly 0 or 1, so every numerical difference
-- upstream of it -- a wrong tanh, a wrong weight, a wrong summation order --
-- produces byte-identical outputs and the comparison passes while measuring
-- nothing. (Measured: b1_lifetime's 32 vectors yield only 0 and 1.)
-- So every neuron's activation is recorded, which is sensitive to any
-- numerical difference anywhere in the network.
for _, v in ipairs(vectors) do
	local outputs = ann:get_outputs(v.inputs)
	local copy = {}
	for i = 1, n_outputs do copy[i] = outputs[i] end
	v.outputs = copy

	local state = {}
	local k = 0
	for _, layer in ipairs(ann._layers) do
		for _, neuron in ipairs(layer) do
			k = k + 1
			state[k] = neuron:get_output()
		end
	end
	v.activations = state
end

local function write(path, text)
	local f, e = io.open(path, "w")
	if not f then error("cannot write " .. path .. ": " .. tostring(e)) end
	f:write(text)
	f:close()
	return #text
end

local meta = {
	source_population = pop_path,
	history_index     = best_i,
	fitness           = best.fitness,
	n_inputs          = n_inputs,
	n_outputs         = n_outputs,
	first_layer_size  = first_layer_size,
	last_layer_size   = last_layer_size,
	n_layers          = #ann._layers,
	n_neurons         = genome:get_neuron_count(),
	n_links_enabled   = n_enabled,
	n_links_disabled  = n_disabled,
	n_links_recurrent = n_recurrent,
	n_y_collisions    = n_y_collisions,
	neuron_order      = neuron_order,
}

local g_bytes = write(outdir .. "/genome.json", encode(genome_data) .. "\n")
local v_bytes = write(outdir .. "/vectors.json",
	encode({ meta = meta, vectors = vectors }) .. "\n")

print(string.format("  genome.json   %6d bytes", g_bytes))
print(string.format("  vectors.json  %6d bytes  (%d vectors)", v_bytes, #vectors))
print("")
print(string.format("  fitness            %.6f  (history entry %d)", best.fitness, best_i))
print(string.format("  inputs/outputs     %d / %d   (layer 1 has %d, last layer has %d)",
	n_inputs, n_outputs, first_layer_size, last_layer_size))
print(string.format("  layers             %d", #ann._layers))
print(string.format("  neurons            %d", genome:get_neuron_count()))
print(string.format("  links              %d enabled, %d disabled, %d recurrent",
	n_enabled, n_disabled, n_recurrent))
print(string.format("  y-collisions       %d%s", n_y_collisions,
	n_y_collisions > 0 and "   <-- SORT ORDER IS AMBIGUOUS, see note in tool" or "   (sort order unambiguous)"))
