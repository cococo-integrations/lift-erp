local t = require("test")
local subject = require("cococo.subject")

-- Loads the progress library against a fake dashboard (stepId → orders), an
-- in-memory store, and a fake orders library that records re-syncs.
local function load(dashboard, options)
  options = options or {}
  local fixture = { stored = options.stored or {}, resynced = {}, reads = 0, failing = options.failing or {} }
  local sync = {
    get_state = function(key) return fixture.stored[key] or {} end,
    put_state = function(key, value) fixture.stored[key] = value end,
    reset_state = function(key) fixture.stored[key] = nil end,
    budget = function()
      local calls = 0
      return function()
        calls = calls + 1
        return options.spentAfter ~= nil and calls > options.spentAfter
      end
    end,
  }
  local lift = {
    dashboard_steps = function()
      local steps = {}
      for stepId, orders in pairs(dashboard) do steps[#steps + 1] = { stepId = stepId, orderCount = #orders } end
      steps[#steps + 1] = { stepId = 1, orderCount = 0 }
      return steps
    end,
    dashboard_orders = function(stepId, offset, size)
      fixture.reads = fixture.reads + 1
      if stepId == 1 then error("an empty step must not be read") end
      return { orders = dashboard[stepId] or {}, hasMore = false }
    end,
  }
  local mapping = {
    v = function(x) return x end,
    text = function(x) if x == nil then return nil end return tostring(x) end,
    number = function(x) return tonumber(x) end,
    checksum = function(text) return text end,
  }
  local orders = {
    LOTS_SCHEMA = "order_lots",
    lots_key = function(orderNumber) return "lots:" .. orderNumber end,
    lots_text = function(lines)
      local parts = {}
      for lineId, lots in pairs(lines) do
        for _, lot in ipairs(lots) do parts[#parts + 1] = lineId .. ":" .. lot.jobLineId .. ":" .. lot.stepId .. ":" .. lot.quantity end
      end
      table.sort(parts)
      return table.concat(parts, ";")
    end,
    context = function() return {} end,
    timing = function() return {} end,
    timing_text = function() return "" end,
    sync_one = function(run, filter)
      fixture.resynced[#fixture.resynced + 1] = filter.orderNumber
      if fixture.failing[filter.orderNumber] then return "failed" end
      return "written"
    end,
  }
  t.mock.host("ctx.script.load"):using(function(name)
    if name == "sync" then return sync end
    if name == "lift" then return lift end
    if name == "mapping" then return mapping end
    return orders
  end)
  t.mock.host("ctx.log.info"):returns(nil)
  t.mock.host("ctx.log.warn"):returns(nil)
  return subject.load(), fixture
end

local function dline(orderLineId, jobLineId, stepId, qty, timer)
  return { jobLineId = jobLineId, jobId = 900 + jobLineId, stepId = stepId, orderLineId = orderLineId,
    mfgQty = qty, timerStarted = timer == true, machineId = 524, machineName = "5M A" }
end

-- D1 line 11 split over two steps; D2 line 21 at Print.
local DASHBOARD = {
  [1004] = { { orderNumber = "D1", lines = { dline(11, 1, 1004, 4) } } },
  [1005] = {
    { orderNumber = "D1", lines = { dline(11, 2, 1005, 6, true) } },
    { orderNumber = "D2", lines = { dline(21, 3, 1005, 1) } },
  },
}

t.it("stores each order's lots and re-syncs every order on a first sweep", function()
  local progress, fixture = load(DASHBOARD)
  local result = progress.run(nil, nil)
  t.expect(result.swept):eq(true)
  t.expect(result.onBoard):eq(2)
  t.expect(result.changed):eq(2)
  t.expect(table.concat(fixture.resynced, ",")):eq("D1,D2")
  local lots = fixture.stored["lots:D1"].lines["11"]
  t.expect(#lots):eq(2)
  t.expect(fixture.stored["sync:progress"].onBoard.D2 ~= nil):eq(true)
  t.expect(#fixture.stored["sync:progress"].pending):eq(0)
end)

t.it("re-syncs only orders whose lots moved, appeared or left", function()
  local progress, fixture = load(DASHBOARD)
  progress.run(nil, nil)
  fixture.resynced = {}
  -- D1 moves on; D2 leaves the dashboard; D3 arrives.
  local DASHBOARD_NEXT = {
    [1005] = { { orderNumber = "D1", lines = { dline(11, 2, 1005, 6, true) } } },
    [1043] = { { orderNumber = "D1", lines = { dline(11, 1, 1043, 4) } }, { orderNumber = "D3", lines = { dline(31, 4, 1043, 2) } } },
  }
  local next, nextFixture = load(DASHBOARD_NEXT, { stored = fixture.stored })
  local result = next.run(nil, nil)
  t.expect(result.changed):eq(3)
  t.expect(table.concat(nextFixture.resynced, ",")):eq("D1,D2,D3")
  t.expect(nextFixture.stored["lots:D2"]):is_nil()
  local unchanged, last = load(DASHBOARD_NEXT, { stored = nextFixture.stored })
  t.expect(unchanged.run(nil, nil).changed):eq(0)
  t.expect(#last.resynced):eq(0)
end)

t.it("keeps orders that fail to re-sync pending for the next run", function()
  local progress, fixture = load(DASHBOARD, { failing = { D2 = true } })
  local result = progress.run(nil, nil)
  t.expect(result.failed):eq(1)
  t.expect(fixture.stored["sync:progress"].pending[1]):eq("D2")
  local again, next = load(DASHBOARD, { stored = fixture.stored })
  again.run(nil, nil)
  t.expect(table.concat(next.resynced, ",")):eq("D2")
end)

t.it("stores nothing from a sweep that ran out of time", function()
  local progress, fixture = load(DASHBOARD, { spentAfter = 1 })
  local result = progress.run(nil, nil)
  t.expect(result.swept):eq(false)
  t.expect(fixture.stored["lots:D1"]):is_nil()
  t.expect(#fixture.resynced):eq(0)
end)

t.it("counts a lot listed under two steps once", function()
  local progress = load({})
  local board, seen = {}, {}
  progress.collect(board, seen, { { orderNumber = "D1", lines = { dline(11, 1, 1004, 4) } } })
  progress.collect(board, seen, { { orderNumber = "D1", lines = { dline(11, 1, 1004, 4) } } })
  t.expect(#board.D1["11"]):eq(1)
  t.expect(board.D1["11"][1].quantity):eq(4)
  t.expect(board.D1["11"][1].machine):eq("5M A")
end)
