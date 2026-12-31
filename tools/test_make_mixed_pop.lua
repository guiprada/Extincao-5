-- tools/test_make_mixed_pop.lua
--
-- Creates a 2-genome population.lua for testing compare_populations().
-- Genome 1 (rank 1 by stored fitness, weak_path): stored fitness=9999 → rank 1.
-- Genome 2 (rank 2 by stored fitness, strong_path): stored fitness=0 → rank 2.
--
-- This exercises compare_populations bugs that a 1-genome population cannot:
--  "always keep first", "choose worst", "never accept with real margin",
--  "don't save", and "lost genome path" (COMPARE_EVAL_GENOME_FILE).
--
-- Usage (from project root):
--   luajit tools/test_make_mixed_pop.lua <weak.json> <strong.json> <outdir>
--
-- Writes: <outdir>/population.lua
-- Exits 0 on success, 1 on error.

local weak_path   = arg[1]
local strong_path = arg[2]
local out_dir     = arg[3]

if not weak_path or not strong_path or not out_dir then
    io.stderr:write(
        "usage: luajit tools/test_make_mixed_pop.lua <weak.json> <strong.json> <outdir>\n")
    os.exit(2)
end

-- ── Minimal JSON decoder (identical to genome_to_pop.lua) ─────────────────
local function json_decode(s)
    local pos = 1
    local function skip_ws()
        while pos <= #s and s:sub(pos, pos):match("[ \t\n\r]") do pos = pos + 1 end
    end
    local function decode_val()
        skip_ws()
        local c = s:sub(pos, pos)
        if c == '"' then
            pos = pos + 1; local t = {}
            while pos <= #s do
                local ch = s:sub(pos, pos)
                if ch == '"' then pos = pos + 1; break
                elseif ch == '\\' then
                    pos = pos + 1; local esc = s:sub(pos, pos)
                    local map = {['"']='"',['\\']='\\',['/']=  '/',
                                 ['n']='\n',['r']='\r',['t']='\t',
                                 ['b']='\b',['f']='\f'}
                    if map[esc] then t[#t+1]=map[esc]; pos=pos+1
                    elseif esc=='u' then
                        t[#t+1]=string.char(tonumber(s:sub(pos+1,pos+4),16)%256)
                        pos=pos+5
                    else t[#t+1]=esc; pos=pos+1 end
                else t[#t+1]=ch; pos=pos+1 end
            end
            return table.concat(t)
        elseif c == '{' then
            pos=pos+1; skip_ws(); local obj={}
            if s:sub(pos,pos)=='}' then pos=pos+1; return obj end
            while true do
                skip_ws(); local key=decode_val(); skip_ws()
                assert(s:sub(pos,pos)==':','expected :'); pos=pos+1
                obj[key]=decode_val(); skip_ws()
                local sep=s:sub(pos,pos); pos=pos+1
                if sep=='}' then break elseif sep~=',' then
                    error("expected } or , at "..pos) end
            end; return obj
        elseif c == '[' then
            pos=pos+1; skip_ws(); local arr={}
            if s:sub(pos,pos)==']' then pos=pos+1; return arr end
            while true do
                arr[#arr+1]=decode_val(); skip_ws()
                local sep=s:sub(pos,pos); pos=pos+1
                if sep==']' then break elseif sep~=',' then
                    error("expected ] or , at "..pos) end
            end; return arr
        elseif s:sub(pos,pos+3)=='true'  then pos=pos+4; return true
        elseif s:sub(pos,pos+4)=='false' then pos=pos+5; return false
        elseif s:sub(pos,pos+3)=='null'  then pos=pos+4; return nil
        else
            local num=s:match("^-?[0-9]+%.?[0-9]*[eE]?[+-]?[0-9]*",pos)
            assert(num,"unexpected char '"..c.."' at "..pos)
            pos=pos+#num; return tonumber(num)
        end
    end
    local ok,v=pcall(decode_val)
    if not ok then error("JSON decode: "..tostring(v)) end
    return v
end

-- ── Lua table serialiser (identical to genome_to_pop.lua) ─────────────────
local function serialize(v, indent)
    indent = indent or ""
    local ni = indent .. "  "
    if     v == nil     then return "nil"
    elseif type(v)=="boolean" then return tostring(v)
    elseif type(v)=="number"  then
        if v~=v then return "(0/0)" end
        return string.format("%.17g", v)
    elseif type(v)=="string"  then return string.format("%q", v)
    elseif type(v)=="table"   then
        local n, is_arr = 0, true
        for k in pairs(v) do
            if type(k)~="number" or k~=math.floor(k) or k<1 then
                is_arr=false; break
            end
            if k>n then n=k end
        end
        if is_arr and n>0 then
            for j=1,n do if v[j]==nil then is_arr=false; break end end
        end
        if is_arr and n>0 then
            local parts={}
            for j=1,n do parts[j]=ni..serialize(v[j],ni) end
            return "{\n"..table.concat(parts,",\n").."\n"..indent.."}"
        else
            local keys={}; for k in pairs(v) do keys[#keys+1]=k end
            table.sort(keys,function(a,b) return tostring(a)<tostring(b) end)
            if #keys==0 then return "{}" end
            local parts={}
            for _,k in ipairs(keys) do
                local ks
                if type(k)=="string" and k:match("^[%a_][%w_]*$") then ks=k
                else ks="["..serialize(k).."]" end
                parts[#parts+1]=ni..ks.." = "..serialize(v[k],ni)
            end
            return "{\n"..table.concat(parts,",\n").."\n"..indent.."}"
        end
    else return "nil" end
end

-- ── Load both genome.json files ────────────────────────────────────────────
local function read_json(path)
    local f, err = io.open(path, "r")
    if not f then io.stderr:write("[test_make_mixed_pop] cannot open: "..path..": "..tostring(err).."\n"); os.exit(1) end
    local s = f:read("*a"); f:close()
    local ok, v = pcall(json_decode, s)
    if not ok then io.stderr:write("[test_make_mixed_pop] JSON error in "..path..": "..tostring(v).."\n"); os.exit(1) end
    return v
end

local weak_genome   = read_json(weak_path)
local strong_genome = read_json(strong_path)

-- ── Build history with 2 entries ──────────────────────────────────────────
-- extract_genome.lua sorts descending by fitness, so:
--   rank 1 = fitness 9999 = weak genome  (highest stored, chosen last if "keep first")
--   rank 2 = fitness 0    = strong genome (chosen by correct per-candidate eval)
local history = {
    { fitness = 9999, genome = weak_genome,   specie_id = 1 },
    { fitness = 0,    genome = strong_genome,  specie_id = 1 },
}

os.execute('mkdir -p "' .. out_dir .. '"')
local f, err = io.open(out_dir .. "/population.lua", "w")
if not f then
    io.stderr:write("[test_make_mixed_pop] cannot write: "..tostring(err).."\n")
    os.exit(1)
end
f:write("return {\n")
f:write("  history             = " .. serialize(history, "  ") .. ",\n")
f:write("  species             = {},\n")
f:write("  specie_threshold    = 3,\n")
f:write("  history_fitness_sum = 9999,\n")
f:write("  active_size         = 2,\n")
f:write("  population_size     = 2,\n")
f:write("  count               = 0,\n")
f:write("}\n")
f:close()
print("[test_make_mixed_pop] wrote " .. out_dir .. "/population.lua (2 genomes: weak rank1, strong rank2)")
