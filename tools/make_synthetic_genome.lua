-- tools/make_synthetic_genome.lua
--
-- Writes a hand-built genome in population.lua's shape, so the ordinary
-- exporter (tools/export_genome.lua) can turn it into a fixture.
--
-- WHY a synthetic genome: the champions harvested from runs/ leave four paths
-- untested, measured and written up in web/extinction/SENSITIVITY.md --
--
--   1. no champion has a RECURRENT link      (the stateful path)
--   2. no champion has a DISABLED link       (the skip branch in buildNetwork)
--   3. four of eight activation functions appear in no champion
--   4. the JS `if (input)` truthiness trap is invisible when input neurons
--      have no incoming links, which in a champion they never do
--
-- This genome is shaped to exercise every one of them. It is not a plausible
-- product of evolution and is not meant to be -- it is a test vector.
--
-- Usage:  luajit tools/make_synthetic_genome.lua <outfile.lua>

local out_path = arg[1]
if not out_path then
	io.stderr:write("usage: luajit tools/make_synthetic_genome.lua <outfile.lua>\n")
	os.exit(2)
end

-- Layer membership is the x coordinate; order within a layer is y.
-- Recurrence is DERIVED from coordinates by _Neuron_Gene:is_link_recurrent
-- (source x > target x), not declared -- so a backwards link is made by
-- pointing from a higher x to a lower one.
local neurons = {
	-- inputs (x = 0)
	{ id =  1, neuron_type = "input",  x = 0,   y = 0, activation_function_name = "identity",    activation_response = 1.0 },
	{ id =  2, neuron_type = "input",  x = 0,   y = 1, activation_function_name = "identity",    activation_response = 1.0 },
	{ id =  3, neuron_type = "input",  x = 0,   y = 2, activation_function_name = "identity",    activation_response = 1.0 },

	-- hidden (x = 0.5) -- covers tanh, sigmoid (the one needing parameters), relu, softplus
	{ id = 10, neuron_type = "hidden", x = 0.5, y = 0, activation_function_name = "tanh",        activation_response = 1.0 },
	{ id = 11, neuron_type = "hidden", x = 0.5, y = 1, activation_function_name = "sigmoid",     activation_response = 0.77,
	  activation_function_parameters = { sigmoid = 1.5 } },
	{ id = 12, neuron_type = "hidden", x = 0.5, y = 2, activation_function_name = "relu",        activation_response = 1.0 },
	{ id = 13, neuron_type = "hidden", x = 0.5, y = 3, activation_function_name = "softplus",    activation_response = 1.0 },

	-- outputs (x = 1) -- covers silu, tanh_lua, binary_step (uses the response
	-- as a threshold), and a continuous tanh so deviations are not quantized away
	{ id = 20, neuron_type = "output", x = 1,   y = 0, activation_function_name = "silu",        activation_response = 1.0 },
	{ id = 21, neuron_type = "output", x = 1,   y = 1, activation_function_name = "tanh_lua",    activation_response = 1.0 },
	{ id = 22, neuron_type = "output", x = 1,   y = 2, activation_function_name = "binary_step", activation_response = 0.3 },
	{ id = 23, neuron_type = "output", x = 1,   y = 3, activation_function_name = "tanh",        activation_response = 1.0 },
}

