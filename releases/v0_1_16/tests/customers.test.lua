local t = require("test")
local subject = require("cococo.subject")

-- Loads the customers library against a fake Lift list (already newest-first)
-- and an in-memory state store.
local function load(rows, state)
  local fixture = { state = state or {}, written = {}, failOn = nil, contactCalls = 0, pages = 0 }
  local function sync_lookup() return nil end
  local sync = {
    present = function(value)
      if type(value) ~= "string" then return value end
      if string.trim(value) == "" then return nil end
      return string.trim(value)
    end,
    email = function(value)
      if type(value) == "string" and string.match(string.trim(value), "^[^@%s]+@[^@%s]+%.[^@%s]+$") then return string.trim(value) end
      return nil
    end,
    prefetch_ids = function(field, values, cache)
      fixture.prefetches = (fixture.prefetches or 0) + 1
      for _, value in ipairs(values) do cache[value] = sync_lookup(field, value) or "" end
    end,
    cached_id = function(field, externalId, cache)
      local id = cache[tostring(externalId)]
      if id == nil then id = sync_lookup(field, tostring(externalId)) or "" end
      if id == "" then return nil end
      return id
    end,
    upsert = function(document, field, recordField, input)
      if fixture.failOn == input.externalId then return nil end
      fixture.written[#fixture.written + 1] = input.externalId
      return "cus_" .. input.externalId
    end,
    get_state = function() return fixture.state end,
    put_state = function(key, value) fixture.state = value end,
    budget = function() return function() return false end end,
    batch_size = function(default, options) return options and options.batch or default end,
  }
  local lift = { customers_page = function(offset, size)
    fixture.pages = fixture.pages + 1
    local page = {}
    for i = offset + 1, math.min(offset + size, #rows) do page[#page + 1] = rows[i] end
    return { customers = page, hasMore = offset + size < #rows }
  end }
  local contacts = { sync_customer = function()
    fixture.contactCalls = fixture.contactCalls + 1
    return true, { written = 1 }
  end }
  t.mock.host("ctx.script.load"):using(function(name)
    if name == "sync" then return sync end
    if name == "lift" then return lift end
    return contacts
  end)
  t.mock.host("ctx.log.info"):returns(nil)
  t.mock.host("ctx.log.warn"):returns(nil)
  return subject.load(), fixture
end

local ROWS = {
  { customerId = 3, customerName = "C", lastUpdateDate = "2026-05-03T10:00:00" },
  { customerId = 2, customerName = "B", lastUpdateDate = "2026-05-02T10:00:00" },
  { customerId = 1, customerName = "A", lastUpdateDate = "2026-05-01T10:00:00" },
}

t.it("maps name fallbacks, invoice email, credit limit and credit hold", function()
  local customers = load({})
  local input = customers.build_input({ customerId = 9, customerName = " ", customerNumber = "ACME-9",
    defaultInvoiceAddress = "billing@example.com", creditLimit = 2500, creditHold = "Y" }, "cus_x")
  t.expect(input.id):eq("cus_x")
  t.expect(input.externalId):eq("9")
  t.expect(input.name):eq("ACME-9")
  t.expect(input.email):eq("billing@example.com")
  t.expect(input.creditLimit):eq(2500)
  t.expect(input.isCreditHold):eq(true)
  local plain = customers.build_input({ customerId = 10, defaultInvoiceAddress = "12 High Street", creditHold = "NNO" }, nil)
  t.expect(plain.name):eq("Customer 10")
  t.expect(plain.email):is_nil()
  t.expect(plain.isCreditHold):is_nil()
end)

t.it("backfills a page per run and keeps the mark taken at the start", function()
  local customers, fixture = load(ROWS)
  local first = customers.run({ batch = 2 })
  t.expect(first.mode):eq("backfill")
  t.expect(first.done):eq(false)
  t.expect(fixture.state.backfillOffset):eq(2)
  t.expect(fixture.state.backfillMark):eq("2026-05-03T10:00:00")
  local second = customers.run({ batch = 2 })
  t.expect(second.done):eq(true)
  t.expect(fixture.state.cursor):eq("2026-05-03T10:00:00")
  t.expect(fixture.state.backfillOffset):is_nil()
  t.expect(#fixture.written):eq(3)
  t.expect(fixture.contactCalls):eq(3)
end)

t.it("holds the backfill offset at a customer whose write fails", function()
  local customers, fixture = load(ROWS)
  fixture.failOn = "2"
  local result = customers.run(nil)
  t.expect(result.processed):eq(1)
  t.expect(result.stoppedAt):eq(2)
  t.expect(fixture.state.backfillOffset):eq(1)
end)

t.it("incrementally writes only customers at or after the mark, oldest first", function()
  local customers, fixture = load(ROWS, { cursor = "2026-05-02T10:00:00", atCursor = { "2" } })
  local result = customers.run(nil)
  t.expect(result.mode):eq("incremental")
  t.expect(#fixture.written):eq(1)
  t.expect(fixture.written[1]):eq("3")
  t.expect(fixture.state.cursor):eq("2026-05-03T10:00:00")
  t.expect(fixture.state.atCursor[1]):eq("3")
end)

t.it("writes nothing and keeps its state when nothing changed", function()
  local customers, fixture = load(ROWS, { cursor = "2026-05-03T10:00:00", atCursor = { "3" } })
  local result = customers.run(nil)
  t.expect(result.processed):eq(0)
  t.expect(#fixture.written):eq(0)
  t.expect(fixture.state.cursor):eq("2026-05-03T10:00:00")
end)

t.it("leaves the mark before a failed incremental write so it is retried", function()
  local customers, fixture = load(ROWS, { cursor = "2026-05-01T10:00:00", atCursor = { "1" } })
  fixture.failOn = "3"
  local result = customers.run(nil)
  t.expect(result.processed):eq(1)
  t.expect(result.stoppedAt):eq(3)
  t.expect(fixture.state.cursor):eq("2026-05-02T10:00:00")
end)

t.it("looks up a page of customers in one batch", function()
  local customers, fixture = load({
    { customerId = 1, customerName = "A", lastUpdateDate = "2026-12-01" },
    { customerId = 2, customerName = "B", lastUpdateDate = "2026-11-01" },
  })
  customers.run({ batch = 50 })
  t.expect(fixture.prefetches):eq(1)
  t.expect(#fixture.written):eq(2)
end)
