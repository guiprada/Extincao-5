-- tools/export_full_trace.lua
--
-- Runs the full extinction game (4 ghosts, 2 pills, 1 champion player) for
-- up to MAX_TICKS ticks or until N_CAUGHT player-caught events, then writes
-- web/extinction/fixtures/full_trace/trace.json.
--
-- Usage (from project root):
--   luajit tools/export_full_trace.lua
--
-- The trace includes every random draw, initial game state, per-tick snapshots,
-- and event markers so the JS full_test.html can replay and verify bit-exact.

-- ============================================================
-- Step 0: Wrap math.random BEFORE any require (qpd/random.lua
-- captures the reference at module load time).
-- ============================================================
local all_draws = {}
local _orig_rand = math.random
math.random = function(a, b)
    local v
    if a == nil then v = _orig_rand()
    elseif b == nil then v = _orig_rand(a)
    else v = _orig_rand(a, b) end
    all_draws[#all_draws + 1] = v
    return v
end

-- ============================================================
-- Step 1: love mock  (copied from run_headless.lua)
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
    keyboard = {
        isDown = function() return false end,
    },
    filesystem = {
        isDirectory       = function() return false end,
        isFile            = function() return false end,
        getDirectoryItems = function() return {}    end,
    },
    window = {
        setMode  = function() end,
        setTitle = function() end,
    },
}

-- ============================================================
-- Step 2: Bootstrap services (same as run_headless.lua)
-- ============================================================
local qpd = require "qpd.qpd"
qpd.files.load("qpd/services/files.conf")
qpd.files.load("conf/files.conf")
qpd.keymap.load(qpd.files.keymap_conf)
qpd.strings.load(qpd.files.str_en)
qpd.fonts.load(qpd.files.fonts_conf)

-- ============================================================
-- Step 3: Config overrides
--   - seed=42 for reproducibility
--   - nb4_flat ANN mode (17 inputs) to match the fixture genome
--   - huge random_init so replacement always uses reset() path
-- ============================================================
-- Optional: luajit tools/export_full_trace.lua SEED TICKS PATH records exactly
-- TICKS ticks, past the first eaten ghost (respawn, pill relocation).
-- Two more, GENOME MODE, record another champion: a genome.json and its ANN mode.
local ARG_SEED, ARG_TICKS, ARG_PATH = tonumber(arg[1]), tonumber(arg[2]), arg[3]
local ARG_GENOME, ARG_MODE = arg[4], arg[5]
_BATCH_SEED = ARG_SEED or 42
_BATCH_CONF = {
    autoplayer_initial_random_population_size = 999999,
    ghost_initial_random_population_size   = 999999,
    headless                               = true,
}
if ARG_MODE == "b1" then
    _BATCH_CONF.autoplayer_ann_mode   = "b1"
    _BATCH_CONF.autoplayer_ann_layers = "{{count = 12, activation_function_name = 'identity'}, {activation_function_name = 'tanh'}, {count = 1, activation_function_name = 'binary_step'}}"
elseif ARG_MODE and ARG_MODE ~= "nb4_flat" then
    error("export_full_trace: unsupported ANN mode " .. ARG_MODE)
end

