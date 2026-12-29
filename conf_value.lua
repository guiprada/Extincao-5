-- conf_value.lua
-- Parse a single string value from a conf argument: number > boolean > string.
--
-- /!\ Do NOT use the and/or idiom here:
--       val = (raw == "true") and true or (raw == "false") and false or raw
--     `x and false or y` ALWAYS yields y -- "false" falls through as the
--     STRING "false", which is truthy in Lua. An if-chain is the only form
--     that can correctly return false.
local function conf_value(raw)
	local val = tonumber(raw)
	if val ~= nil    then return val   end
	if raw == "true" then return true  end
	if raw == "false" then return false end
	return raw
end

return conf_value
