-- Tests for conf_value.lua
-- Verifies the string->value parser used by run_headless.lua argument parsing.
-- Critically: asserts TYPE, not just truthiness, because the classic and/or idiom
--   (raw=="false") and false or raw
-- cannot return false -- it falls through to the string "false" which is truthy.
package.path = "../?.lua;" .. package.path

local runner     = require "runner"
local conf_value = require "conf_value"

local t = runner.new("conf_value")

-- booleans: type AND value must both be correct
local vt = conf_value("true")
t:ok(type(vt) == "boolean", "true: type is boolean")
t:ok(vt == true,            "true: value is true")

local vf = conf_value("false")
t:ok(type(vf) == "boolean", "false: type is boolean")  -- would fail with and/or idiom
t:ok(vf == false,           "false: value is false")   -- would fail with and/or idiom

-- numbers
local vn = conf_value("3000")
t:ok(type(vn) == "number", "3000: type is number")
t:eq(vn, 3000,             "3000: value is 3000")

local vfloat = conf_value("1.5")
t:ok(type(vfloat) == "number", "1.5: type is number")
t:eq(vfloat, 1.5,              "1.5: value is 1.5")

-- strings
local vs = conf_value("nb4_flat")
t:ok(type(vs) == "string", "nb4_flat: type is string")
t:eq(vs, "nb4_flat",       "nb4_flat: value preserved")

local ve = conf_value("lifetime")
t:eq(ve, "lifetime", "lifetime: value preserved")

return t:summary()
