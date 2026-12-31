-- tools/count_species.lua
-- Print the number of live species in a population.lua file.
-- Usage: luajit tools/count_species.lua <population.lua>
-- Prints 0 on any error (missing file, corrupt data).
local path = arg[1]
if not path then print(0); os.exit(0) end
local chunk, err = loadfile(path)
if not chunk then print(0); os.exit(0) end
local ok, data = pcall(chunk)
if not ok or type(data) ~= "table" then print(0); os.exit(0) end
print(data.species and #data.species or 0)
os.exit(0)
