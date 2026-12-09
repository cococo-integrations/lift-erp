-- Lift customers → Cococo customers, keyed on externalId = Lift customerId.
--
-- Lift's customer list has no "changed since" filter, only a sort by last
-- update date, so every read is newest-first:
--
--   * Backfill (no high-water mark yet): walk the whole list a page per run,
--     remembering the offset. Newest-first paging can show a customer twice if
--     one is edited meanwhile, but never skips an unedited one; the edited one
--     is picked up afterwards because the mark is taken before the walk.
--   * Incremental: read from the top until a customer older than the mark,
--     then write those oldest-first, moving the mark to each one written. A
--     failed write stops the run with the mark before it, so it is retried.
--
-- Each customer written also has its contacts refreshed.

local sync = ctx.script.load("sync")
local lift = ctx.script.load("lift")
local contacts = ctx.script.load("contacts")

local M = {}

M.STATE_KEY = "sync:customers"

-- Incremental runs give up reading and start a fresh backfill when more than
-- this many customers changed since the mark.
local MAX_CHANGED = 2000

local UPSERT_MUTATION = [[
  mutation UpsertCustomer($input: UpsertCustomerInput!) {
    upsertCustomer(input: $input) {
      customer { id externalId }
      errors { path message }
    }
  }
]]

-- The upsert input for one Lift customer.
function M.build_input(row, id)
  local input = {
    id = id,
    externalId = tostring(row.customerId),
    name = sync.present(row.customerName) or sync.present(row.customerNumber) or ("Customer " .. tostring(row.customerId)),
  }
  -- Lift's default invoice address is an email address when it holds one.
  input.email = sync.email(row.defaultInvoiceAddress)
  if type(row.creditLimit) == "number" then input.creditLimit = row.creditLimit end
  if row.creditHold == "Y" then input.isCreditHold = true end
  if row.creditHold == "N" then input.isCreditHold = false end
  return input
end

-- Looks up, in one batch, which of `rows` Cococo already has.
local function prefetch(rows)
  local ids, cache = {}, {}
  for _, row in ipairs(rows) do
    if row.customerId ~= nil then ids[#ids + 1] = tostring(row.customerId) end
  end
  sync.prefetch_ids("getCustomerBy", ids, cache)
  return cache
end

-- Writes one customer and its contacts. Returns true on success. `cache`
-- holds the page's prefetched customer ids.
local function write(row, totals, cache)
  if row.customerId == nil then error("lift customers: customer without customerId") end
  local externalId = tostring(row.customerId)
  local input = M.build_input(row, sync.cached_id("getCustomerBy", externalId, cache))
  local customerId = sync.upsert(UPSERT_MUTATION, "upsertCustomer", "customer", input, "externalId=" .. externalId)
  if customerId == nil then return false end
  local ok, counts = contacts.sync_customer(row.customerId, customerId)
  totals.contacts = totals.contacts + counts.written
  return ok
end

local function backfill(state, options, spent)
  local offset = state.backfillOffset or 0
  local page = lift.customers_page(offset, sync.batch_size(50, options))
  local mark = state.backfillMark
  if offset == 0 and #page.customers > 0 then mark = sync.present(page.customers[1].lastUpdateDate) end
  local result = { mode = "backfill", fetched = #page.customers, processed = 0, contacts = 0, done = false }
  local cache = prefetch(page.customers)
  for _, row in ipairs(page.customers) do
    if spent() then break end
    if not write(row, result, cache) then
      result.stoppedAt = row.customerId
      break
    end
    result.processed = result.processed + 1
  end
  if result.processed == #page.customers and page.hasMore ~= true then
    -- The whole list has been walked: switch to incremental from the mark.
    result.done = true
    sync.put_state(M.STATE_KEY, { cursor = mark })
  else
    sync.put_state(M.STATE_KEY, { backfillOffset = offset + result.processed, backfillMark = mark })
  end
  result.offset = offset + result.processed
  result.cursor = mark
  return result
end

local function incremental(state, options, spent)
  local cursor = state.cursor
  local seen = {}
  for _, id in ipairs(state.atCursor or {}) do seen[id] = true end

  -- Read newest-first until a customer older than the mark.
  local changed, offset, reachedMark = {}, 0, false
  local size = sync.batch_size(200, options)
  while not reachedMark do
    local page = lift.customers_page(offset, size)
    for _, row in ipairs(page.customers) do
      local updated = sync.present(row.lastUpdateDate)
      if updated ~= nil and updated < cursor then
        reachedMark = true
        break
      end
      -- A customer already written at exactly the mark is not written again.
      if updated ~= nil and not (updated == cursor and seen[tostring(row.customerId)]) then
        changed[#changed + 1] = row
      end
    end
    offset = offset + #page.customers
    if page.hasMore ~= true or #page.customers == 0 then break end
    if #changed > MAX_CHANGED then
      ctx.log.warn("customers: more than " .. tostring(MAX_CHANGED) .. " changed since the mark; starting a fresh backfill", nil)
      sync.put_state(M.STATE_KEY, { backfillOffset = 0 })
      return { mode = "incremental", fetched = #changed, processed = 0, contacts = 0, restartedBackfill = true }
    end
  end

  -- Write oldest-first so the mark only ever moves past customers written.
  local result = { mode = "incremental", fetched = #changed, processed = 0, contacts = 0 }
  local atCursor = table.merge({}, state.atCursor or {})
  local cache = prefetch(changed)
  for i = #changed, 1, -1 do
    local row = changed[i]
    if spent() then break end
    if not write(row, result, cache) then
      result.stoppedAt = row.customerId
      break
    end
    result.processed = result.processed + 1
    local updated = sync.present(row.lastUpdateDate)
    if updated ~= cursor then
      cursor = updated
      atCursor = {}
    end
    atCursor[#atCursor + 1] = tostring(row.customerId)
  end
  if result.processed > 0 then sync.put_state(M.STATE_KEY, { cursor = cursor, atCursor = atCursor }) end
  result.cursor = cursor
  return result
end

function M.run(options)
  local spent = sync.budget()
  local state = sync.get_state(M.STATE_KEY)
  local result
  if type(state.cursor) == "string" then
    result = incremental(state, options, spent)
  else
    result = backfill(state, options, spent)
  end
  ctx.log.info("customers " .. result.mode .. " fetched=" .. tostring(result.fetched) ..
    " processed=" .. tostring(result.processed) .. " contacts=" .. tostring(result.contacts) ..
    " cursor=" .. tostring(result.cursor), nil)
  return result
end

return M