local links = {
	{ id = 101, input_neuron_id =  1, output_neuron_id = 10, weight =  0.7,  enabled = true },
	{ id = 102, input_neuron_id =  2, output_neuron_id = 10, weight = -1.3,  enabled = true },
	{ id = 103, input_neuron_id =  2, output_neuron_id = 11, weight =  0.45, enabled = true },
	{ id = 104, input_neuron_id =  3, output_neuron_id = 12, weight =  1.1,  enabled = true },
	{ id = 105, input_neuron_id =  3, output_neuron_id = 13, weight = -0.6,  enabled = true },
	{ id = 106, input_neuron_id = 10, output_neuron_id = 20, weight =  0.9,  enabled = true },
	{ id = 107, input_neuron_id = 11, output_neuron_id = 20, weight = -0.4,  enabled = true },
	{ id = 108, input_neuron_id = 12, output_neuron_id = 21, weight =  1.2,  enabled = true },
	{ id = 109, input_neuron_id = 13, output_neuron_id = 22, weight =  0.8,  enabled = true },
	{ id = 110, input_neuron_id = 10, output_neuron_id = 23, weight = -1.05, enabled = true },
	{ id = 111, input_neuron_id = 11, output_neuron_id = 23, weight =  0.33, enabled = true },

	-- GAP 2: a disabled link. buildNetwork must skip it; if it were honoured,
	-- neuron 12 would receive a large extra term and everything downstream
	-- would shift.
	{ id = 112, input_neuron_id =  2, output_neuron_id = 12, weight =  2.2,  enabled = false },

	-- GAP 1: recurrent into a HIDDEN neuron (x 1 -> 0.5). This one changes the
	-- correct result: it makes the network stateful, so the repeated vectors
	-- ("zeros_again", "ones_again") must differ from their first occurrence.
	{ id = 113, input_neuron_id = 23, output_neuron_id = 10, weight =  0.25, enabled = true },

	-- GAP 4: recurrent into an INPUT neuron (x 1 -> 0). In correct Lua this
	-- link has NO effect, because _Neuron:update(input) assigns the input and
	-- ignores incoming links entirely. That is precisely what makes it a trap
	-- detector: a JS port writing `if (input)` sends input 0 down the
	-- summation branch instead, picks this link up, and diverges.
	{ id = 114, input_neuron_id = 23, output_neuron_id =  1, weight =  0.85, enabled = true },
}

-- ---- emit, in population.lua's shape ----

local function fmt(v)
	if type(v) == "number" then
		local s = string.format("%.17g", v)
		assert(tonumber(s) == v, "number did not round-trip: " .. tostring(v))
		return s
	elseif type(v) == "string" then
		return string.format("%q", v)
	elseif type(v) == "boolean" then
		return tostring(v)
	end
	error("cannot emit a " .. type(v))
end

local parts = {}
local function w(s) parts[#parts + 1] = s end

w("-- GENERATED by tools/make_synthetic_genome.lua -- do not edit by hand.\n")
w("-- A hand-built genome in population.lua's shape, covering paths no\n")
w("-- harvested champion reaches. See web/extinction/SENSITIVITY.md.\n")
w("return {\n  count = 0,\n  history = {\n    {\n      fitness = 0,\n      genome = {\n")
w('        hidden_layers_activation_function_name = "tanh",\n')

w("        neurons = {\n")
for _, n in ipairs(neurons) do
	w("          {")
	w(" id = " .. fmt(n.id))
	w(", neuron_type = " .. fmt(n.neuron_type))
	w(", x = " .. fmt(n.x))
	w(", y = " .. fmt(n.y))
	w(", activation_function_name = " .. fmt(n.activation_function_name))
	w(", activation_response = " .. fmt(n.activation_response))
	if n.activation_function_parameters then
		w(", activation_function_parameters = { sigmoid = " ..
			fmt(n.activation_function_parameters.sigmoid) .. " }")
	end
	w(", recurrent = false, loopback = false },\n")
end
w("        },\n")

w("        links = {\n")
for _, l in ipairs(links) do
	w("          { id = " .. fmt(l.id))
	w(", input_neuron_id = " .. fmt(l.input_neuron_id))
	w(", output_neuron_id = " .. fmt(l.output_neuron_id))
	w(", weight = " .. fmt(l.weight))
	w(", enabled = " .. fmt(l.enabled))
	w(" },\n")
end
w("        },\n")

w("      },\n    },\n  },\n}\n")

local f = assert(io.open(out_path, "w"))
f:write(table.concat(parts))
f:close()

print(string.format("  wrote %s  (%d neurons, %d links: %d enabled, %d disabled)",
	out_path, #neurons, #links,
	(function() local c = 0 for _, l in ipairs(links) do if l.enabled then c = c + 1 end end return c end)(),
	(function() local c = 0 for _, l in ipairs(links) do if not l.enabled then c = c + 1 end end return c end)()))