-- ============================================================
-- Step 4: Minimal JSON decoder (for genome.json)
-- ============================================================
local function decode_json(s)
    local pos = 1
    local function skip_ws()
        while pos <= #s do
            local c = s:sub(pos, pos)
            if c ~= ' ' and c ~= '\t' and c ~= '\n' and c ~= '\r' then break end
            pos = pos + 1
        end
    end
    local function parse_string()
        pos = pos + 1  -- skip opening "
        local parts = {}
        while pos <= #s do
            local c = s:sub(pos, pos)
            if c == '"' then pos = pos + 1; break
            elseif c == '\\' then
                local esc = s:sub(pos+1, pos+1)
                local ch
                if esc == '"' then ch = '"'
                elseif esc == '\\' then ch = '\\'
                elseif esc == 'n' then ch = '\n'
                elseif esc == 'r' then ch = '\r'
                elseif esc == 't' then ch = '\t'
                elseif esc == '/' then ch = '/'
                else ch = esc end
                parts[#parts+1] = ch
                pos = pos + 2
            else
                parts[#parts+1] = c
                pos = pos + 1
            end
        end
        return table.concat(parts)
    end
    local parse_value
    local function parse_array()
        pos = pos + 1; skip_ws()
        local arr = {}
        if s:sub(pos,pos) == ']' then pos = pos + 1; return arr end
        while true do
            arr[#arr+1] = parse_value()
            skip_ws()
            local c = s:sub(pos, pos)
            if c == ']' then pos = pos + 1; break end
            if c == ',' then pos = pos + 1 end
            skip_ws()
        end
        return arr
    end
    local function parse_object()
        pos = pos + 1; skip_ws()
        local obj = {}
        if s:sub(pos,pos) == '}' then pos = pos + 1; return obj end
        while true do
            skip_ws()
            local key = parse_string()
            skip_ws()
            pos = pos + 1  -- skip ':'
            obj[key] = parse_value()
            skip_ws()
            local c = s:sub(pos, pos)
            if c == '}' then pos = pos + 1; break end
            if c == ',' then pos = pos + 1 end
        end
        return obj
    end
    local function parse_number()
        local num_str = s:match("^-?%d+%.?%d*[eE]?[+-]?%d*", pos)
        if not num_str then error("invalid number at pos " .. pos) end
        pos = pos + #num_str
        return tonumber(num_str)
    end
    parse_value = function()
        skip_ws()
        local c = s:sub(pos, pos)
        if c == '"' then return parse_string()
        elseif c == '{' then return parse_object()
        elseif c == '[' then return parse_array()
        elseif s:sub(pos, pos+3) == 'true'  then pos = pos+4; return true
        elseif s:sub(pos, pos+4) == 'false' then pos = pos+5; return false
        elseif s:sub(pos, pos+3) == 'null'  then pos = pos+4; return nil
        else return parse_number()
        end
    end
    return parse_value()
end

-- ============================================================
-- Step 5: Load simulation
-- ============================================================
local extinction = require "gamestates.extinction"
extinction.load()
extinction._run_dir = nil  -- suppress checkpoint saves mid-run

-- ============================================================
-- Step 6: Inject fixture genome
-- ============================================================
local genome_path = ARG_GENOME or "web/extinction/fixtures/nb4_flat_seed42/genome.json"
local gf = assert(io.open(genome_path, "r"), "cannot open " .. genome_path)
local genome_data = decode_json(gf:read("*a"))
gf:close()

local fixture_ann = qpd.ann_neat.from_genome_data(genome_data)
assert(fixture_ann, "failed to build ANN from genome")

local players = extinction.AutoPlayerPopulation:get_population()
players[1]._ann = fixture_ann
-- Speciate the fixture ANN so add_to_history finds a valid specie entry.
local pop = extinction.AutoPlayerPopulation
local fixture_specie = fixture_ann:speciate(pop:get_species(), pop._specie_threshold)
pop:new_specie(fixture_specie)

local orig_ap_reset = require("entities.AutoPlayer_NEAT").reset
local AutoPlayer_NEAT = require "entities.AutoPlayer_NEAT"
AutoPlayer_NEAT.reset = function(self, reset_table)
    local rt = reset_table or {}
    rt.ann = fixture_ann
    orig_ap_reset(self, rt)
end

-- Hook ann:get_outputs to capture inputs/outputs each tick.
local last_ann_inputs  = nil
local last_ann_outputs = nil
local orig_get_outputs = fixture_ann.get_outputs
fixture_ann.get_outputs = function(self, inputs)
    last_ann_inputs = inputs
    local out = orig_get_outputs(self, inputs)
    last_ann_outputs = out
    return out
end

-- ============================================================
-- Step 7: Record init state and mark init_random_count
-- ============================================================
local init_random_count = #all_draws

local gs = extinction

local function snap_ghost(g)
    return {
        x          = g.x,
        y          = g.y,
        cell_x     = g._cell.x,
        cell_y     = g._cell.y,
        direction  = g._direction,
        is_active  = g._is_active,
        home       = g._home,
        target_offset = g._target_offset,
        try_order  = {g._try_order[1], g._try_order[2], g._try_order[3], g._try_order[4]},
    }
end

local function snap_player(p)
    return {
        x           = p.x,
        y           = p.y,
        cell_x      = p._cell.x,
        cell_y      = p._cell.y,
        direction   = p._direction,
        orientation = p._orientation,
        is_active   = p._is_active,
        inputs      = last_ann_inputs,
        outputs     = last_ann_outputs,
    }
end

local function snap_pill(pl)
    return {
        x         = pl.x,
        y         = pl.y,
        cell_x    = pl._cell.x,
        cell_y    = pl._cell.y,
        in_effect = pl._in_effect,
        is_active = pl._is_active,
    }
end

local function snap_all()
    local ghosts = {}
    for _, g in ipairs(gs.GhostPopulation:get_population()) do
        ghosts[#ghosts+1] = snap_ghost(g)
    end
    local pills = {}
    for _, p in ipairs(gs.pillsPopulation:get_population()) do
        pills[#pills+1] = snap_pill(p)
    end
    return {
        ghost_state = gs.ghost_state,
        ghosts      = ghosts,
        player      = snap_player(players[1]),
        pills       = pills,
    }
end

local init_snap = snap_all()

-- ============================================================
-- Step 8: Run game loop
-- Stop when all 6 event types are seen, up to MAX_TICKS.
-- ============================================================
local MAX_TICKS  = ARG_TICKS or 50000
local N_CAUGHT   = 5  -- also keep a minimum so test has catches to assert

local dt = gs.max_dt
local frames = {}
local events  = {}
local n_caught = 0
local n_ghost_eaten = 0
local n_pill_eaten  = 0

local prev_player_active = players[1]._is_active
local prev_ghost_active  = {}
local prev_pill_in_effect = {}
for i, g in ipairs(gs.GhostPopulation:get_population()) do
    prev_ghost_active[i] = g._is_active
end
for i, p in ipairs(gs.pillsPopulation:get_population()) do
    prev_pill_in_effect[i] = p._in_effect
end

local ap_pop = gs.AutoPlayerPopulation
local gp_pop = gs.GhostPopulation

for tick = 1, MAX_TICKS do
    local draw_start  = #all_draws + 1
    local ap_count_before = ap_pop._count
    local gp_count_before = gp_pop._count

    gs.update(dt)
    local draw_end = #all_draws

    local snap = snap_all()
    snap.tick       = tick
    snap.draw_start = draw_start
    snap.draw_end   = draw_end

    -- detect events
    local ghosts = gs.GhostPopulation:get_population()
    local pills  = gs.pillsPopulation:get_population()

    -- player_caught: AutoPlayerPopulation._count increased this tick
    if ap_pop._count > ap_count_before then
        n_caught = n_caught + (ap_pop._count - ap_count_before)
        snap.player_caught = true
        events[#events+1] = {tick=tick, type="player_caught"}
    end

    -- ghost_eaten: ghost became inactive this tick
    -- (replacement happens next tick, so we detect deactivation here)
    for i, g in ipairs(ghosts) do
        if not g._is_active and prev_ghost_active[i] then
            n_ghost_eaten = n_ghost_eaten + 1
            snap.ghost_eaten = i
            events[#events+1] = {tick=tick, type="ghost_eaten", ghost_idx=i}
        end
        prev_ghost_active[i] = g._is_active
    end

    -- pill_eaten: pill entered effect this tick
    for i, p in ipairs(pills) do
        if p._in_effect and not prev_pill_in_effect[i] then
            n_pill_eaten = n_pill_eaten + 1
            snap.pill_eaten = i
            events[#events+1] = {tick=tick, type="pill_eaten", pill_idx=i}
        end
        prev_pill_in_effect[i] = p._in_effect
    end

    -- track ghost_state occurrences for stop check
    if snap.ghost_state == "chasing"   then n_chasing   = (n_chasing   or 0) + 1 end
    if snap.ghost_state == "frightened" then n_frightened = (n_frightened or 0) + 1 end

    frames[#frames+1] = snap

    -- Stop when all 6 event types have been seen at least once
    local all_seen = (n_caught >= 1 and n_ghost_eaten >= 1 and n_pill_eaten >= 1
                      and (n_chasing or 0) >= 1 and (n_frightened or 0) >= 1)
    -- Also stop after N_CAUGHT catches to keep traces manageable
    if not ARG_TICKS and all_seen and n_caught >= N_CAUGHT then break end
end

io.stderr:write(string.format("[export] ticks=%d  player_caught=%d  ghost_eaten=%d  pill_eaten=%d  chasing_ticks=%d  frightened_ticks=%d  draws=%d  init_draws=%d\n",
    #frames, n_caught, n_ghost_eaten, n_pill_eaten, n_chasing or 0, n_frightened or 0, #all_draws, init_random_count))

-- ============================================================
-- Step 9: Collect grid metadata
-- ============================================================
local grid_obj = gs.grid
local map_w = grid_obj.width
local map_h = grid_obj.height

-- valid/invalid cells in the same column-major order as Lua's _array_valid_cell
local valid_cells   = {}
local invalid_cells = {}
for x = 1, map_w do
    for y = 1, map_h do
        if grid_obj:is_valid_cell(x, y) then
            valid_cells[#valid_cells+1]   = {x, y}
        else
            invalid_cells[#invalid_cells+1] = {x, y}
        end
    end
end

io.stderr:write(string.format("[export] valid_cells=%d  invalid_cells=%d\n",
    #valid_cells, #invalid_cells))

-- Ghost homes table
local ghost_homes = {
    {1, 1}, {28, 14}, {1, 14}, {28, 1}
}
-- Ghost start positions (from extinction.lua)
local ghost_start_positions = {
    {2, 2}, {27, 13}, {2, 13}, {27, 2}
}

-- ============================================================
-- Step 10: JSON encoding
-- ============================================================
local function enc_number(v)
    if v ~= v then error("NaN") end
    if v == math.huge or v == -math.huge then error("Inf") end
    local s = string.format("%.17g", v)
    if tonumber(s) ~= v then
        error(string.format("%%.17g round-trip failed: %s -> %s",
            tostring(v), s))
    end
    return s
end

local function enc_bool(v)
    return v and "true" or "false"
end

local function enc_str(s)
    return '"' .. tostring(s):gsub('\\','\\\\'):gsub('"','\\"') .. '"'
end

local function enc_cell(c)
    return string.format('[%d,%d]', c[1], c[2])
end

local function enc_ghost_snap(g)
    return string.format(
        '{"x":%s,"y":%s,"cell_x":%d,"cell_y":%d,"direction":"%s","is_active":%s,"home":%d,"target_offset":%d,"try_order":[%d,%d,%d,%d]}',
        enc_number(g.x), enc_number(g.y), g.cell_x, g.cell_y, g.direction, enc_bool(g.is_active),
        g.home or 0, g.target_offset or 0,
        g.try_order[1], g.try_order[2], g.try_order[3], g.try_order[4])
end

local function enc_player_snap(p)
    local base = string.format(
        '{"x":%s,"y":%s,"cell_x":%d,"cell_y":%d,"direction":"%s","orientation":"%s","is_active":%s',
        enc_number(p.x), enc_number(p.y), p.cell_x, p.cell_y, p.direction,
        p.orientation or "up", enc_bool(p.is_active))
    if p.inputs then
        local iparts = {}
        for _, v in ipairs(p.inputs) do iparts[#iparts+1] = enc_number(v) end
        base = base .. ',"inputs":[' .. table.concat(iparts, ",") .. ']'
    end
    if p.outputs then
        local oparts = {}
        for _, v in ipairs(p.outputs) do oparts[#oparts+1] = enc_number(v) end
        base = base .. ',"outputs":[' .. table.concat(oparts, ",") .. ']'
    end
    return base .. '}'
end

local function enc_pill_snap(p)
    return string.format(
        '{"x":%s,"y":%s,"cell_x":%d,"cell_y":%d,"in_effect":%s,"is_active":%s}',
        enc_number(p.x), enc_number(p.y), p.cell_x, p.cell_y,
        enc_bool(p.in_effect), enc_bool(p.is_active))
end

local function enc_snap(s, is_last)
    local parts = {}
    parts[#parts+1] = string.format('{"tick":%d,"draw_start":%d,"draw_end":%d,"ghost_state":"%s"',
        s.tick, s.draw_start, s.draw_end, s.ghost_state)
    -- ghosts
    local gparts = {}
    for _, g in ipairs(s.ghosts) do gparts[#gparts+1] = enc_ghost_snap(g) end
    parts[#parts+1] = ',"ghosts":[' .. table.concat(gparts, ",") .. ']'
    -- player
    parts[#parts+1] = ',"player":' .. enc_player_snap(s.player)
    -- pills
    local pparts = {}
    for _, p in ipairs(s.pills) do pparts[#pparts+1] = enc_pill_snap(p) end
    parts[#parts+1] = ',"pills":[' .. table.concat(pparts, ",") .. ']'
    -- optional event flags
    if s.player_caught then parts[#parts+1] = ',"player_caught":true' end
    if s.ghost_eaten   then parts[#parts+1] = string.format(',"ghost_eaten":%d', s.ghost_eaten) end
    if s.pill_eaten    then parts[#parts+1] = string.format(',"pill_eaten":%d', s.pill_eaten) end
    parts[#parts+1] = '}'
    return table.concat(parts) .. (is_last and "" or ",")
end

-- ============================================================
-- Step 11: Write JSON
-- ============================================================
local outdir = "web/extinction/fixtures/full_trace"
os.execute('mkdir -p "' .. outdir .. '"')

local path = ARG_PATH or (outdir .. "/trace.json")
local fh = assert(io.open(path, "w"), "cannot write " .. path)

fh:write('{\n')

-- meta
fh:write('  "meta":{\n')
fh:write(string.format('    "seed":%d,\n', _BATCH_SEED))
fh:write(string.format('    "dt":%s,\n', enc_number(dt)))
fh:write(string.format('    "player_speed":%s,\n', enc_number(gs.autoplayer_speed_factor * gs.tilesize_adjusted_speed)))
fh:write(string.format('    "ghost_speed":%s,\n', enc_number(gs.ghost_speed_factor * gs.tilesize_adjusted_speed)))
fh:write(string.format('    "tilesize":%d,\n', gs.tilemap_view.tilesize))
fh:write(string.format('    "ghost_scatter_time":%s,\n', enc_number(gs.ghost_scatter_time)))
fh:write(string.format('    "ghost_chase_time":%s,\n', enc_number(gs.ghost_chase_time)))
fh:write(string.format('    "pill_effect_time":%s,\n', enc_number(gs.pill_effect_time)))
fh:write(string.format('    "init_random_count":%d,\n', init_random_count))
fh:write(string.format('    "n_ticks":%d,\n', #frames))
fh:write(string.format('    "n_player_caught":%d,\n', n_caught))
fh:write(string.format('    "n_ghost_eaten":%d,\n', n_ghost_eaten))
fh:write(string.format('    "n_pill_eaten":%d,\n', n_pill_eaten))
fh:write(string.format('    "search_path_length":%d,\n', gs.game_conf.autoplayer_search_path_length))
fh:write(string.format('    "map_w":%d,\n', map_w))
fh:write(string.format('    "map_h":%d,\n', map_h))

-- ghost_start_positions
local gsp_parts = {}
for _, p in ipairs(ghost_start_positions) do gsp_parts[#gsp_parts+1] = enc_cell(p) end
fh:write('    "ghost_start_positions":[' .. table.concat(gsp_parts, ",") .. '],\n')

-- ghost_homes
local gh_parts = {}
for _, h in ipairs(ghost_homes) do gh_parts[#gh_parts+1] = enc_cell(h) end
fh:write('    "ghost_homes":[' .. table.concat(gh_parts, ",") .. '],\n')

-- init snapshot
local init = init_snap
fh:write('    "init":{\n')
fh:write(string.format('      "ghost_state":"%s",\n', init.ghost_state))
local ig_parts = {}
for _, g in ipairs(init.ghosts) do ig_parts[#ig_parts+1] = enc_ghost_snap(g) end
fh:write('      "ghosts":[' .. table.concat(ig_parts, ",") .. '],\n')
fh:write('      "player":' .. enc_player_snap(init.player) .. ',\n')
local ip_parts = {}
for _, p in ipairs(init.pills) do ip_parts[#ip_parts+1] = enc_pill_snap(p) end
fh:write('      "pills":[' .. table.concat(ip_parts, ",") .. ']\n')
fh:write('    }\n')
fh:write('  },\n')

-- grid: row-major [row][col], 0=walkable 1=wall
fh:write('  "grid":[\n')
local mat = grid_obj.matrix
for cy = 1, map_h do
    local row_parts = {}
    for cx = 1, map_w do
        row_parts[cx] = (mat[cy][cx] ~= 0) and "1" or "0"
    end
    local comma = (cy < map_h) and "," or ""
    fh:write('    [' .. table.concat(row_parts, ",") .. ']' .. comma .. '\n')
end
fh:write('  ],\n')

-- valid_cells and invalid_cells
fh:write('  "valid_cells":[')
local vc_parts = {}
for _, c in ipairs(valid_cells) do vc_parts[#vc_parts+1] = enc_cell(c) end
fh:write(table.concat(vc_parts, ",") .. '],\n')

fh:write('  "invalid_cells":[')
local ic_parts = {}
for _, c in ipairs(invalid_cells) do ic_parts[#ic_parts+1] = enc_cell(c) end
fh:write(table.concat(ic_parts, ",") .. '],\n')

-- random_draws
fh:write('  "random_draws":[')
local draw_parts = {}
for _, v in ipairs(all_draws) do draw_parts[#draw_parts+1] = enc_number(v) end
fh:write(table.concat(draw_parts, ",") .. '],\n')

-- events
fh:write('  "events":[\n')
for i, e in ipairs(events) do
    local comma = (i < #events) and "," or ""
    if e.type == "player_caught" then
        fh:write(string.format('    {"tick":%d,"type":"player_caught"}%s\n', e.tick, comma))
    elseif e.type == "ghost_eaten" then
        fh:write(string.format('    {"tick":%d,"type":"ghost_eaten","ghost_idx":%d}%s\n', e.tick, e.ghost_idx, comma))
    elseif e.type == "pill_eaten" then
        fh:write(string.format('    {"tick":%d,"type":"pill_eaten","pill_idx":%d}%s\n', e.tick, e.pill_idx, comma))
    end
end
fh:write('  ],\n')

-- frames
fh:write('  "frames":[\n')
for i, snap in ipairs(frames) do
    fh:write('    ' .. enc_snap(snap, i == #frames) .. '\n')
end
fh:write('  ]\n')
fh:write('}\n')
fh:close()

io.stderr:write("[export] wrote " .. path .. "\n")
local fstat = io.open(path, "r")
if fstat then
    local content = fstat:read("*a")
    fstat:close()
    io.stderr:write(string.format("[export] file size: %d bytes\n", #content))
end
