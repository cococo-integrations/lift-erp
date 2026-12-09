local t = require("test")
local subject = require("cococo.subject")

-- The orders library is orchestration: what it looks up, what it writes, in
-- which order and with which links. The mapping rules are tested in
-- mapping.test.lua; here a small stand-in mapping keeps the inputs readable.
-- Lines are { orderLineId, key, role ("single"|"parent"|"child"|"unsupported"),
-- parent = key }.

local function stub_mapping(fixture)
  local m = {}
  function m.v(x) return x end
  function m.text(x) if x == nil then return nil end return tostring(x) end
  function m.number(x) return tonumber(x) end
  function m.config(raw) return { productCodeLabel = nil, kitMode = fixture.kitMode or "group" } end
  function m.steps() return {} end
  function m.checksum(text) return text end
  function m.fingerprint(header, extra) return tostring(header.version or 1) .. "#" .. extra end
  function m.structure(lines)
    local entries, byKey = {}, {}
    for _, line in ipairs(lines) do
      local entry = { line = line, id = line.orderLineId, key = line.key, label = tostring(line.key), role = line.role }
      entries[#entries + 1] = entry
      byKey[line.key] = entry
    end
    for _, entry in ipairs(entries) do
      if entry.role == "child" then
        entry.parent = byKey[entry.line.parent]
        entry.parent.children = entry.parent.children or {}
        entry.parent.children[#entry.parent.children + 1] = entry
      end
    end
    return entries
  end
  function m.kit_mode(entry, cfg) return cfg.kitMode end
  function m.has_job(entry, cfg, routed, mode)
    if entry.role == "child" then return mode ~= "assembly" end
    if entry.role == "parent" then return mode == "assembly" or routed end
    return entry.role == "single"
  end
  function m.component_kind() return "COVER" end
  function m.product_name(line) return "Product " .. tostring(line.orderLineId) end
  function m.route(machineRows)
    local route = {}
    for _, row in ipairs(machineRows or {}) do route[#route + 1] = { step = { id = row.stepId, number = row.stepId }, kind = "PRINTING" } end
    return route
  end
  function m.progress(stop, quantity, lineStep, lots) return { status = lots and "RUNNING" or "PENDING", atStep = 0, done = 0 } end
  function m.order_input(header, entries, steps, cfg, ids) return { id = ids.orderId, externalId = tostring(header.headerId), customerId = ids.customerId } end
  function m.order_line_input(entry, cfg, ids) return { id = ids.lineId, orderId = ids.orderId, lineNumber = entry.key, jobId = ids.jobId } end
  function m.job_input(header, entry, steps, cfg, ids) return { id = ids.jobId, externalId = tostring(entry.id), jobGroupId = ids.jobGroupId } end
  function m.component_input(entry, cfg, ids, kind) return { id = ids.componentId, jobId = ids.jobId, externalId = ids.componentExternalId, kind = kind } end
  function m.operation_input(entry, stop, progress, ids)
    return { id = ids.operationId, jobId = ids.jobId, componentId = ids.componentId,
      externalId = tostring(entry.id) .. ":" .. tostring(stop.step.id), status = progress.status }
  end
  return m
end

local function load(orders, options)
  options = options or {}
  local fixture = {
    stored = {}, writes = {}, lookups = {}, kitMode = options.kitMode,
    customers = options.customers or { ["700"] = "cus_700" }, existing = options.existing or {},
    groups = options.groups or {}, failField = options.failField, machines = options.machines or {},
    filters = {}, machineCalls = 0, rangeCalls = {}, lookupCalls = 0, writeCalls = {},
    rangeLimit = options.rangeLimit,
  }
  local nextId = 0
  local sync = {
    timing = { calls = 0, ms = 0 },
    get_state = function(key) return fixture.stored[key] or {} end,
    put_state = function(key, value) fixture.stored[key] = value end,
    budget = function() return function() return false end end,
    batch_size = function(default, opts) return opts and opts.batch or default end,
    lookup_many = function(wanted)
      fixture.lookupCalls = fixture.lookupCalls + 1
      local ids = {}
      for _, want in ipairs(wanted) do
        fixture.lookups[#fixture.lookups + 1] = want.field .. ":" .. want.externalId
        if want.field == "getCustomerBy" then ids[want.alias] = fixture.customers[want.externalId]
        else ids[want.alias] = fixture.existing[want.field .. ":" .. want.externalId] end
      end
      return ids
    end,
    write_many = function(writes)
      if #writes > 0 then fixture.writeCalls[#fixture.writeCalls + 1] = writes[1].field .. "x" .. tostring(#writes) end
      local ids, failed = {}, 0
      for _, write in ipairs(writes) do
        if write.field == fixture.failField then
          failed = failed + 1
        else
          nextId = nextId + 1
          local id = write.input.id or (write.field .. "_" .. tostring(nextId))
          fixture.writes[#fixture.writes + 1] = { field = write.field, input = write.input, id = id }
          ids[write.alias] = id
        end
      end
      return ids, failed
    end,
    lookup_by = function(field, argument, argType, values, selection)
      if #values == 0 then return {} end
      fixture.lookupCalls = fixture.lookupCalls + 1
      local results = {}
      for _, value in ipairs(values) do
        fixture.lookups[#fixture.lookups + 1] = field .. ":" .. value
        if field == "getOrder" then
          results[value] = { orderLines = options.orderLines or {} }
        else
          local id = field == "getCustomerBy" and fixture.customers[value] or fixture.existing[field .. ":" .. value]
          if id ~= nil then results[value] = { id = id } end
        end
      end
      return results
    end,
    query = function(document, variables)
      if string.find(document, "listJobGroups") then
        local edges = {}
        for tag, id in pairs(fixture.groups) do edges[#edges + 1] = { node = { id = id, tags = { tag } } } end
        return { listJobGroups = { edges = edges } }, nil
      end
      return { getOrder = { orderLines = options.orderLines or {} } }, nil
    end,
  }
  function sync.prefetch_ids(field, values, cache)
    local missing, seen = {}, {}
    for _, value in ipairs(values or {}) do
      local key = tostring(value)
      if cache[key] == nil and not seen[key] then
        seen[key] = true
        missing[#missing + 1] = key
      end
    end
    if #missing == 0 then return end
    local found = sync.lookup_by(field, "externalId", "String", missing, "id")
    for _, key in ipairs(missing) do cache[key] = (found[key] and found[key].id) or "" end
  end
  function sync.cached_id(field, externalId, cache)
    if externalId == nil then return nil end
    local key = tostring(externalId)
    if cache[key] == nil then sync.prefetch_ids(field, { key }, cache) end
    if cache[key] == "" then return nil end
    return cache[key]
  end
  local lift = {
    timing = { calls = 0, ms = 0 },
    steps = function() return {} end,
    order_machines_range = function(fromDay, toDay, maxCalls)
      fixture.rangeCalls[#fixture.rangeCalls + 1] = { from = fromDay, to = toDay, max = maxCalls }
      if fixture.rangeLimit ~= nil and maxCalls < fixture.rangeLimit then return nil end
      local byOrder = {}
      for orderNumber, rows in pairs(fixture.machines) do byOrder[orderNumber] = rows end
      return byOrder
    end,
    order_headers = function(filter, offset, size)
      fixture.filters[#fixture.filters + 1] = filter
      local list = orders
      if filter.headerId ~= nil or filter.orderNumber ~= nil then
        list = {}
        for _, order in ipairs(orders) do
          if tostring(order.headerId) == tostring(filter.headerId) or order.orderNumber == filter.orderNumber then list[1] = order end
        end
      end
      local page = {}
      for i = offset + 1, math.min(offset + size, #list) do page[#page + 1] = list[i] end
      local body = { orders = page, hasMore = offset + size < #list }
      if filter.includeTotalCount then body.totalCount = #list end
      return body
    end,
    order_machines = function(orderNumber)
      fixture.machineCalls = fixture.machineCalls + 1
      return fixture.machines[orderNumber] or {}
    end,
  }
  local mapping = stub_mapping(fixture)
  t.mock.host("ctx.script.load"):using(function(name)
    if name == "sync" then return sync end
    if name == "lift" then return lift end
    return mapping
  end)
  t.mock.host("ctx.config.get"):returns(true, "")
  t.mock.host("ctx.log.info"):returns(nil)
  t.mock.host("ctx.log.warn"):returns(nil)
  return subject.load(), fixture
end

local function order(headerId, lines, extra)
  local result = { headerId = headerId, orderNumber = "D" .. tostring(headerId), customer = 700,
    creationDate = "2026-12-04", lastUpdateDate = "2026-12-05", orderLines = lines }
  for k, v in pairs(extra or {}) do result[k] = v end
  return result
end

local function line(id, key, role, parent)
  return { orderLineId = id, key = key, role = role, parent = parent, quantity = 1 }
end

local function fields(fixture)
  local list = {}
  for _, write in ipairs(fixture.writes) do list[#list + 1] = write.field end
  return table.concat(list, ",")
end

local function written(fixture, field)
  local list = {}
  for _, write in ipairs(fixture.writes) do if write.field == field then list[#list + 1] = write end end
  return list
end

t.it("writes order, job, component, operations and the linked order line for a plain line", function()
  local orders, fixture = load({}, { machines = { D1 = { { orderLineId = 11, stepId = 1005 }, { orderLineId = 11, stepId = 1043 } } } })
  local outcome, counts = orders.write_order(orders.context(nil), order(1, { line(11, 100, "single") }), nil)
  t.expect(outcome):eq("written")
  t.expect(fields(fixture)):eq("upsertOrder,upsertJob,upsertComponent,upsertOperation,upsertOperation,upsertOrderLine")
  local job = written(fixture, "upsertJob")[1]
  local component = written(fixture, "upsertComponent")[1]
  t.expect(component.input.externalId):eq("11:main")
  t.expect(component.input.kind):eq("MAIN")
  t.expect(component.input.jobId):eq(job.id)
  local operation = written(fixture, "upsertOperation")[2]
  t.expect(operation.input.externalId):eq("11:1043")
  t.expect(operation.input.componentId):eq(component.id)
  t.expect(written(fixture, "upsertOrderLine")[1].input.jobId):eq(job.id)
  t.expect(counts.jobs):eq(1)
  t.expect(counts.operations):eq(2)
  t.expect(counts.lines):eq(1)
  t.expect(fixture.stored["order:1"].fingerprint ~= nil):eq(true)
end)

t.it("reuses existing records by externalId and order lines by line number", function()
  local orders, fixture = load({}, {
    existing = { ["getOrderBy:1"] = "ord_1", ["getJobBy:11"] = "job_11", ["getComponentBy:11:main"] = "cmp_11" },
    orderLines = { { id = "ol_100", lineNumber = 100 } },
  })
  orders.write_order(orders.context(nil), order(1, { line(11, 100, "single") }), nil)
  t.expect(written(fixture, "upsertOrder")[1].id):eq("ord_1")
  t.expect(written(fixture, "upsertJob")[1].id):eq("job_11")
  t.expect(written(fixture, "upsertComponent")[1].id):eq("cmp_11")
  t.expect(written(fixture, "upsertOrderLine")[1].id):eq("ol_100")
end)

t.it("skips an order whose fingerprint is unchanged, unless forced", function()
  local orders, fixture = load({})
  local run = orders.context(nil)
  local header = order(1, { line(11, 100, "single") })
  orders.write_order(run, header, nil)
  local before = #fixture.writes
  t.expect(orders.write_order(run, header, nil)):eq("unchanged")
  t.expect(#fixture.writes):eq(before)
  t.expect(orders.write_order(run, header, { force = true })):eq("written")
  t.expect(#fixture.writes > before):eq(true)
end)

t.it("re-writes an order when its dashboard lots change", function()
  local orders, fixture = load({})
  local run = orders.context(nil)
  local header = order(1, { line(11, 100, "single") })
  orders.write_order(run, header, nil)
  fixture.stored["lots:D1"] = { lines = { ["11"] = { { jobLineId = 5, stepId = 1005, quantity = 1 } } } }
  t.expect(orders.write_order(run, header, nil)):eq("written")
end)

t.it("waits for the customer before writing anything", function()
  local orders, fixture = load({}, { customers = {} })
  t.expect(orders.write_order(orders.context(nil), order(1, { line(11, 100, "single") }), nil)):eq("no_customer")
  t.expect(#fixture.writes):eq(0)
  t.expect(fixture.stored["order:1"]):is_nil()
end)

t.it("groups a kit's jobs and keeps an unrouted kit parent as an order line only", function()
  local orders, fixture = load({})
  local header = order(1, { line(10, 100, "parent"), line(11, 101, "child", 100), line(12, 102, "child", 100) })
  t.expect(orders.write_order(orders.context(nil), header, nil)):eq("written")
  local groups = written(fixture, "createJobGroup")
  t.expect(#groups):eq(1)
  t.expect(groups[1].input.tags[2]):eq("lift:kit:10")
  local jobs = written(fixture, "upsertJob")
  t.expect(#jobs):eq(2)
  t.expect(jobs[1].input.externalId):eq("11")
  t.expect(jobs[1].input.jobGroupId):eq(groups[1].id)
  t.expect(jobs[2].input.jobGroupId):eq(groups[1].id)
  local lines = written(fixture, "upsertOrderLine")
  t.expect(#lines):eq(3)
  local parent = nil
  for _, l in ipairs(lines) do if l.input.lineNumber == 100 then parent = l end end
  t.expect(parent ~= nil):eq(true)
  t.expect(parent.input.jobId):is_nil()
end)

t.it("makes a routed kit parent a job of its own in the group", function()
  local orders, fixture = load({}, { machines = { D1 = { { orderLineId = 10, stepId = 1005 } } } })
  orders.write_order(orders.context(nil), order(1, { line(10, 100, "parent"), line(11, 101, "child", 100) }), nil)
  local jobs = written(fixture, "upsertJob")
  t.expect(#jobs):eq(2)
  t.expect(jobs[1].input.externalId):eq("10")
end)

t.it("finds an existing kit group by its tag instead of creating another", function()
  local orders, fixture = load({}, { groups = { ["lift:kit:10"] = "grp_10" } })
  orders.write_order(orders.context(nil), order(1, { line(10, 100, "parent"), line(11, 101, "child", 100) }), nil)
  t.expect(#written(fixture, "createJobGroup")):eq(0)
  t.expect(written(fixture, "upsertJob")[1].input.jobGroupId):eq("grp_10")
end)

t.it("makes an assembly kit one job whose children are its components", function()
  local orders, fixture = load({}, { kitMode = "assembly" })
  local header = order(1, { line(10, 100, "parent"), line(11, 101, "child", 100), line(12, 102, "child", 100) })
  t.expect(orders.write_order(orders.context(nil), header, nil)):eq("written")
  t.expect(#written(fixture, "createJobGroup")):eq(0)
  local jobs = written(fixture, "upsertJob")
  t.expect(#jobs):eq(1)
  t.expect(jobs[1].input.externalId):eq("10")
  local components = written(fixture, "upsertComponent")
  t.expect(#components):eq(3)
  t.expect(components[1].input.externalId):eq("10:main")
  t.expect(components[2].input.externalId):eq("11")
  t.expect(components[2].input.kind):eq("COVER")
  local lines = written(fixture, "upsertOrderLine")
  t.expect(#lines):eq(3)
  for _, orderLine in ipairs(lines) do t.expect(orderLine.input.jobId):eq(jobs[1].id) end
end)

t.it("keeps an unplaceable line as an order line without a job", function()
  local orders, fixture = load({})
  orders.write_order(orders.context(nil), order(1, { line(11, 101, "unsupported") }), nil)
  t.expect(fields(fixture)):eq("upsertOrder,upsertOrderLine")
end)

t.it("does not store a fingerprint when a write fails, so the order is retried", function()
  local orders, fixture = load({}, { failField = "upsertComponent" })
  t.expect(orders.write_order(orders.context(nil), order(1, { line(11, 100, "single") }), nil)):eq("failed")
  t.expect(fixture.stored["order:1"]):is_nil()
end)

t.it("walks a window by offset, then moves the cursor to the newest date seen", function()
  local list = {
    order(1, { line(11, 100, "single") }, { lastUpdateDate = "2026-12-03" }),
    order(2, { line(21, 100, "single") }, { lastUpdateDate = "2026-12-06" }),
    order(3, { line(31, 100, "single") }, { lastUpdateDate = "2026-12-05" }),
  }
  local orders, fixture = load(list)
  local first = orders.run({ batch = 2 }, nil)
  t.expect(first.windowDone):is_nil()
  t.expect(fixture.stored["sync:orders"].offset):eq(2)
  t.expect(fixture.stored["sync:orders"].newest):eq("2026-12-06")
  local second = orders.run({ batch = 2 }, nil)
  t.expect(second.windowDone):eq(true)
  t.expect(fixture.stored["sync:orders"].cursor):eq("2026-12-06")
  t.expect(fixture.stored["sync:orders"].offset):is_nil()
  orders.run({ batch = 2 }, nil)
  -- The next window overlaps by a day: Lift's update dates have no time.
  t.expect(fixture.filters[#fixture.filters].orderLastUpdateFrom):eq("2026-12-05")
end)

t.it("retries orders whose customer was missing, first thing on the next run", function()
  local orders, fixture = load({ order(1, { line(11, 100, "single") }) }, { customers = {} })
  local result = orders.run(nil, nil)
  t.expect(result.no_customer):eq(1)
  t.expect(fixture.stored["sync:orders"].retry[1]):eq("1")
  fixture.customers["700"] = "cus_700"
  local again = orders.run(nil, nil)
  t.expect(again.retried):eq(1)
  t.expect(fixture.filters[2].headerId):eq(1)
  t.expect(#fixture.stored["sync:orders"].retry):eq(0)
end)

t.it("syncs one order by number on demand", function()
  local orders = load({ order(1, { line(11, 100, "single") }) })
  local result = orders.run_one({ orderNumber = "D1" }, nil)
  t.expect(result.outcome):eq("written")
  t.expect(result.jobs):eq(1)
  t.expect(orders.run_one({ orderNumber = "D9" }, nil).outcome):eq("missing")
end)

t.it("steps a Lift date back one day across month and leap-year ends", function()
  local orders = load({})
  t.expect(orders.day_before("2026-12-08")):eq("2026-12-07")
  t.expect(orders.day_before("2026-03-01")):eq("2026-02-28")
  t.expect(orders.day_before("2028-03-01")):eq("2028-02-29")
  t.expect(orders.day_before("2027-01-01")):eq("2026-12-31")
end)

t.it("writes an order in a fixed number of requests, however many lines it has", function()
  local lines, machines = {}, {}
  for i = 1, 20 do
    lines[i] = line(100 + i, i * 100, "single")
    machines[#machines + 1] = { orderLineId = 100 + i, stepId = 1005 }
    machines[#machines + 1] = { orderLineId = 100 + i, stepId = 1043 }
  end
  local orders, fixture = load({ order(1, lines) }, { machines = { D1 = machines } })
  local result = orders.run(nil, nil)
  t.expect(result.written):eq(1)
  t.expect(result.jobs):eq(20)
  t.expect(result.operations):eq(40)
  t.expect(result.lines):eq(20)
  t.expect(table.concat(fixture.writeCalls, ",")):eq("upsertOrderx1,upsertJobx20,upsertComponentx20,upsertOperationx40,upsertOrderLinex20")
end)

t.it("looks up a whole page in one batch per kind of record, however many orders it has", function()
  local function page(n)
    local list, machines = {}, {}
    for o = 1, n do
      local lines = {}
      for i = 1, 5 do
        local id = o * 100 + i
        lines[i] = line(id, i * 100, "single")
        machines["D" .. o] = machines["D" .. o] or {}
        local rows = machines["D" .. o]
        rows[#rows + 1] = { orderLineId = id, stepId = 1005, orderNumber = "D" .. o }
      end
      list[o] = order(o, lines)
    end
    return list, machines
  end
  local one, oneMachines = page(1)
  local orders1, f1 = load(one, { machines = oneMachines })
  orders1.run(nil, nil)
  local many, manyMachines = page(10)
  local orders10, f10 = load(many, { machines = manyMachines })
  local result = orders10.run(nil, nil)
  t.expect(result.written):eq(10)
  -- customers, orders, jobs, components, operations: one request each.
  t.expect(f1.lookupCalls):eq(5)
  t.expect(f10.lookupCalls):eq(5)
end)

t.it("reads the existing lines of every known order on a page in one request", function()
  local list = { order(1, { line(11, 100, "single") }), order(2, { line(21, 100, "single") }) }
  local orders, fixture = load(list, {
    existing = { ["getOrderBy:1"] = "ord_1", ["getOrderBy:2"] = "ord_2" },
    orderLines = { { id = "ol_100", lineNumber = 100 } },
  })
  orders.run(nil, nil)
  -- customers, orders, jobs, components, and both orders' lines (no routes,
  -- so no operations).
  t.expect(fixture.lookupCalls):eq(5)
  local lineQueries = 0
  for _, l in ipairs(fixture.lookups) do if string.sub(l, 1, 9) == "getOrder:" then lineQueries = lineQueries + 1 end end
  t.expect(lineQueries):eq(2)
  local lines = written(fixture, "upsertOrderLine")
  t.expect(lines[1].id):eq("ol_100")
  t.expect(lines[2].id):eq("ol_100")
end)

t.it("makes neither a job nor an order line of a line with quantity 0", function()
  local empty = line(12, 200, "single")
  empty.quantity = 0
  local orders, fixture = load({})
  local outcome, counts = orders.write_order(orders.context(nil), order(1, { line(11, 100, "single"), empty }), nil)
  t.expect(outcome):eq("written")
  t.expect(counts.jobs):eq(1)
  t.expect(counts.lines):eq(1)
  t.expect(#written(fixture, "upsertOrderLine")):eq(1)
end)

t.it("reads order-machines once for a page's creation-date window", function()
  local list = {
    order(1, { line(11, 100, "single") }, { creationDate = "2026-12-01" }),
    order(2, { line(21, 100, "single") }, { creationDate = "2026-12-04" }),
  }
  local orders, fixture = load(list, { machines = { D1 = { { orderLineId = 11, stepId = 1005 } } } })
  orders.run(nil, nil)
  t.expect(#fixture.rangeCalls):eq(1)
  t.expect(fixture.rangeCalls[1].from):eq("2026-12-01")
  t.expect(fixture.rangeCalls[1].to):eq("2026-12-04")
  t.expect(fixture.machineCalls):eq(0)
  t.expect(#written(fixture, "upsertOperation")):eq(1)
end)

t.it("splits a page into windows of at most 365 days", function()
  local orders = load({})
  local list = {
    order(1, {}, { creationDate = "2025-01-10" }),
    order(2, {}, { creationDate = "2025-06-01" }),
    order(3, {}, { creationDate = "2026-12-04" }),
  }
  local orders2, fixture = load(list)
  orders2.page_machines(list)
  t.expect(#fixture.rangeCalls):eq(2)
  t.expect(fixture.rangeCalls[1].to):eq("2025-06-01")
  t.expect(fixture.rangeCalls[2].from):eq("2026-12-04")
  t.expect(orders.day_number("1970-01-01")):eq(0)
  t.expect(orders.day_number("2026-12-08") - orders.day_number("2025-12-08")):eq(365)
end)

t.it("falls back to reading an order's machines on its own when its window is too big", function()
  local list = { order(1, { line(11, 100, "single") }), order(2, { line(21, 100, "single") }) }
  local orders, fixture = load(list, { rangeLimit = 99, machines = { D1 = { { orderLineId = 11, stepId = 1005 } } } })
  orders.run(nil, nil)
  t.expect(#fixture.rangeCalls):eq(1)
  t.expect(fixture.machineCalls):eq(2)
  t.expect(#written(fixture, "upsertOperation")):eq(1)
end)

t.it("reads the routes of all retried orders at once", function()
  local list = { order(1, { line(11, 100, "single") }), order(2, { line(21, 100, "single") }), order(3, { line(31, 100, "single") }) }
  local orders, fixture = load({}, { customers = {} })
  fixture.stored["sync:orders"] = { retry = { "1", "2", "3" } }
  -- Lift now has the orders, and Cococo the customer.
  local orders2, fixture2 = load(list)
  fixture2.stored["sync:orders"] = { retry = { "1", "2", "3" } }
  local result = orders2.run({ batch = 1 }, nil)
  t.expect(result.retried):eq(3)
  t.expect(fixture2.machineCalls):eq(0)
  -- One read for the retried orders; on the page they are then unchanged.
  t.expect(#fixture2.rangeCalls):eq(1)
  t.expect(#fixture2.stored["sync:orders"].retry):eq(0)
end)

t.it("reports how far the walk has come, then that it is up to date", function()
  local list = { order(1, { line(11, 100, "single") }), order(2, { line(21, 100, "single") }), order(3, { line(31, 100, "single") }) }
  local orders, fixture = load(list)
  local first = orders.run({ batch = 2 }, nil)
  t.expect(fixture.filters[1].includeTotalCount):eq(true)
  t.expect(first.progress.done):eq(2)
  t.expect(first.progress.total):eq(3)
  t.expect(orders.progress_text(first)):eq("progress 2/3 (66.7%) · ")
  local second = orders.run({ batch = 2 }, nil)
  t.expect(second.windowDone):eq(true)
  t.expect(orders.progress_text(second)):eq("up to date · ")
  t.expect(orders.progress_text({})):eq("")
end)

t.it("summarises a run's time in one line: Lift per endpoint, Cococo, and our processing", function()
  local orders = load({})
  local text = orders.timing_text({
    totalMs = 47900,
    lift = { calls = 3, ms = 900, maxMs = 500, endpoints = {
      ["order-headers"] = { calls = 2, ms = 800, maxMs = 500 },
      steps = { calls = 1, ms = 100, maxMs = 100 },
    } },
    cococo = { calls = 10, ms = 750, maxMs = 200 },
    processingMs = 46250,
  })
  t.expect(text):eq("47.9s total · lift 3 calls 900ms (avg 300, max 500; order-headers 2×avg 400ms max 500ms, steps 1×avg 100ms max 100ms) · cococo 10 calls 750ms (avg 75, max 200) · processing 46250ms")
end)
