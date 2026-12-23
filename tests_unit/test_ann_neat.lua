-- Tests for qpd/ann_neat.lua
-- Covers the bugs found in the code review and the defensive invariants.
package.path = "../?.lua;" .. package.path

-- Mock love (only needed for gamestate error path)
love = { graphics = { getWidth = function() return 800 end,
                       getHeight = function() return 600 end } }
-- Mock gamestate.switch so ANN errors don't crash the test process
package.preload["qpd.gamestate"] = function()
	return { switch = function(name) error("gamestate.switch(\"" .. name .. "\") called") end,
	         register = function() end }
end

local runner  = require "runner"
local ANN     = require "qpd.ann_neat"

local t = runner.new("ann_neat")

-- ---- helpers ----

local function make_ann(n_in, n_out, fully_connected)
	return ANN:new_genome(
		n_in,  "identity", nil,
		n_out, "tanh",     nil,
		nil, fully_connected or true,
		"tanh", nil)
end

local function link_ids(g)
	local ids = {}
	for _, lk in ipairs(g._links) do ids[lk:get_id()] = true end
	return ids
end

-- ---- ANN construction ----

local ann = make_ann(3, 2, true)
t:ok(ann ~= nil, "new_genome: returns non-nil ANN")

local genome = ann:get_genome()
t:ok(genome ~= nil, "new_genome: genome accessible via get_genome()")

-- input + output neurons present
local n_neurons = #genome._neurons
t:ok(n_neurons >= 5, "new_genome: at least n_in + n_out neurons  (got " .. n_neurons .. ")")

