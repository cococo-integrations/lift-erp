local t = require("test")
local subject = require("cococo.subject")

local function load()
  local runs = {}
  t.mock.host("ctx.script.load"):using(function(name)
    return { STATE_KEY = "sync:" .. name, run = function(options)
      runs[#runs + 1] = name
      return { ran = name }
    end }
  end)
  t.mock.host("ctx.log.info"):returns(nil)
  return subject.load(), runs
end

t.it("skips a timer the instance configuration has not enabled", function()
  local handlers, runs = load()
  t.expect(handlers.timer("sync_customers", {})):is_nil()
  t.expect(#runs):eq(0)
end)

t.it("runs an enabled timer and a command regardless of switches", function()
  local handlers, runs = load()
  handlers.timer("sync_contacts", { scheduleContacts = true })
  handlers.command("sync_customers", nil)
  t.expect(runs[1]):eq("contacts")
  t.expect(runs[2]):eq("customers")
end)

t.it("passes the instance configuration to an enabled order timer", function()
  local received
  t.mock.host("ctx.script.load"):using(function(name)
    return { run = function(options, config) received = { name = name, config = config } return {} end }
  end)
  t.mock.host("ctx.log.info"):returns(nil)
  local handlers = subject.load()
  t.expect(handlers.timer("sync_orders", { scheduleOrders = false })):is_nil()
  handlers.timer("sync_progress", { scheduleProgress = true, mapping = "{}" })
  t.expect(received.name):eq("progress")
  t.expect(received.config.mapping):eq("{}")
end)

t.it("syncs one order by number through the orders library", function()
  local called
  t.mock.host("ctx.script.load"):using(function(name)
    return { run_one = function(input) called = { name = name, input = input } return {} end }
  end)
  local handlers = subject.load()
  handlers.command("sync_order", { orderNumber = "D0004863" })
  t.expect(called.name):eq("orders")
  t.expect(called.input.orderNumber):eq("D0004863")
end)
