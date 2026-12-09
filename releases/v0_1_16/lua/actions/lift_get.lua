local input = ...
local ok, config = ctx.config.get()
if not ok then error("Could not read integration configuration: " .. tostring(config)) end
return ctx.script.load("raw").get(input, config)
