-- Lift orders → Cococo orders, order lines, job groups, jobs, components and
-- operations. The rules live in mapping.lua; this library reads Lift, looks up
-- what Cococo already has (by externalId) and writes.
--
-- Reading: order-headers filtered by orderLastUpdateFrom. Lift reports the
-- last update as a date only and does not sort, so each run pages through the
-- orders changed since the stored date, and the next window starts one day
-- before the newest date seen. Re-reading is cheap: an order whose mapped
-- content (and dashboard lots, and mapping configuration) is unchanged since
-- its last write is skipped by fingerprint.
--
-- An order whose customer is not in Cococo yet, or whose write fails, is kept
-- on a retry list and tried again at the start of later runs.
--
-- Operation progress comes from the dashboard lots the progress sync stores
-- per order (progress.lua); a line that is not on the dashboard is settled
-- from its own Lift step.

local sync = ctx.script.load("sync")
local lift = ctx.script.load("lift")
local mapping = ctx.script.load("mapping")

local M = {}

M.STATE_KEY = "sync:orders"
M.STATE_SCHEMA = "orders_state"
M.FINGERPRINT_SCHEMA = "order_fingerprint"
M.LOTS_SCHEMA = "order_lots"

local PAGE = 25
local MAX_RETRY = 500

local ORDER_LINES_QUERY = "query OrderLines($id: OrderID!) { getOrder(id: $id) { orderLines { id lineNumber } } }"
local JOB_GROUPS_QUERY = "query JobGroups($orderId: OrderID) { listJobGroups(orderId: $orderId, first: 100) { edges { node { id tags } } } }"

-- The dashboard lots of one order, as the progress sync stores them:
-- orderLineId (as text) → list of { jobId, jobLineId, stepId, quantity,
-- timer, machine, machineId }. Empty when the order is not on the dashboard.
function M.lots_key(orderNumber)
  return "lots:" .. tostring(orderNumber)
end

function M.load_lots(orderNumber)
  local stored = sync.get_state(M.lots_key(orderNumber), M.LOTS_SCHEMA)
  if type(stored.lines) == "table" then return stored.lines end
  return {}
end

-- Lots of one line, or nil when it has none on the dashboard.
function M.lots_for(lotsByLine, orderLineId)
  local lots = lotsByLine[tostring(orderLineId)]
  if type(lots) ~= "table" or #lots == 0 then return nil end
  return lots
end

-- A stable text form of an order's lots, for fingerprints and checksums.
function M.lots_text(lotsByLine)
  local parts = {}
  for lineId, lots in pairs(lotsByLine) do
    for _, lot in ipairs(lots) do
      parts[#parts + 1] = table.concat({ tostring(lineId), tostring(lot.jobLineId), tostring(lot.stepId),
        tostring(lot.quantity), tostring(lot.timer == true), tostring(lot.machineId) }, ":")
    end
  end
  table.sort(parts)
  return table.concat(parts, ";")
end

-- Everything one run needs once: the mapping configuration and Lift's steps.
function M.context(config)
  local raw
  if type(config) == "table" then
    raw = config.mapping
  else
    local ok, read = ctx.config.get("mapping", "")
    if not ok then error("lift orders: could not read the mapping configuration: " .. tostring(read)) end
    raw = read
  end
  return {
    raw = type(raw) == "string" and raw or "",
    cfg = mapping.config(raw),
    steps = mapping.steps(lift.steps()),
    -- externalId → Cococo id per lookup field ("" = missing), and existing
    -- order lines per Cococo order id; filled a page at a time by prefetch.
    caches = { getCustomerBy = {}, getOrderBy = {}, getJobBy = {}, getComponentBy = {}, getOperationBy = {} },
    orderLines = {},
  }
end

-- Whether an order needs writing: its fingerprint (content, lots and mapping
-- configuration) differs from the one stored when it was last written.
-- Returns needed, fingerprint, lotsByLine.
function M.check(run, header)
  local lotsByLine = M.load_lots(mapping.text(header.orderNumber))
  local fingerprint = mapping.fingerprint(header, M.lots_text(lotsByLine) .. "#" .. run.raw)
  local stored = sync.get_state("order:" .. tostring(mapping.v(header.headerId)), M.FINGERPRINT_SCHEMA)
  return stored.fingerprint ~= fingerprint, fingerprint, lotsByLine
