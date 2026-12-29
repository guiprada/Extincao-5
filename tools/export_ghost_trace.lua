-- tools/export_ghost_trace.lua
--
-- Runs ghost physics for N_TICKS ticks and writes
-- web/extinction/fixtures/ghost_trace/trace.json.
--
-- Self-contained: no love, no entity framework, no qpd require.
-- Physics mirrors entities/Ghost.lua + entities/GridActor.lua exactly.
--
-- Usage (from project root):
--   luajit tools/export_ghost_trace.lua

-- ---- Physics constants ----
local TILESIZE            = 20
local GAME_SPEED          = 150   -- conf: game_speed
local GHOST_SPEED_FACTOR  = 10    -- conf: ghost_speed_factor
local TILESIZE_SPEED_FACTOR = 34  -- hardcoded in extinction.lua
local SPEED = GHOST_SPEED_FACTOR * GAME_SPEED * TILESIZE / TILESIZE_SPEED_FACTOR
local DT    = TILESIZE * (4/9) / SPEED
local N_TICKS = 600

-- ---- Map ----
local matrix = {}
for line in io.lines("data/maps/extinction.map") do
    local row = {}
    for n in line:gmatch("[^,]+") do
        local v = n:match("^%s*(.-)%s*$")
        row[#row+1] = tonumber(v)
    end
    if #row > 0 then matrix[#matrix+1] = row end
end
assert(#matrix == 31, "expected 31 map rows, got " .. #matrix)
assert(#matrix[1] == 56, "expected 56 map cols, got " .. #matrix[1])

-- ---- Grid helpers (self-contained) ----
local function is_blocked(cx, cy)
    if cy < 1 or cy > #matrix then return true end
    local row = matrix[cy]
    if not row or cx < 1 or cx > #row then return true end
    return row[cx] ~= 0
end

local function get_enabled_dirs(cx, cy)
    return {
        not is_blocked(cx, cy-1),  -- [1] up
        not is_blocked(cx, cy+1),  -- [2] down
        not is_blocked(cx-1, cy),  -- [3] left
        not is_blocked(cx+1, cy),  -- [4] right
    }
end

local function is_corridor(cx, cy)
    local d = get_enabled_dirs(cx, cy)
    if d[1] and d[2] and not d[3] and not d[4] then return true end
    if not d[1] and not d[2] and d[3] and d[4] then return true end
    return false
end

local function cell_to_center(cx, cy)
    return (cx-1)*TILESIZE + math.ceil(TILESIZE/2),
           (cy-1)*TILESIZE + math.ceil(TILESIZE/2)
end

local function point_to_cell(x, y)
    return math.floor(x/TILESIZE)+1, math.floor(y/TILESIZE)+1
end

local function dist(x1, y1, x2, y2)
    return math.sqrt((x1-x2)^2 + (y1-y2)^2)
end

-- ---- Ghost state ----
local OPPOSITE = {up="down", down="up", left="right", right="left"}
local DIR_NAMES = {"up", "down", "left", "right"}  -- index 1-4

local ghost = {}

local function ghost_reset(cx, cy, direction, home, try_order)
    ghost.cx        = cx
    ghost.cy        = cy
    ghost.x, ghost.y = cell_to_center(cx, cy)
    ghost.direction    = direction
    ghost.home         = home
    ghost.try_order    = try_order
    ghost.debounce        = true   -- matches Ghost:set_direction which sets _debounce = true
    ghost.already_centered = false
end

local function find_next_direction()
    if ghost.debounce then return end
    ghost.debounce = true

    local dirs = get_enabled_dirs(ghost.cx, ghost.cy)
    if is_corridor(ghost.cx, ghost.cy) then return end

    local opp = OPPOSITE[ghost.direction]
    local possible = {}
    for _, idx in ipairs(ghost.try_order) do  -- idx is 1-based: 1=up,2=down,3=left,4=right
        if dirs[idx] then
            local d = DIR_NAMES[idx]
            if d ~= opp then
                local nx, ny = ghost.cx, ghost.cy
                if idx == 1 then ny = ny - 1
                elseif idx == 2 then ny = ny + 1
                elseif idx == 3 then nx = nx - 1
                else nx = nx + 1 end
                possible[#possible+1] = {nx=nx, ny=ny, dir=d}
            end
        end
    end

    if #possible == 0 then
        ghost.direction = "idle"
        return
    end

    -- go_home: get_closest uses <=, so last-equal-wins (matches Lua)
    local hx, hy = ghost.home.x, ghost.home.y
    local best, best_dist = 1, dist(possible[1].nx, possible[1].ny, hx, hy)
    for i = 2, #possible do
        local d = dist(possible[i].nx, possible[i].ny, hx, hy)
        if d <= best_dist then
            best = i
            best_dist = d
        end
    end
    ghost.direction = possible[best].dir
end

local function update_tick()
    -- update_cell: recompute cx, cy from pixel position
    local prev_cx, prev_cy = ghost.cx, ghost.cy
    ghost.cx, ghost.cy = point_to_cell(ghost.x, ghost.y)
    local changed_cell = (ghost.cx ~= prev_cx or ghost.cy ~= prev_cy)

    -- get cell in front of current direction
    local fcx, fcy = ghost.cx, ghost.cy
    if     ghost.direction == "up"    then fcy = fcy - 1
    elseif ghost.direction == "down"  then fcy = fcy + 1
    elseif ghost.direction == "left"  then fcx = fcx - 1
    elseif ghost.direction == "right" then fcx = fcx + 1 end

    if is_blocked(fcx, fcy) then
        -- wall: center on current cell, choose new direction, no move this tick
        ghost.x, ghost.y = cell_to_center(ghost.cx, ghost.cy)
        ghost.debounce = false
        find_next_direction()
    else
        if changed_cell then
            ghost.debounce = false
            ghost.already_centered = false
        end

        local cx_px, cy_px = cell_to_center(ghost.cx, ghost.cy)
        local d = dist(ghost.x, ghost.y, cx_px, cy_px)
        if d < SPEED * DT and not ghost.already_centered then
            ghost.already_centered = true
            if ghost.direction == "up" or ghost.direction == "down" then
                ghost.y = cy_px
            elseif ghost.direction == "left" or ghost.direction == "right" then
                ghost.x = cx_px
            end
            find_next_direction()
        end

        if ghost.direction ~= "idle" then
            if     ghost.direction == "up"    then ghost.y = ghost.y - SPEED * DT
            elseif ghost.direction == "down"  then ghost.y = ghost.y + SPEED * DT
            elseif ghost.direction == "left"  then ghost.x = ghost.x - SPEED * DT
            elseif ghost.direction == "right" then ghost.x = ghost.x + SPEED * DT
            end
        end
    end
end

-- ---- JSON encoding ----
local function enc_number(v)
    if v ~= v then error("NaN in JSON") end
    if v == math.huge or v == -math.huge then error("Inf in JSON") end
    local s = string.format("%.17g", v)
    if tonumber(s) ~= v then
        error(string.format("%%.17g did not round-trip: %s -> %s", tostring(v), s))
    end
    return s
end

-- ---- Ghost homes (from entities/Ghost.lua) ----
local homes = {
    {x=1,  y=1},
    {x=28, y=14},
    {x=1,  y=14},
    {x=28, y=1},
}

-- ---- Seed and initialise ----
-- Mirror Ghost:reset() random call order exactly:
--   1. home_index      = random(1,4)
--   2. target_offset   = random(-5,5)  (not used for movement)
--   3. shuffle(try_order): 4x random(1,4)
--   4. get_random_valid_direction at start cell: 1x random(1,N)
math.randomseed(42)

local home_index = math.random(1, 4)
local _target_offset = math.random(-5, 5)   -- consumed but not used

local try_order = {1, 2, 3, 4}
for i = 1, 4 do
    local j = math.random(1, 4)
    try_order[i], try_order[j] = try_order[j], try_order[i]
end

-- start position: ghost_start_positions[1] from extinction.lua (ghost 1)
local start_cx, start_cy = 2, 2

-- get_random_valid_direction at start cell
local valid_dirs = {}
local dir_enabled = get_enabled_dirs(start_cx, start_cy)
for i, name in ipairs(DIR_NAMES) do
    if dir_enabled[i] then valid_dirs[#valid_dirs+1] = name end
end
local init_dir = valid_dirs[math.random(1, #valid_dirs)]

local init_x, init_y = cell_to_center(start_cx, start_cy)
local init_home = homes[home_index]

ghost_reset(start_cx, start_cy, init_dir, init_home, try_order)

-- ---- Run ticks ----
local frames = {}
for tick = 1, N_TICKS do
    update_tick()
    frames[tick] = {x=ghost.x, y=ghost.y, cx=ghost.cx, cy=ghost.cy, dir=ghost.direction}
end

-- ---- Verification ----
local dir_changes = 0
local prev_dir = init_dir
for _, f in ipairs(frames) do
    if f.dir ~= prev_dir then dir_changes = dir_changes + 1 end
    prev_dir = f.dir
end
io.stderr:write(string.format("init: home=%d try_order={%s} dir=%s cell=(%d,%d)\n",
    home_index,
    table.concat(try_order, ","),
    init_dir, start_cx, start_cy))
io.stderr:write(string.format("direction changes over %d ticks: %d\n", N_TICKS, dir_changes))
assert(dir_changes > 0, "ghost never changed direction — likely stuck")

local oob = 0
for _, f in ipairs(frames) do
    if f.cx < 1 or f.cx > 56 or f.cy < 1 or f.cy > 31 then oob = oob + 1 end
end
io.stderr:write(string.format("out-of-bounds frames: %d\n", oob))
assert(oob == 0, "ghost left map bounds")

-- ---- Write JSON ----
local outdir = "web/extinction/fixtures/ghost_trace"
os.execute('mkdir -p "' .. outdir .. '"')

local out = {}
out[#out+1] = "{"
out[#out+1] = '  "meta": {'
out[#out+1] = string.format('    "tilesize": %d,', TILESIZE)
out[#out+1] = string.format('    "dt": %s,', enc_number(DT))
out[#out+1] = string.format('    "speed": %s,', enc_number(SPEED))
out[#out+1] = string.format('    "n_ticks": %d,', N_TICKS)
out[#out+1] = '    "init": {'
out[#out+1] = string.format('      "cell_x": %d,', start_cx)
out[#out+1] = string.format('      "cell_y": %d,', start_cy)
out[#out+1] = string.format('      "x": %s,', enc_number(init_x))
out[#out+1] = string.format('      "y": %s,', enc_number(init_y))
out[#out+1] = string.format('      "direction": "%s",', init_dir)
out[#out+1] = string.format('      "home_x": %d,', init_home.x)
out[#out+1] = string.format('      "home_y": %d,', init_home.y)
out[#out+1] = string.format('      "try_order": [%d, %d, %d, %d]',
    try_order[1], try_order[2], try_order[3], try_order[4])
out[#out+1] = '    }'
out[#out+1] = '  },'
-- Include the collision grid (is_blocked per cell, 1-indexed → 0-indexed in JS).
-- Embedding the map makes the fixture self-contained: ghost_test.html needs no
-- separate file server root or path tricks.
out[#out+1] = '  "grid": ['
for cy = 1, #matrix do
    local row = matrix[cy]
    local row_parts = {}
    for cx = 1, #row do
        row_parts[cx] = (row[cx] ~= 0) and "1" or "0"
    end
    local row_comma = (cy < #matrix) and "," or ""
    out[#out+1] = '    [' .. table.concat(row_parts, ',') .. ']' .. row_comma
end
out[#out+1] = '  ],'
out[#out+1] = '  "frames": ['
for i, f in ipairs(frames) do
    local comma = (i < N_TICKS) and "," or ""
    out[#out+1] = string.format(
        '    {"x": %s, "y": %s, "cell_x": %d, "cell_y": %d, "direction": "%s"}%s',
        enc_number(f.x), enc_number(f.y), f.cx, f.cy, f.dir, comma)
end
out[#out+1] = '  ]'
out[#out+1] = '}'

local path = outdir .. "/trace.json"
local fh, err = io.open(path, "w")
if not fh then error("cannot write " .. path .. ": " .. tostring(err)) end
fh:write(table.concat(out, "\n") .. "\n")
fh:close()
io.stderr:write("wrote " .. path .. "\n")
