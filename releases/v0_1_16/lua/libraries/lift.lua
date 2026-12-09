-- Every read the syncs make from Lift. GET only.
--
-- Every read goes through raw.lua: a plain GET on the bound device with Basic
-- credentials from the instance configuration. Response shapes vary between
-- Lift versions and field modes (decimal line and step numbers; detailed-mode
-- fields wrapped as { value = … }), so the syncs read every field defensively
-- (mapping.v / text / number) rather than against a fixed contract.

local M = {}

-- Time spent waiting for Lift this run, for the run log: overall, and per
-- endpoint (the path's last segment) with the slowest call.
M.timing = { calls = 0, ms = 0, max = 0, byPath = {} }

local function record(path, ms)
  local t = M.timing
  t.calls = t.calls + 1
  t.ms = t.ms + ms
  if ms > t.max then t.max = ms end
  local name = string.match(path, "([^/]+)$") or path
  if string.match(name, "^%d+$") or name == "contacts" then name = "customer-contacts" end
  local entry = t.byPath[name] or { calls = 0, ms = 0, max = 0 }
  entry.calls = entry.calls + 1
  entry.ms = entry.ms + ms
  if ms > entry.max then entry.max = ms end
  t.byPath[name] = entry
end

local function raw_body(path, query)
  local okUser, username = ctx.config.get("username", "")
  local okPass, password = ctx.config.get("password", "")
  if not okUser or not okPass then error("lift: could not read the Lift credentials from configuration") end
  local result = ctx.script.load("raw").get({ path = path, query = query or {} },
    { username = username, password = password })
  if result.status ~= 200 then
    error("lift: GET " .. path .. " returned HTTP " .. tostring(result.status) .. " " .. tostring(result.text or ""))
  end
  if type(result.body) ~= "table" then error("lift: GET " .. path .. " returned no JSON") end
  return result.body
end

-- A read-only GET of `path` with `query`. Returns the decoded JSON body (an
-- object or array), or raises with Lift's status and the start of its text.
local function get(path, query)
  local started = time.now():epoch_millis()
  local ok, body = pcall(raw_body, path, query)
  record(path, time.now():epoch_millis() - started)
  if not ok then error(body, 0) end
  return body
end

M.get = get

-- One page of customers, newest change first. Returns the response body:
-- { customers, fetchSize, fetchOffset, returnedCount, hasMore }.
function M.customers_page(offset, size)
  local body = get("/api/v1/customer-management/customers", {
    sortLastUpdateDate = "desc",
    fieldMode = "basic",
    fetchOffset = offset,
    fetchSize = size,
  })
  if type(body.customers) ~= "table" then body.customers = {} end
  return body
end

-- Every contact of one customer, by Lift's internal customer id. Returns the
-- contacts array (possibly empty).
function M.customer_contacts(customerId)
  local id = tostring(customerId)
  if not string.match(id, "^%d+$") then error("lift: customer id must be numeric, got " .. id) end
  local body = get("/api/v1/customer-management/customers/" .. id .. "/contacts", { customer_ref_type = "customer_id" })
  if type(body.contacts) ~= "table" then return {} end
  return body.contacts
end

-- One page of order headers with their lines, in detailed mode with line
-- labels (so attributes and flex fields carry their Lift labels). `filter`
-- adds query keys such as orderLastUpdateFrom, orderNumber or headerId.
-- Returns { orders, hasMore, … }.
function M.order_headers(filter, offset, size, flexLabels)
  local query = {
    includeOrderLines = true,
    fieldMode = "detailed",
    fieldLabels = "line",
    fetchOffset = offset or 0,
    fetchSize = size or 50,
  }
  if flexLabels then query.flexFields = "line" end
  for key, value in pairs(filter or {}) do query[key] = value end
  local body = get("/api/v1/order-management/order-headers", query)
  if type(body.orders) ~= "table" then body.orders = {} end
  return body
end

-- Every manufacturing flow step: a list of step records.
function M.steps()
  return get("/api/v1/order-management/steps", nil)
end

-- The planned route of one order: order-machines rows (line, step, machine).
-- Lift filters by order creation date and refuses windows over 365 days, so
-- the order's own creation day is sent as the window.
function M.order_machines(orderNumber, creationDay)
  local rows, offset = {}, 0
  while true do
    local body = get("/api/v1/order-management/order-machines", {
      orderNumber = orderNumber,
      creationDateFrom = creationDay,
      creationDateTo = creationDay,
      fetchOffset = offset,
      fetchSize = 500,
    })
    local page = type(body.machines) == "table" and body.machines or {}
    for _, row in ipairs(page) do rows[#rows + 1] = row end
    if body.hasMore ~= true or #page == 0 then break end
    offset = offset + #page
  end
  return rows
end

-- Order-machines rows for every order created between `fromDay` and `toDay`
-- (inclusive, at most 365 days apart: Lift refuses wider windows), grouped
-- by order number. Stops and returns nil once more than `maxCalls` pages would
-- be needed, so a caller can fall back to reading orders one by one when a
-- window holds far more orders than it wants.
function M.order_machines_range(fromDay, toDay, maxCalls)
  local byOrder, offset, calls = {}, 0, 0
  while true do
    if calls >= maxCalls then return nil end
    calls = calls + 1
    local body = get("/api/v1/order-management/order-machines", {
      creationDateFrom = fromDay,
      creationDateTo = toDay,
      fetchOffset = offset,
      fetchSize = 500,
    })
    local page = type(body.machines) == "table" and body.machines or {}
    for _, row in ipairs(page) do
      local number = row.orderNumber
      if type(number) == "string" then
        byOrder[number] = byOrder[number] or {}
        local rows = byOrder[number]
        rows[#rows + 1] = row
      end
    end
    if body.hasMore ~= true or #page == 0 then break end
    offset = offset + #page
  end
  return byOrder
end

-- The production dashboard's step overview: steps with their order counts.
function M.dashboard_steps()
  local body = get("/api/v1/production-management/production-dashboard", { includeSteps = true })
  if type(body.steps) ~= "table" then return {} end
  return body.steps
end

-- One page of the orders queued at a step, with their job lines.
function M.dashboard_orders(stepId, offset, size)
  local body = get("/api/v1/production-management/production-dashboard", {
    stepId = stepId,
    includeSteps = false,
    includeOrders = true,
    includeLines = true,
    fetchOffset = offset or 0,
    fetchSize = size or 500,
  })
  local pagination = type(body.pagination) == "table" and body.pagination or {}
  return { orders = type(body.orders) == "table" and body.orders or {}, hasMore = pagination.hasMore == true }
end

return M
