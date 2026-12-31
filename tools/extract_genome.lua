-- tools/extract_genome.lua
--
-- Extract the genome at a given rank (1 = highest training_fitness) from a
-- population.lua and write it as genome.json to <outdir>.
--
-- Usage:
--   luajit tools/extract_genome.lua <pop.lua> <rank> <outdir>
--
-- Exits 0 on success, 1 if rank is out of range, 2 on other error.

local pop_path = arg[1]
local rank     = tonumber(arg[2]) or 1
local outdir   = arg[3]

if not pop_path or not outdir then
    io.stderr:write(
        "usage: luajit tools/extract_genome.lua <pop.lua> <rank> <outdir>\n")
    os.exit(2)
end

local chunk, cerr = loadfile(pop_path)
if not chunk then
    io.stderr:write("[extract_genome] cannot load: " .. tostring(cerr) .. "\n")
    os.exit(2)
end
local data = chunk()
if type(data) ~= "table" or type(data.history) ~= "table" then
    io.stderr:write("[extract_genome] no history table in " .. pop_path .. "\n")
    os.exit(2)
end

local hist = {}
for _, e in ipairs(data.history) do
    if e.genome then hist[#hist + 1] = e end
end
table.sort(hist, function(a, b) return (a.fitness or 0) > (b.fitness or 0) end)

if rank > #hist then
    io.stderr:write(string.format(
        "[extract_genome] rank %d out of range (history has %d genomes)\n",
        rank, #hist))
    os.exit(1)
end

local genome = hist[rank].genome

-- ---- JSON encoder (identical to eval_top.lua) ----
local function enc_number(v)
    if v ~= v then error("JSON: NaN") end
    if v == math.huge or v == -math.huge then error("JSON: Inf") end
    local s = string.format("%.17g", v)
    assert(tonumber(s) == v, "JSON: %.17g did not round-trip")
    return s
end
local function enc_string(v)
    return '"' .. v:gsub('[%c"\\]', function(c)
        local m = {['"']='\"', ['\\']='\\\\',['\n']='\\n',['\r']='\\r',
                   ['\t']='\\t', ['\b']='\\b', ['\f']='\\f'}
        return m[c] or string.format('\\u%04x', c:byte())
    end) .. '"'
end
local function is_array(t)
    local n = 0
    for k in pairs(t) do if type(k) ~= "number" then return false end; n = n + 1 end
    for j = 1, n do if t[j] == nil then return false end end
    return true, n
end
local encode
encode = function(v, indent)
    indent = indent or ""
    local ni = indent .. "  "
    local tv = type(v)
    if v == nil then return "null" end
    if tv == "boolean" then return tostring(v) end
    if tv == "number"  then return enc_number(v) end
    if tv == "string"  then return enc_string(v) end
    if tv ~= "table"   then error("JSON: cannot encode " .. tv) end
    local arr, n = is_array(v)
    if arr then
        if n == 0 then return "[]" end
        local p = {}
        for j = 1, n do p[j] = ni .. encode(v[j], ni) end
        return "[\n" .. table.concat(p, ",\n") .. "\n" .. indent .. "]"
    end
    local keys = {}
    for k in pairs(v) do
        assert(type(k) == "string", "JSON: object key must be string")
        keys[#keys + 1] = k
    end
    table.sort(keys)
    if #keys == 0 then return "{}" end
    local p = {}
    for j, k in ipairs(keys) do p[j] = ni .. enc_string(k) .. ": " .. encode(v[k], ni) end
    return "{\n" .. table.concat(p, ",\n") .. "\n" .. indent .. "}"
end

os.execute('mkdir -p "' .. outdir .. '"')
local out_path = outdir .. "/genome.json"
local f, fe = io.open(out_path, "w")
if not f then
    io.stderr:write("[extract_genome] cannot write " .. out_path .. ": " .. tostring(fe) .. "\n")
    os.exit(2)
end
local ok2, err = pcall(function() f:write(encode(genome) .. "\n") end)
f:close()
if not ok2 then
    io.stderr:write("[extract_genome] JSON encode error: " .. tostring(err) .. "\n")
    os.exit(2)
end

print(string.format("[extract_genome] wrote %s (rank=%d fitness=%.4f)",
    out_path, rank, hist[rank].fitness or 0))
