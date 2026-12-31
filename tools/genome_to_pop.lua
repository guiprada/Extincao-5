-- tools/genome_to_pop.lua
--
-- Creates a minimal population.lua checkpoint from a genome.json file.
-- The result can be used with run_headless.lua --resume to bootstrap
-- skill training from an existing champion genome (e.g. the site champion)
-- rather than starting from a random population.
--
-- Usage (from project root):
--   luajit tools/genome_to_pop.lua <genome.json> <output_dir> [fitness]
--
-- Writes:   <output_dir>/population.lua
-- Exits 0 on success, 1 on error.

local genome_path = arg[1]
local output_dir  = arg[2]
local init_fitness = tonumber(arg[3]) or 0.0

if not genome_path or not output_dir then
    io.stderr:write(
        "usage: luajit tools/genome_to_pop.lua <genome.json> <output_dir> [fitness]\n")
    os.exit(2)
end

-- ── Minimal JSON decoder ────────────────────────────────────────────────────
-- Handles the subset produced by eval_top.lua's encode(): objects, arrays,
-- numbers (including 1e-05 style), strings with \-escapes, booleans, null.
local function json_decode(s)
    local pos = 1

    local function skip_ws()
        while pos <= #s and s:sub(pos, pos):match("[ \t\n\r]") do
            pos = pos + 1
        end
    end

    local function decode_val()
        skip_ws()
        local c = s:sub(pos, pos)

        if c == '"' then
            pos = pos + 1
            local t = {}
            while pos <= #s do
                local ch = s:sub(pos, pos)
                if ch == '"' then pos = pos + 1; break
                elseif ch == '\\' then
                    pos = pos + 1
                    local esc = s:sub(pos, pos)
                    local map = {['"']='"', ['\\']='\\', ['/']=  '/',
                                 ['n']='\n', ['r']='\r', ['t']='\t',
                                 ['b']='\b', ['f']='\f'}
                    if map[esc] then
                        t[#t+1] = map[esc]; pos = pos + 1
                    elseif esc == 'u' then
                        local hex = s:sub(pos+1, pos+4)
                        t[#t+1] = string.char(tonumber(hex, 16) % 256)
                        pos = pos + 5
                    else
                        t[#t+1] = esc; pos = pos + 1
                    end
                else
                    t[#t+1] = ch; pos = pos + 1
                end
            end
            return table.concat(t)

        elseif c == '{' then
            pos = pos + 1; skip_ws()
            local obj = {}
            if s:sub(pos, pos) == '}' then pos = pos + 1; return obj end
            while true do
                skip_ws()
                local key = decode_val()
                skip_ws()
                if s:sub(pos, pos) ~= ':' then
                    error("expected ':' at pos " .. pos)
                end
                pos = pos + 1
                local val = decode_val()
                obj[key] = val
                skip_ws()
                local sep = s:sub(pos, pos)
                if     sep == '}' then pos = pos + 1; break
                elseif sep == ',' then pos = pos + 1
                else error("expected '}' or ',' at pos " .. pos) end
            end
            return obj

        elseif c == '[' then
            pos = pos + 1; skip_ws()
            local arr = {}
            if s:sub(pos, pos) == ']' then pos = pos + 1; return arr end
            while true do
                arr[#arr+1] = decode_val()
                skip_ws()
                local sep = s:sub(pos, pos)
                if     sep == ']' then pos = pos + 1; break
                elseif sep == ',' then pos = pos + 1
                else error("expected ']' or ',' at pos " .. pos) end
            end
            return arr

        elseif s:sub(pos, pos+3) == 'true'  then pos = pos + 4; return true
        elseif s:sub(pos, pos+4) == 'false' then pos = pos + 5; return false
        elseif s:sub(pos, pos+3) == 'null'  then pos = pos + 4; return nil

        else
            -- Number (integer, float, scientific notation).
            local num = s:match("^-?[0-9]+%.?[0-9]*[eE]?[+-]?[0-9]*", pos)
            if num then pos = pos + #num; return tonumber(num) end
            error("unexpected character '" .. c .. "' at pos " .. pos)
        end
    end

    local ok, result = pcall(decode_val)
    if not ok then error("JSON decode error: " .. tostring(result)) end
    return result
end

-- ── Lua table serialiser ────────────────────────────────────────────────────
-- Writes the genome data as valid Lua source (not JSON) so loadfile() can read it.
local function serialize(v, indent)
    indent = indent or ""
    local ni = indent .. "  "
    if     v == nil     then return "nil"
    elseif type(v) == "boolean" then return tostring(v)
    elseif type(v) == "number"  then
        if v ~= v then return "(0/0)" end   -- NaN (should never appear)
        return string.format("%.17g", v)
    elseif type(v) == "string"  then return string.format("%q", v)
    elseif type(v) == "table"   then
        -- Detect sequential arrays.
        local n = 0
        local is_arr = true
        for k in pairs(v) do
            if type(k) ~= "number" or k ~= math.floor(k) or k < 1 then
                is_arr = false; break
            end
            if k > n then n = k end
        end
        if is_arr and n > 0 then
            -- Verify no holes.
            for j = 1, n do
                if v[j] == nil then is_arr = false; break end
            end
        end
        if is_arr and n > 0 then
            local parts = {}
            for j = 1, n do
                parts[j] = ni .. serialize(v[j], ni)
            end
            return "{\n" .. table.concat(parts, ",\n") .. "\n" .. indent .. "}"
        else
            local keys = {}
            for k in pairs(v) do keys[#keys+1] = k end
            table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
            if #keys == 0 then return "{}" end
            local parts = {}
            for _, k in ipairs(keys) do
                local ks
                if type(k) == "string" and k:match("^[%a_][%w_]*$") then
                    ks = k
                else
                    ks = "[" .. serialize(k) .. "]"
                end
                parts[#parts+1] = ni .. ks .. " = " .. serialize(v[k], ni)
            end
            return "{\n" .. table.concat(parts, ",\n") .. "\n" .. indent .. "}"
        end
    else
        return "nil"  -- skip non-serialisable types (functions, etc.)
    end
end

-- ── Reconstruct innovation manager from genome ──────────────────────────────
-- pop_io.restore requires innovation_manager to be present in the population.lua.
-- links[from_id][to_id] = id mirrors the NEAT mutation table.
-- neurons[x][y] = id registers each hidden neuron's split-link innovation so
-- future mutations recognise them (matches ann_neat.lua get_neuron_innovation_id).
local function build_innovation_manager(genome)
    local links_map   = {}
    local neurons_map = {}
    local max_id = 0

    for _, link in ipairs(genome.links or {}) do
        local from_id = link.input_neuron_id
        local to_id   = link.output_neuron_id
        local innov   = link.id
        if from_id and to_id and innov then
            links_map[from_id] = links_map[from_id] or {}
            links_map[from_id][to_id] = innov
            if innov > max_id then max_id = innov end
        end
    end
    for _, neuron in ipairs(genome.neurons or {}) do
        if neuron.id and neuron.id > max_id then max_id = neuron.id end
        if neuron.neuron_type == "hidden" and
           neuron.x ~= nil and neuron.y ~= nil then
            neurons_map[neuron.x] = neurons_map[neuron.x] or {}
            neurons_map[neuron.x][neuron.y] = neuron.id
        end
    end

    return { id_count = max_id + 1, links = links_map, neurons = neurons_map }
end

-- ── Main ────────────────────────────────────────────────────────────────────
local f, err = io.open(genome_path, "r")
if not f then
    io.stderr:write("[genome_to_pop] cannot open " .. genome_path .. ": " .. tostring(err) .. "\n")
    os.exit(1)
end
local json_str = f:read("*a")
f:close()

local ok2, genome_data = pcall(json_decode, json_str)
if not ok2 then
    io.stderr:write("[genome_to_pop] JSON decode failed: " .. tostring(genome_data) .. "\n")
    os.exit(1)
end
if type(genome_data) ~= "table" then
    io.stderr:write("[genome_to_pop] genome.json is not a JSON object\n")
    os.exit(1)
end

os.execute('mkdir -p "' .. output_dir .. '"')
local out_path = output_dir .. "/population.lua"
local out_f, out_err = io.open(out_path, "w")
if not out_f then
    io.stderr:write("[genome_to_pop] cannot write " .. out_path .. ": " .. tostring(out_err) .. "\n")
    os.exit(1)
end

local innov_state = build_innovation_manager(genome_data)

-- Build the history entry and species entry.  specie_id=1 must match species[1].id
-- so population_io.restore keeps the entry when speciating=true.  leader_genome and
-- history inside the species entry are required by restore's species-reconstruction path.
local history_entry = {
    fitness   = init_fitness,
    genome    = genome_data,
    specie_id = 1,
}
local species_table = {
    {
        id                  = 1,
        history_fitness_sum = init_fitness,
        history             = { history_entry },
        leader_genome       = genome_data,
    }
}

out_f:write("return {\n")
out_f:write("  innovation_manager  = " .. serialize(innov_state,    "  ") .. ",\n")
out_f:write("  species             = " .. serialize(species_table,   "  ") .. ",\n")
out_f:write("  specie_threshold    = 3,\n")
out_f:write("  history_fitness_sum = " .. string.format("%.6f", init_fitness) .. ",\n")
out_f:write("  active_size         = 1,\n")
out_f:write("  population_size     = 1,\n")
out_f:write("  count               = 0,\n")
out_f:write("  history             = " .. serialize({ history_entry }, "  ") .. "\n")
out_f:write("}\n")
out_f:close()

print(string.format("[genome_to_pop] wrote %s  (genome from %s, fitness=%.3f, neurons_map=%d)",
    out_path, genome_path, init_fitness,
    (function()
        local c = 0
        for _ in pairs(innov_state.neurons) do c = c + 1 end
        return c
    end)()))
