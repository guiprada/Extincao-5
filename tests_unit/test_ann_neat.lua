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

-- ---- add_link: no self-loops on non-loopback calls ----
-- ⛔ The previous version of this check filtered to `not link:is_recurrent()`.
-- A self-loop has input == output, so is_link_recurrent() returns TRUE for it, and
-- every self-loop was therefore excluded from the count -- it counted self-loops only
-- among links that cannot be self-loops.  MEASURED 2026-12-23: it reported 0 and
-- PASSED against code where 133 of 133 created links were self-loops.
-- It also needs hidden neurons.  On a fully-connected 3-in/2-out genome nearly every
-- legal forward pair already exists, so add_link has almost nothing it may add and a
-- "genome grew" assertion passes without exercising the selection at all.

local function link_ids(g)
	local s = {}
	for i = 1, #g._links do s[g._links[i]:get_id()] = g._links[i] end
	return s
end

local ann2    = make_ann(3, 2, true)
local genome2 = ann2:get_genome()
for _ = 1, 4 do genome2:add_neuron() end   -- make room: hidden neurons create legal pairs

local before2 = link_ids(genome2)
for _ = 1, 30 do
	genome2:add_link(0)  -- chance_loopback = 0, so no loopbacks requested
end

local created2, self_loops = 0, 0
for id, link in pairs(link_ids(genome2)) do
	if not before2[id] then
		created2 = created2 + 1
		if link:get_input_neuron():get_id() == link:get_output_neuron():get_id() then
			self_loops = self_loops + 1
		end
	end
end

t:ok(created2 > 0,
	"add_link: a non-loopback call actually creates links  (created=" .. created2 .. ")")
t:eq(self_loops, 0,
	"add_link: NO created link is a self-loop  (created=" .. created2
	.. " self_loops=" .. self_loops .. ")")

-- ---- add_link loopback: actually creates a loopback ----
-- ⛔ The previous check only asserted "does not crash".  It passed because the branch
-- was UNREACHABLE: the condition required is_loopback() to be TRUE before it would make
-- a loopback, so the body -- including the :get_id() crash it was written to catch --
-- never ran.  MEASURED 2026-12-22: 0 links added in 200 seeds.  "Does not crash" is
-- green for a feature that does nothing at all.

local ann3    = make_ann(2, 2, true)
local genome3 = ann3:get_genome()
for _ = 1, 3 do genome3:add_neuron() end   -- a loopback needs a non-input, non-bias neuron
local before3 = link_ids(genome3)

local ok, err = pcall(function()
	for _ = 1, 20 do
		genome3:add_link(1)  -- chance_loopback = 1, always request loopback
	end
end)
t:ok(ok, "add_link loopback: does not crash  " .. (ok and "" or ("error: " .. tostring(err))))

local loops3 = 0
for id, link in pairs(link_ids(genome3)) do
	if not before3[id] and link:get_input_neuron():get_id() == link:get_output_neuron():get_id() then
		loops3 = loops3 + 1
	end
end
t:ok(loops3 > 0,
	"add_link loopback: at least one real loopback was created  (got " .. loops3 .. ")")

-- ---- add_neuron: neuron count strictly increases ----
-- Use a fully-connected 2-in/1-out genome: every link qualifies (enabled,
-- non-recurrent, non-bias input), so add_neuron MUST succeed on every call.
--
-- Assert the EXACT count, not merely an increase.  "> before" is satisfied by
-- any growth at all, so it cannot tell 5 successful calls from 4 successes and
-- one silent no-op -- and since the first call on a fresh genome can never
-- miss, that assertion could never fail.  It was green through a real defect:
-- once set_enabled(false) started working, 5 calls produced only 4 neurons in
-- 77 of 3000 seeds, and "> before" reported PASS for every one of them.

local ann4    = make_ann(2, 1, true)
local genome4 = ann4:get_genome()
local neurons_before = #genome4._neurons

for _ = 1, 5 do genome4:add_neuron() end

t:ok(#genome4._neurons - neurons_before == 5,
	string.format("add_neuron: 5 calls added exactly 5 neurons (before=%d after=%d, added=%d)",
		neurons_before, #genome4._neurons, #genome4._neurons - neurons_before))

-- add_neuron must also work from a minimal 1-link genome (the small-genome
-- branch with n_links=1 previously computed random(1,0) -- an inverted range).
local ann4b    = make_ann(1, 1, true)  -- 1 input, 1 output, fully connected = 1 link
local genome4b = ann4b:get_genome()
local neurons_before_b = #genome4b._neurons
genome4b:add_neuron()
t:ok(#genome4b._neurons - neurons_before_b == 1,
	string.format("add_neuron: 1 call added exactly 1 neuron on a 1-link genome (before=%d after=%d)",
		neurons_before_b, #genome4b._neurons))

-- ⛔ The two checks above cannot reliably go RED.  On a fully-connected 2-in/1-out
-- genome every call has a splittable link, so they pass at many seeds even against the
-- defective add_neuron -- the qpd session found the 5-call check passing at seed 12345.
-- This is the real gate: 50 genomes x 20 calls must each yield exactly 20 hidden neurons
-- AND 20 disabled links.  MEASURED: red on every one of 200 seeds against the pre-fix
-- add_neuron; green for seeds 1-1000 against the fix.  Design credit: the qpd session.
math.randomseed(20261223)   -- qpd/random.lua seeds from os.time(); pin it so this is reproducible

local function count_hidden(g)
	local n = 0
	for i = 1, #g._neurons do
		if g._neurons[i]:get_neuron_type() == "hidden" then n = n + 1 end
	end
	return n
end

local function count_disabled(g)
	local n = 0
	for i = 1, #g._links do
		if not g._links[i]:is_enabled() then n = n + 1 end
	end
	return n
end

local short = 0
for _ = 1, 50 do
	local g = make_ann(2, 1, true):get_genome()
	for _ = 1, 20 do g:add_neuron() end
	if count_hidden(g) ~= 20 or count_disabled(g) ~= 20 then short = short + 1 end
end
t:eq(short, 0,
	"add_neuron: 50 genomes x 20 calls each get exactly 20 splits  (genomes short = " .. short .. ")")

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

return t:summary()