end

local ORDER_LINES_SELECTION = "orderLines { id lineNumber }"

-- Looks up, in batches, everything a set of orders may need from Cococo:
-- customers, orders, the existing lines of those orders, and the jobs,
-- components and operations their lines can become (operations from the
-- order-machines rows given). Lookups of records that do not exist are
-- harmless; the per-order code finds them missing in the cache.
function M.prefetch(run, headers, machinesByOrder)
  if #headers == 0 then return end
  local customers, orders, jobs, components, operations = {}, {}, {}, {}, {}
  for _, header in ipairs(headers) do
    customers[#customers + 1] = mapping.v(header.customer)
    orders[#orders + 1] = mapping.v(header.headerId)
    for _, line in ipairs(header.orderLines or {}) do
      local id = mapping.v(line.orderLineId)
      if id ~= nil then
        jobs[#jobs + 1] = id
        components[#components + 1] = tostring(id) .. ":main"
        components[#components + 1] = tostring(id)
      end
    end
    for _, row in ipairs(machinesByOrder[tostring(mapping.text(header.orderNumber))] or {}) do
      operations[#operations + 1] = tostring(mapping.v(row.orderLineId)) .. ":" .. tostring(mapping.v(row.stepId))
    end
  end
  local c = run.caches
  sync.prefetch_ids("getCustomerBy", customers, c.getCustomerBy)
  sync.prefetch_ids("getOrderBy", orders, c.getOrderBy)
  sync.prefetch_ids("getJobBy", jobs, c.getJobBy)
  sync.prefetch_ids("getComponentBy", components, c.getComponentBy)
  sync.prefetch_ids("getOperationBy", operations, c.getOperationBy)
  -- Existing lines of the orders already in Cococo (new orders have none).
  local orderIds = {}
  for _, headerId in ipairs(orders) do
    local id = c.getOrderBy[tostring(headerId)]
    if id ~= nil and id ~= "" and run.orderLines[id] == nil then orderIds[#orderIds + 1] = id end
  end
  local found = sync.lookup_by("getOrder", "id", "OrderID!", orderIds, ORDER_LINES_SELECTION)
  for _, id in ipairs(orderIds) do
    local lines = {}
    local record = found[id]
    for _, line in ipairs(record and record.orderLines or {}) do lines[line.lineNumber] = line.id end
    run.orderLines[id] = lines
  end
end

local function by_line(rows)
  local grouped = {}
  for _, row in ipairs(rows) do
    local id = tostring(mapping.v(row.orderLineId))
    grouped[id] = grouped[id] or {}
    grouped[id][#grouped[id] + 1] = row
  end
  return grouped
end

-- The tag that marks a kit's Job group until groups carry an externalId.
function M.kit_tag(entry)
  return "lift:kit:" .. tostring(entry.id)
end

-- Job groups for kit parents, by tag: found among the order's groups, the
-- missing ones created in one request. Isolated here: once Job groups carry
-- an externalId this becomes a getJobGroupBy lookup. Returns tag → id.
local function job_groups(orderId, kits)
  local byTag = {}
  if #kits == 0 then return byTag end
  local data, err = sync.query(JOB_GROUPS_QUERY, { orderId = orderId })
  if err then error("lift orders: job group lookup failed: " .. err) end
  for _, edge in ipairs(data.listJobGroups.edges or {}) do
    for _, t in ipairs(edge.node.tags or {}) do byTag[t] = edge.node.id end
  end
  local creates = {}
  for i, entry in ipairs(kits) do
    local tag = M.kit_tag(entry)
    if byTag[tag] == nil then
      creates[#creates + 1] = { alias = "g" .. i, field = "createJobGroup", label = tag, tag = tag, input = {
        name = mapping.product_name(entry.line) .. " (Lift kit " .. entry.label .. ")",
        orderId = orderId,
        tags = { "lift", tag },
      } }
    end
  end
  local ids = sync.write_many(creates)
  for _, create in ipairs(creates) do byTag[create.tag] = ids[create.alias] end
  return byTag
end

-- What one order becomes, decided before anything is written: the Jobs
-- (each with the entries whose pieces are its Components) and the lines that
-- are order lines only. Kit children and routed kit parents in group mode
-- carry their kit's tag; an assembly kit is one Job whose children are
-- Components of it.
function M.plan(entries, cfg, machines, lotsByLine)
  local jobs, lineOnly, kits = {}, {}, {}
  local handled = {}
  for _, entry in ipairs(entries) do
    if not handled[entry.key] then
      handled[entry.key] = true
      if entry.role == "parent" then
        local mode = mapping.kit_mode(entry, cfg)
        if mode == "assembly" then
          local parts = { { entry = entry, kind = "MAIN" } }
          for _, child in ipairs(entry.children) do
            parts[#parts + 1] = { entry = child, kind = mapping.component_kind(child, cfg) }
            handled[child.key] = true
          end
          jobs[#jobs + 1] = { entry = entry, parts = parts }
        else
          kits[#kits + 1] = entry
          local tag = M.kit_tag(entry)
          local routed = machines[tostring(entry.id)] ~= nil or M.lots_for(lotsByLine, entry.id) ~= nil
          if mapping.has_job(entry, cfg, routed, mode) then
            jobs[#jobs + 1] = { entry = entry, parts = { { entry = entry, kind = "MAIN" } }, kit = tag }
          else
            lineOnly[#lineOnly + 1] = { entry = entry }
          end
          for _, child in ipairs(entry.children) do
            jobs[#jobs + 1] = { entry = child, parts = { { entry = child, kind = "MAIN" } }, kit = tag }
            handled[child.key] = true
          end
        end
      elseif entry.role == "single" then
        jobs[#jobs + 1] = { entry = entry, parts = { { entry = entry, kind = "MAIN" } } }
      else
        lineOnly[#lineOnly + 1] = { entry = entry, unsupported = true }
      end
    end
  end
  -- A line with no quantity produces nothing: it is neither a Job nor an
  -- order line (Cococo refuses order lines of quantity 0).
  local keptJobs, keptLines, empty = {}, {}, {}
  for _, job in ipairs(jobs) do
    if (mapping.number(job.entry.line.quantity) or 0) > 0 then keptJobs[#keptJobs + 1] = job else empty[#empty + 1] = job.entry end
  end
  for _, only in ipairs(lineOnly) do
    if (mapping.number(only.entry.line.quantity) or 0) > 0 then keptLines[#keptLines + 1] = only else empty[#empty + 1] = only.entry end
  end
  return keptJobs, keptLines, kits, empty
end

-- Writes one Lift order header. Returns "written", "unchanged",
-- "no_customer" or "failed", and the counts of what was written.
-- `options.machines`, when given, is this order's order-machines rows (read
-- for the whole page at once); otherwise they are read for this order.
function M.write_order(run, header, options)
  local counts = { lines = 0, jobs = 0, operations = 0 }
  local headerId = mapping.v(header.headerId)
  local orderNumber = mapping.text(header.orderNumber)
  local fingerprintKey = "order:" .. tostring(headerId)
  local fingerprint, lotsByLine = options and options.fingerprint, options and options.lots
  if fingerprint == nil then
    local needed
    needed, fingerprint, lotsByLine = M.check(run, header)
    if not needed and not (options and options.force) then return "unchanged", counts end
  end
  lotsByLine = lotsByLine or {}

  local c = run.caches
  local found = {
    customer = sync.cached_id("getCustomerBy", mapping.v(header.customer), c.getCustomerBy),
    order = sync.cached_id("getOrderBy", headerId, c.getOrderBy),
  }
  if found.customer == nil then
    ctx.log.warn("order " .. tostring(orderNumber) .. ": Lift customer " ..
      tostring(mapping.v(header.customer)) .. " is not in Cococo yet; will retry", nil)
    return "no_customer", counts
  end

  local cfg, steps = run.cfg, run.steps
  local entries = mapping.structure(header.orderLines)
  local orderInput = mapping.order_input(header, entries, steps, cfg, { orderId = found.order, customerId = found.customer })
  local written = sync.write_many({ { alias = "order", field = "upsertOrder", input = orderInput,
    label = "order externalId=" .. tostring(headerId) } })
  local orderId = written.order
  if orderId == nil then return "failed", counts end

  -- Existing order lines, by line number (order lines have no externalId).
  -- Prefetched for the page; a new order has none.
  local lines = run.orderLines[orderId]
  if lines == nil then
    lines = {}
    if found.order ~= nil then
      local data, err = sync.query(ORDER_LINES_QUERY, { id = orderId })
      if err then error("lift orders: order line lookup failed: " .. err) end
      for _, line in ipairs((data.getOrder or {}).orderLines or {}) do lines[line.lineNumber] = line.id end
    end
  end

  local machineRows = options and options.machines or nil
  if machineRows == nil then
    local creationDay = mapping.text(header.creationDate)
    if creationDay ~= nil then machineRows = lift.order_machines(orderNumber, string.sub(creationDay, 1, 10)) end
  end
  local machines = by_line(machineRows or {})

  local jobs, lineOnly, kits, empty = M.plan(entries, cfg, machines, lotsByLine)
  if #empty > 0 then
    local labels = {}
    for _, entry in ipairs(empty) do labels[#labels + 1] = entry.label end
    ctx.log.info("order " .. tostring(orderNumber) .. ": line(s) " .. table.concat(labels, ", ") ..
      " have quantity 0; no Job or order line", nil)
  end
  local groups = job_groups(orderId, kits)
  local failed = 0

  -- Routes, and one lookup for every Job, Component and Operation.
  local wanted = {}
  for i, job in ipairs(jobs) do
    if job.kit ~= nil then
      job.groupId = groups[job.kit]
      if job.groupId == nil then failed = failed + 1 end
    end
    job.alias = "j" .. i
    wanted[#wanted + 1] = { alias = job.alias, field = "getJobBy", externalId = tostring(job.entry.id) }
    job.planned = {}
    for p, part in ipairs(job.parts) do
      local lots = M.lots_for(lotsByLine, part.entry.id)
      local plan = {
        entry = part.entry, kind = part.kind, lots = lots, alias = "c" .. i .. "_" .. p,
        externalId = part.kind == "MAIN" and (tostring(part.entry.id) .. ":main") or tostring(part.entry.id),
        route = mapping.route(machines[tostring(part.entry.id)], lots, steps, cfg),
      }
      wanted[#wanted + 1] = { alias = plan.alias, field = "getComponentBy", externalId = plan.externalId }
      plan.operations = {}
      for st, stop in ipairs(plan.route) do
        local operation = { alias = "o" .. i .. "_" .. p .. "_" .. st, stop = stop,
          externalId = tostring(part.entry.id) .. ":" .. tostring(stop.step.id) }
        wanted[#wanted + 1] = { alias = operation.alias, field = "getOperationBy", externalId = operation.externalId }
        plan.operations[#plan.operations + 1] = operation
      end
      job.planned[#job.planned + 1] = plan
    end
  end
  -- Anything the page prefetch did not cover (operations from dashboard lots,
  -- say) is looked up in one batch per field; the rest comes from the cache.
  local byField = {}
  for _, want in ipairs(wanted) do
    byField[want.field] = byField[want.field] or {}
    local values = byField[want.field]
    values[#values + 1] = want.externalId
  end
  for field, values in pairs(byField) do sync.prefetch_ids(field, values, c[field]) end
  local existing = {}
  for _, want in ipairs(wanted) do existing[want.alias] = sync.cached_id(want.field, want.externalId, c[want.field]) end

  -- Jobs.
  local jobWrites = {}
  for _, job in ipairs(jobs) do
    jobWrites[#jobWrites + 1] = { alias = job.alias, field = "upsertJob", label = "job externalId=" .. tostring(job.entry.id),
      input = mapping.job_input(header, job.entry, steps, cfg,
        { jobId = existing[job.alias], customerId = found.customer, jobGroupId = job.groupId }) }
  end
  local jobIds, jobFailures = sync.write_many(jobWrites)
  failed = failed + jobFailures
  for _ in pairs(jobIds) do counts.jobs = counts.jobs + 1 end

  -- Components of the Jobs that were written.
  local componentWrites = {}
  for _, job in ipairs(jobs) do
    local jobId = jobIds[job.alias]
    if jobId ~= nil then
      for _, plan in ipairs(job.planned) do
        componentWrites[#componentWrites + 1] = { alias = plan.alias, field = "upsertComponent",
          label = "component externalId=" .. plan.externalId,
          input = mapping.component_input(plan.entry, cfg,
            { jobId = jobId, componentId = existing[plan.alias], componentExternalId = plan.externalId }, plan.kind) }
      end
    end
  end
  local componentIds, componentFailures = sync.write_many(componentWrites)
  failed = failed + componentFailures

  -- Operations, then order lines, in separate requests so a refused
  -- operation cannot keep a line from pointing at its Job.
  local operationWrites, lineWrites = {}, {}
  for _, job in ipairs(jobs) do
    local jobId = jobIds[job.alias]
    for _, plan in ipairs(job.planned) do
      if jobId ~= nil then
        for _, operation in ipairs(plan.operations) do
          local progress = mapping.progress(operation.stop, math.floor(mapping.number(plan.entry.line.quantity) or 0),
            mapping.v(plan.entry.line.lineStatus), plan.lots, steps)
          operationWrites[#operationWrites + 1] = { alias = operation.alias, field = "upsertOperation",
            label = "operation externalId=" .. operation.externalId,
            input = mapping.operation_input(plan.entry, operation.stop, progress,
              { jobId = jobId, componentId = componentIds[plan.alias], operationId = existing[operation.alias] }) }
        end
      end
      lineWrites[#lineWrites + 1] = { alias = "l" .. plan.entry.key, field = "upsertOrderLine",
        label = "order line " .. plan.entry.label,
        input = mapping.order_line_input(plan.entry, cfg,
          { orderId = orderId, lineId = lines[plan.entry.key], jobId = jobId }) }
    end
  end
  for _, only in ipairs(lineOnly) do
    if only.unsupported then
      ctx.log.warn("order " .. tostring(orderNumber) .. " line " .. only.entry.label ..
        ": kit structure not supported; synced as an order line only", nil)
    end
    lineWrites[#lineWrites + 1] = { alias = "l" .. only.entry.key, field = "upsertOrderLine",
      label = "order line " .. only.entry.label,
      input = mapping.order_line_input(only.entry, cfg, { orderId = orderId, lineId = lines[only.entry.key] }) }
  end
  local operationIds, operationFailures = sync.write_many(operationWrites)
  local lineIds, lineFailures = sync.write_many(lineWrites)
  failed = failed + operationFailures + lineFailures
  for _ in pairs(operationIds) do counts.operations = counts.operations + 1 end
  for _ in pairs(lineIds) do counts.lines = counts.lines + 1 end

  if failed > 0 then return "failed", counts end
  sync.put_state(fingerprintKey, { fingerprint = fingerprint }, M.FINGERPRINT_SCHEMA)
  return "written", counts
end

-- Days since 1970-01-01 for a "YYYY-MM-DD" date, or nil.
function M.day_number(day)
  local ys, ms, ds = string.match(day or "", "^(%d%d%d%d)%-(%d%d)%-(%d%d)")
  if ys == nil or ms == nil or ds == nil then return nil end
  local y, m, d = tonumber(ys) or 0, tonumber(ms) or 1, tonumber(ds) or 1
  if m <= 2 then y = y - 1 end
  local era = (y >= 0 and y or y - 399) // 400
  local yoe = y - era * 400
  local mp = (m + 9) % 12
  local doy = (153 * mp + 2) // 5 + d - 1
  local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
  return era * 146097 + doe - 719468
end

-- The order-machines rows of a page of orders, read by creation-date window
-- (Lift allows at most 365 days) instead of order by order. Returns
-- orderNumber → rows for the orders whose window was read; an order missing
-- from the result is read on its own. A window that needs more than half as
-- many requests as reading its orders one by one is abandoned.
function M.page_machines(headers)
  local dated = {}
  for _, header in ipairs(headers) do
    local day = mapping.text(header.creationDate)
    day = day and string.sub(day, 1, 10) or nil
    local number = M.day_number(day)
    local orderNumber = mapping.text(header.orderNumber)
    if number ~= nil and orderNumber ~= nil then
      dated[#dated + 1] = { day = day, number = number, orderNumber = orderNumber }
    end
  end
  table.sort(dated, function(a, b) return a.number < b.number end)
  local result = {}
  local i = 1
  while i <= #dated do
    local window = { dated[i] }
    local j = i + 1
    while j <= #dated and dated[j].number - dated[i].number <= 364 do
      window[#window + 1] = dated[j]
      j = j + 1
    end
    local byOrder = lift.order_machines_range(window[1].day, window[#window].day, (#window + 1) // 2)
    if byOrder ~= nil then
      for _, item in ipairs(window) do result[item.orderNumber] = byOrder[item.orderNumber] or {} end
    end
    i = j
  end
  return result
end

-- The day before a Lift date ("2026-12-07" → "2026-12-06"), for the overlap
-- between windows.
function M.day_before(day)
  local ys, ms, ds = string.match(day or "", "^(%d%d%d%d)%-(%d%d)%-(%d%d)")
  if ys == nil or ms == nil or ds == nil then return day end
  local y, m, d = tonumber(ys) or 0, tonumber(ms) or 1, (tonumber(ds) or 1) - 1
  if d == 0 then
    m = m - 1
    if m == 0 then
      m = 12
      y = y - 1
    end
    local lengths = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
    d = lengths[m]
    if m == 2 and (y % 4 == 0 and (y % 100 ~= 0 or y % 400 == 0)) then d = 29 end
  end
  return string.format("%04d-%02d-%02d", y, m, d)
end

local function tally(result, outcome, counts)
  counts = counts or { lines = 0, jobs = 0, operations = 0 }
  result[outcome] = (result[outcome] or 0) + 1
  result.lines = result.lines + counts.lines
  result.jobs = result.jobs + counts.jobs
  result.operations = result.operations + counts.operations
end

local function remember_retry(retry, headerId)
  local key = tostring(headerId)
  for _, existing in ipairs(retry) do if existing == key then return end end
  if #retry < MAX_RETRY then retry[#retry + 1] = key end
end

-- Syncs one order chosen by a Lift filter (orderNumber or headerId), always
-- writing it. `run` may be shared with a caller. Returns the outcome, or
-- "missing" when Lift has no such order.
function M.sync_one(run, filter)
  local page = lift.order_headers(filter, 0, 1, run.cfg.productCodeLabel ~= nil)
  local header = page.orders[1]
  if header == nil then return "missing", { lines = 0, jobs = 0, operations = 0 } end
  local _, fingerprint, lotsByLine = M.check(run, header)
  M.prefetch(run, { header }, {})
  return M.write_order(run, header, { force = true, fingerprint = fingerprint, lots = lotsByLine })
end

-- Where a run's time went: waiting for Lift (overall and per endpoint),
-- waiting for Cococo's GraphQL, and our own processing (the rest).
function M.timing(started)
  local totalMs = time.now():epoch_millis() - started
  local liftMs, graphqlMs = lift.timing.ms, sync.timing.ms
  local endpoints = {}
  for name, entry in pairs(lift.timing.byPath or {}) do
    endpoints[name] = { calls = entry.calls, ms = entry.ms, maxMs = entry.max }
  end
  return {
    totalMs = totalMs,
    lift = { calls = lift.timing.calls, ms = liftMs, maxMs = lift.timing.max or 0, endpoints = endpoints },
    cococo = { calls = sync.timing.calls, ms = graphqlMs, maxMs = sync.timing.max or 0 },
    processingMs = math.max(0, totalMs - liftMs - graphqlMs),
  }
end

-- "progress 173/2526 (6.8%) · " while a window is being walked, "up to date
-- · " once it is done, or nothing when Lift gave no count.
function M.progress_text(result)
  if result.windowDone then return "up to date · " end
  local p = result.progress
  if p == nil or p.total == 0 then return "" end
  return "progress " .. tostring(p.done) .. "/" .. tostring(p.total) ..
    string.format(" (%.1f%%)", p.done * 100 / p.total) .. " · "
end

local function avg(ms, calls)
  if calls == 0 then return 0 end
  return math.floor(ms / calls + 0.5)
end

-- One line: "31.2s total · lift 9 calls 8123ms (avg 903, max 2400:
-- order-headers 1×2400ms, steps 1×310ms …) · cococo 210 calls 15000ms (avg 71,
-- max 400) · processing 8077ms".
function M.timing_text(timing)
  local names = {}
  for name in pairs(timing.lift.endpoints) do names[#names + 1] = name end
  table.sort(names)
  local parts = {}
  for _, name in ipairs(names) do
    local e = timing.lift.endpoints[name]
    parts[#parts + 1] = name .. " " .. tostring(e.calls) .. "×avg " .. tostring(avg(e.ms, e.calls)) ..
      "ms max " .. tostring(e.maxMs) .. "ms"
  end
  return string.format("%.1fs total", timing.totalMs / 1000) ..
    " · lift " .. tostring(timing.lift.calls) .. " calls " .. tostring(timing.lift.ms) .. "ms (avg " ..
    tostring(avg(timing.lift.ms, timing.lift.calls)) .. ", max " .. tostring(timing.lift.maxMs) ..
    (#parts > 0 and ("; " .. table.concat(parts, ", ")) or "") .. ")" ..
    " · cococo " .. tostring(timing.cococo.calls) .. " calls " .. tostring(timing.cococo.ms) .. "ms (avg " ..
    tostring(avg(timing.cococo.ms, timing.cococo.calls)) .. ", max " .. tostring(timing.cococo.maxMs) .. ")" ..
    " · processing " .. tostring(timing.processingMs) .. "ms"
end

function M.run(options, config)
  local started = time.now():epoch_millis()
  local spent = sync.budget()
  local run = M.context(config)
  local state = sync.get_state(M.STATE_KEY, M.STATE_SCHEMA)
  local result = { fetched = 0, lines = 0, jobs = 0, operations = 0, retried = 0 }
  local retry = {}

  -- Earlier failures first. Their headers are read one by one (Lift's filter
  -- takes a single headerId), then their routes once for all of them.
  local retryHeaders = {}
  for _, headerId in ipairs(state.retry or {}) do
    if spent() then
      remember_retry(retry, headerId)
    else
      -- Stored as text; Lift's contract types headerId as an integer.
      local page = lift.order_headers({ headerId = tonumber(headerId) or headerId }, 0, 1, run.cfg.productCodeLabel ~= nil)
      if page.orders[1] ~= nil then
        retryHeaders[#retryHeaders + 1] = { id = headerId, header = page.orders[1] }
      else
        tally(result, "missing", nil)
      end
    end
  end
  local list = {}
  for _, item in ipairs(retryHeaders) do
    list[#list + 1] = item.header
    local _, fingerprint, lotsByLine = M.check(run, item.header)
    item.fingerprint, item.lots = fingerprint, lotsByLine
  end
  local retryMachines = M.page_machines(list)
  M.prefetch(run, list, retryMachines)
  for _, item in ipairs(retryHeaders) do
    if spent() then
      remember_retry(retry, item.id)
    else
      local outcome, counts = M.write_order(run, item.header, { force = true, fingerprint = item.fingerprint,
        lots = item.lots, machines = retryMachines[tostring(mapping.text(item.header.orderNumber))] })
      result.retried = result.retried + 1
      tally(result, outcome, counts)
      if outcome == "no_customer" or outcome == "failed" then remember_retry(retry, item.id) end
    end
  end

  local filter = {}
  if type(state.cursor) == "string" then filter.orderLastUpdateFrom = M.day_before(state.cursor) end
  local offset = state.offset or 0
  local newest = state.newest
  -- Lift counts the window's orders too, so the log can show how far the
  -- walk has come (no measurable cost in testing).
  filter.includeTotalCount = true
  local page = lift.order_headers(filter, offset, sync.batch_size(PAGE, options), run.cfg.productCodeLabel ~= nil)
  result.fetched = #page.orders
  local processed = 0
  -- Only the orders that changed are routed, prefetched and written.
  local checked, changed = {}, {}
  for i, header in ipairs(page.orders) do
    local needed, fingerprint, lotsByLine = M.check(run, header)
    checked[i] = { needed = needed, fingerprint = fingerprint, lots = lotsByLine }
    if needed then changed[#changed + 1] = header end
  end
  local machinesByOrder = M.page_machines(changed)
  M.prefetch(run, changed, machinesByOrder)
  for i, header in ipairs(page.orders) do
    if spent() then break end
    local outcome, counts = "unchanged", { lines = 0, jobs = 0, operations = 0 }
    if checked[i].needed then
      outcome, counts = M.write_order(run, header, { force = true, fingerprint = checked[i].fingerprint,
        lots = checked[i].lots, machines = machinesByOrder[tostring(mapping.text(header.orderNumber))] })
    end
    tally(result, outcome, counts)
    if outcome == "no_customer" or outcome == "failed" then remember_retry(retry, mapping.v(header.headerId)) end
    local updated = mapping.text(header.lastUpdateDate)
    if updated ~= nil then
      updated = string.sub(updated, 1, 10)
      if newest == nil or updated > newest then newest = updated end
    end
    processed = processed + 1
  end

  local nextState = { retry = retry }
  if processed == #page.orders and page.hasMore ~= true then
    -- The window is walked: the next one starts from the newest date seen.
    nextState.cursor = newest or state.cursor
    result.windowDone = true
  else
    nextState.cursor = state.cursor
    nextState.offset = offset + processed
    nextState.newest = newest
  end
  sync.put_state(M.STATE_KEY, nextState, M.STATE_SCHEMA)
  result.cursor = nextState.cursor
  result.offset = nextState.offset or 0
  -- Progress through the current window: orders walked of the orders in it.
  local total = mapping.number(page.totalCount)
  if total ~= nil then
    result.progress = { done = offset + processed, total = math.floor(total) }
  end
  result.retryPending = #retry
  result.timing = M.timing(started)
  ctx.log.info("orders fetched=" .. tostring(result.fetched) .. " written=" .. tostring(result.written or 0) ..
    " unchanged=" .. tostring(result.unchanged or 0) .. " jobs=" .. tostring(result.jobs) ..
    " operations=" .. tostring(result.operations) .. " retry=" .. tostring(#retry) ..
    " cursor=" .. tostring(result.cursor) .. " " .. M.progress_text(result) .. M.timing_text(result.timing), nil)
  return result
end

-- One order by its Lift order number, for the sync_order Action.
function M.run_one(input, config)
  local orderNumber = type(input) == "table" and input.orderNumber or nil
  if type(orderNumber) ~= "string" or orderNumber == "" then error("lift orders: orderNumber is required") end
  local started = time.now():epoch_millis()
  local run = M.context(config)
  local outcome, counts = M.sync_one(run, { orderNumber = orderNumber })
  counts = counts or { lines = 0, jobs = 0, operations = 0 }
  local timing = M.timing(started)
  ctx.log.info("order " .. orderNumber .. " " .. tostring(outcome) .. " " .. M.timing_text(timing), nil)
  return { orderNumber = orderNumber, outcome = outcome, lines = counts.lines, jobs = counts.jobs,
    operations = counts.operations, timing = timing }
end

return M
