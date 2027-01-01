-- tools/merge_pops.lua
--
-- Merges the top genome from each input population.lua into a single
-- population.lua suitable for --resume in run_headless.lua.
--
-- Usage (from project root):
--   luajit tools/merge_pops.lua <pop1.lua> [pop2.lua ...] <outdir>
--
-- The LAST argument is the output directory; all earlier arguments are input
-- population.lua paths (non-existent or unreadable paths are silently skipped).
-- Exits 0 on success (at least 1 genome merged), 1 if no valid genomes found.

if #arg < 2 then
    io.stderr:write("usage: luajit tools/merge_pops.lua <pop1.lua> [pop2.lua ...] <outdir>\n")
    os.exit(2)
end

local out_dir   = arg[#arg]
local pop_paths = {}
for i = 1, #arg - 1 do pop_paths[#pop_paths + 1] = arg[i] end

-- ── Lua serialiser (same dialect as genome_to_pop.lua) ─────────────────────
local function serialize(v, indent)
    indent = indent or ""
    local ni = indent .. "  "
    if     v == nil             then return "nil"
    elseif type(v) == "boolean" then return tostring(v)
    elseif type(v) == "number"  then
        if v ~= v then return "(0/0)" end
        return string.format("%.17g", v)
    elseif type(v) == "string"  then return string.format("%q", v)
    elseif type(v) == "table"   then
        local n, is_arr = 0, true
        for k in pairs(v) do
            if type(k) ~= "number" or k ~= math.floor(k) or k < 1 then
                is_arr = false; break
            end
            if k > n then n = k end
        end
        if is_arr and n > 0 then
            for j = 1, n do if v[j] == nil then is_arr = false; break end end
        end
        if is_arr and n > 0 then
            local parts = {}
            for j = 1, n do parts[j] = ni .. serialize(v[j], ni) end
            return "{\n" .. table.concat(parts, ",\n") .. "\n" .. indent .. "}"
        else
            local keys = {}
            for k in pairs(v) do keys[#keys + 1] = k end
            table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
            if #keys == 0 then return "{}" end
            local parts = {}
            for _, k in ipairs(keys) do
                local ks
                if type(k) == "string" and k:match("^[%a_][%w_]*$") then ks = k
                else ks = "[" .. serialize(k) .. "]" end
                parts[#parts + 1] = ni .. ks .. " = " .. serialize(v[k], ni)
            end
            return "{\n" .. table.concat(parts, ",\n") .. "\n" .. indent .. "}"
        end
    else return "nil" end
end

-- ── Merge loop ───────────────────────────────────────────────────────────────
local merged   = {}          -- { genome=..., fitness=... }
local max_id   = 1
local m_links  = {}          -- merged innovation links  [from][to] = id
local m_neurons = {}         -- merged innovation neurons [x][y]    = id

for _, path in ipairs(pop_paths) do
    local chunk = loadfile(path)
    if not chunk then goto continue end
    local ok, data = pcall(chunk)
    if not ok or type(data) ~= "table" or type(data.history) ~= "table" then
        goto continue
    end

    -- Pick the highest-fitness genome in this population.
    local best = nil
    for _, e in ipairs(data.history) do
        if e.genome then
            if not best or (e.fitness or 0) > (best.fitness or 0) then best = e end
        end
    end
    if not best then goto continue end
    merged[#merged + 1] = { genome = best.genome, fitness = best.fitness or 0 }

    -- Accumulate innovation manager data.
    local im = data.innovation_manager
    if im then
        if (im.id_count or 0) > max_id then max_id = im.id_count end
        if im.links then
            for from_id, to_map in pairs(im.links) do
                m_links[from_id] = m_links[from_id] or {}
                for to_id, innov_id in pairs(to_map) do
                    m_links[from_id][to_id] = innov_id
                    if innov_id >= max_id then max_id = innov_id + 1 end
                end
            end
        end
        if im.neurons then
            for x, y_map in pairs(im.neurons) do
                m_neurons[x] = m_neurons[x] or {}
                for y, id in pairs(y_map) do
                    m_neurons[x][y] = id
                    if id >= max_id then max_id = id + 1 end
                end
            end
        end
    end
    ::continue::
end

if #merged == 0 then
    io.stderr:write("[merge_pops] no valid genomes found in input paths\n")
    os.exit(1)
end

-- ── Build output population ──────────────────────────────────────────────────
local innov = { id_count = max_id, links = m_links, neurons = m_neurons }

local species  = {}
local history  = {}
local fit_sum  = 0
for i, g in ipairs(merged) do
    local entry = { fitness = g.fitness, genome = g.genome, specie_id = i }
    species[i] = {
        id                  = i,
        history_fitness_sum = g.fitness,
        history             = { entry },
        leader_genome       = g.genome,
    }
    history[i] = entry
    fit_sum    = fit_sum + g.fitness
end

local N = #merged
os.execute('mkdir -p "' .. out_dir .. '"')
local f, fe = io.open(out_dir .. "/population.lua", "w")
if not f then
    io.stderr:write("[merge_pops] cannot write output: " .. tostring(fe) .. "\n")
    os.exit(1)
end
f:write("return {\n")
f:write("  innovation_manager  = " .. serialize(innov,    "  ") .. ",\n")
f:write("  species             = " .. serialize(species,  "  ") .. ",\n")
f:write("  specie_threshold    = 3,\n")
f:write("  history_fitness_sum = " .. string.format("%.6f", fit_sum) .. ",\n")
f:write("  active_size         = " .. N .. ",\n")
f:write("  population_size     = " .. N .. ",\n")
f:write("  count               = 0,\n")
f:write("  history             = " .. serialize(history,  "  ") .. "\n")
f:write("}\n")
f:close()

print(string.format("[merge_pops] wrote %s  (%d genome(s) merged)",
    out_dir .. "/population.lua", N))