-- layers: always at least input layer + output layer
t:ok(#genome._unique_layers >= 2, "new_genome: at least 2 unique layers")

-- unique_layers is sorted
for i = 2, #genome._unique_layers do
	t:ok(genome._unique_layers[i] > genome._unique_layers[i-1],
		"new_genome: unique_layers sorted at index " .. i)
end

-- ---- get_outputs ----

local outputs = ann:get_outputs({ 0.1, 0.5, 0.9 })
t:eq(#outputs, 2, "get_outputs: correct output count")
for i = 1, #outputs do
	t:ok(type(outputs[i]) == "number", "get_outputs: output[" .. i .. "] is a number")
end

-- ---- add_link: forward links must connect distinct neurons ----
-- Before the fix, selected_output_neuron was set from input_neuron_index on the
-- forward branch, so every new non-recurrent link had the same input and output.

local ann2    = make_ann(3, 2, true)
local genome2 = ann2:get_genome()
for _ = 1, 4 do genome2:add_neuron() end   -- create legal forward pairs
local before2 = link_ids(genome2)
for _ = 1, 30 do genome2:add_link(0) end   -- chance_loopback = 0

local new2 = {}
for _, lk in ipairs(genome2._links) do
	if not before2[lk:get_id()] then new2[#new2+1] = lk end
end

t:ok(#new2 > 0,
	"add_link(forward): at least one new link added after 30 calls  (got " .. #new2 .. ")")

local self_loops2 = 0
for _, lk in ipairs(new2) do
	if lk:get_input_neuron():get_id() == lk:get_output_neuron():get_id() then
		self_loops2 = self_loops2 + 1
	end
end
t:eq(self_loops2, 0,
	"add_link(forward): none of the new links are self-loops  (got " .. self_loops2 .. ")")

-- ---- add_link: loopback creates self-links ----
-- Before the fix, the loopback branch passed :get_id() numbers as neuron objects
-- to get_link_innovation_id() — it crashed or returned nil, so no link was added.

local ann3    = make_ann(2, 2, true)
local genome3 = ann3:get_genome()
for _ = 1, 3 do genome3:add_neuron() end   -- create loopback candidates
local before3 = link_ids(genome3)
for _ = 1, 20 do genome3:add_link(1) end   -- chance_loopback = 1

local loopbacks3 = 0
for _, lk in ipairs(genome3._links) do
	if not before3[lk:get_id()] then
		if lk:get_input_neuron():get_id() == lk:get_output_neuron():get_id() then
			loopbacks3 = loopbacks3 + 1
		end
	end
end
t:ok(loopbacks3 > 0,
	"add_link(loopback): at least one new self-link after 20 calls  (got " .. loopbacks3 .. ")")

-- ---- add_neuron: neuron count strictly increases ----
-- Use a fully-connected 2-in/1-out genome: every link qualifies (enabled,
-- non-recurrent, non-bias input), so add_neuron MUST succeed on every call.
-- A non-decreasing assertion passes even if add_neuron does nothing at all;
-- assert strict increase so a no-op implementation goes red.

local ann4    = make_ann(2, 1, true)
local genome4 = ann4:get_genome()
local neurons_before = #genome4._neurons

for _ = 1, 5 do genome4:add_neuron() end

t:ok(#genome4._neurons > neurons_before,
	string.format("add_neuron: neuron count strictly increased (before=%d after=%d)",
		neurons_before, #genome4._neurons))

-- add_neuron must also work from a minimal 1-link genome (the small-genome
-- branch with n_links=1 previously computed random(1,0) -- an inverted range).
local ann4b    = make_ann(1, 1, true)  -- 1 input, 1 output, fully connected = 1 link
local genome4b = ann4b:get_genome()
local neurons_before_b = #genome4b._neurons
genome4b:add_neuron()
t:ok(#genome4b._neurons > neurons_before_b,
	string.format("add_neuron: succeeds on 1-link genome (before=%d after=%d)",
		neurons_before_b, #genome4b._neurons))

-- ---- layer sort stability: # unchanged after sort ----
-- Defensive invariant from the observed LuaJIT sort corruption bug.

local ann5    = make_ann(4, 3, true)
local genome5 = ann5:get_genome()
-- Grow the network a bit so layers have more neurons to sort
for _ = 1, 8 do genome5:add_neuron() end
local ann5_built = ANN:new(genome5)
local genome5b   = ann5_built:get_genome()

-- Re-compile the genome and check that all layer lengths are consistent
-- with the neuron count (i.e. no neurons lost during sort)
local total_in_layers = 0
local g5_layers = ann5_built._layers
for i = 1, #g5_layers do
	total_in_layers = total_in_layers + #g5_layers[i]
end
t:eq(total_in_layers, #genome5b._neurons,
	"layer sort: total neurons in _layers equals genome neuron count")

-- ---- link enable/disable ----
-- _Link_Gene:set_enabled was written `self._enabled = value or true`, and in
-- Lua `false or true` is true -- so the setter could only ever ENABLE. Two
-- callers depend on it: add_neuron (disables the link it splits) and
-- _Genome.from_data (restores a saved disabled link). Both silently no-opped.

local ann_en    = make_ann(2, 1, true)
local genome_en = ann_en:get_genome()
local link_en   = genome_en._links[1]

t:ok(link_en:is_enabled(), "set_enabled: a fresh link gene starts enabled")

link_en:set_enabled(false)
t:eq(link_en:is_enabled(), false, "set_enabled(false) actually disables the link")

link_en:set_enabled(true)
t:eq(link_en:is_enabled(), true, "set_enabled(true) re-enables the link")

-- The `or true` was presumably meant as "default to enabled when called bare".
-- Keep that behaviour so the fix cannot regress a caller relying on it.
link_en:set_enabled(false)
link_en:set_enabled()
t:eq(link_en:is_enabled(), true, "set_enabled() with no argument defaults to enabled")

-- add_neuron splits a link and must disable the original, or the genome keeps
-- the direct path AND the new two-hop path (not NEAT).
local ann_split    = make_ann(2, 1, true)
local genome_split = ann_split:get_genome()
local before_links = #genome_split._links
genome_split:add_neuron()
local disabled_after = 0
for _, lg in ipairs(genome_split._links) do
	if not lg:is_enabled() then disabled_after = disabled_after + 1 end
end
t:ok(#genome_split._links > before_links, "add_neuron: adds links")
t:ok(disabled_after >= 1, "add_neuron: disables the link it split  (got " .. disabled_after .. " disabled)")

-- A saved genome must round-trip: a disabled link stays disabled on load, and
-- the forward pass must not carry its weight.
local round_trip_data = {
	hidden_layers_activation_function_name = "tanh",
	neurons = {
		{ id = 1, neuron_type = "input",  x = 0, y = 0, activation_function_name = "identity", activation_response = 1 },
		{ id = 2, neuron_type = "output", x = 1, y = 0, activation_function_name = "identity", activation_response = 1 },
	},
	links = {
		{ id = 99, input_neuron_id = 1, output_neuron_id = 2, weight = 2.0, enabled = false },
	},
}
local ann_rt = ANN.from_genome_data(round_trip_data)
t:eq(ann_rt:get_genome()._links[1]:is_enabled(), false,
	"from_data: a disabled link stays disabled")
t:eq(ann_rt:get_outputs({3.0})[1], 0,
	"from_data: the forward pass ignores a disabled link  (6 means it was resurrected)")

-- ---- add_neuron gate: split-count invariant across 50 seeds ----
-- Each add_neuron call must disable exactly one link and add exactly one hidden
-- neuron. We call it 20 times on 50 independent genomes and count failures.

math.randomseed(20261223)
local bad_hidden   = 0
local bad_disabled = 0
for _ = 1, 50 do
	local g = make_ann(2, 1, true):get_genome()
	for _ = 1, 20 do g:add_neuron() end
	local hidden, disabled = 0, 0
	for _, ng in ipairs(g._neurons) do
		if ng:get_neuron_type() == "hidden" then hidden = hidden + 1 end
	end
	for _, lg in ipairs(g._links) do
		if not lg:is_enabled() then disabled = disabled + 1 end
	end
	if hidden   ~= 20 then bad_hidden   = bad_hidden   + 1 end
	if disabled ~= 20 then bad_disabled = bad_disabled + 1 end
end
t:eq(bad_hidden,   0, "add_neuron gate: all 50 genomes have exactly 20 hidden neurons  (bad=" .. bad_hidden .. ")")
t:eq(bad_disabled, 0, "add_neuron gate: all 50 genomes have exactly 20 disabled links  (bad=" .. bad_disabled .. ")")

return t:summary()
