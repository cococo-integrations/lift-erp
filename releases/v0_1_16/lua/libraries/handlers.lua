-- Entry points for the manifest's timers and Actions. Their sources hold no
-- logic: each only calls one of these.
--
-- Nothing is read from Lift unless asked to. Timers run only when enabled in
-- the instance configuration (absent means off); every sync can be run by hand
-- as an Action whatever the timer settings.

local M = {}

-- Sync name → library, and the configuration switch that enables its timer.
local SYNCS = {
  sync_customers = { library = "customers", switch = "scheduleCustomers" },
  sync_contacts = { library = "contacts", switch = "scheduleContacts" },
  sync_orders = { library = "orders", switch = "scheduleOrders" },
  sync_progress = { library = "progress", switch = "scheduleProgress" },
}

local NAMES = "sync_customers, sync_contacts, sync_orders or sync_progress"

local function sync_named(name)
  local entry = SYNCS[name or ""]
  if entry == nil then error("lift: no sync named " .. tostring(name) .. "; expected " .. NAMES) end
  return entry
end

function M.timer(name, config)
  local entry = sync_named(name)
  if config[entry.switch] ~= true then
    ctx.log.info("timer " .. name .. " is disabled in the instance configuration; skipping", nil)
    return nil
  end
  return ctx.script.load(entry.library).run(nil, config)
end

function M.command(name, input)
  if name == "sync_status" then
    local status = {}
    for syncName, entry in pairs(SYNCS) do
      status[syncName] = ctx.script.load("sync").get_state(ctx.script.load(entry.library).STATE_KEY, ctx.script.load(entry.library).STATE_SCHEMA)
    end
    return status
  end
  if name == "sync_order" then
    return ctx.script.load("orders").run_one(input, nil)
  end
  if name == "reset_sync" then
    local syncName = type(input) == "table" and input.sync or nil
    local entry = sync_named(syncName)
    local previous = ctx.script.load("sync").reset_state(ctx.script.load(entry.library).STATE_KEY, ctx.script.load(entry.library).STATE_SCHEMA)
    ctx.log.info("sync state reset sync=" .. syncName, nil)
    return { sync = syncName, previous = previous }
  end
  return ctx.script.load(sync_named(name).library).run(input, nil)
end

return M
