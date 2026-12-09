-- Shared plumbing for the Lift → Cococo syncs: text clean-up, GraphQL calls,
-- external-id lookups, upserts, the stored sync state and the run budget.

local M = {}

local STATE_SCHEMA = "sync_state"

-- A run's wall-clock limit is the manifest's timeoutMs (60 s). Stop taking new
-- records after this much, leaving room for the one in progress and the state
-- write.
M.BUDGET_MS = 45000

-- A trimmed text value, or nil when it is missing, null or blank.
function M.present(value)
  if value == nil or json.isnull(value) then return nil end
  if type(value) ~= "string" then return value end
  local trimmed = string.trim(value)
  if trimmed == "" then return nil end
  return trimmed
end

-- A trimmed email address, or nil when the value is missing or is not shaped
-- like one. Lift stores free text in its email fields, and Cococo refuses a
-- record whose email is malformed, so a bad one is left out rather than sent.
function M.email(value)
  local text = M.present(value)
  if type(text) ~= "string" then return nil end
  if string.match(text, "^[^@%s]+@[^@%s]+%.[^@%s]+$") then return text end
  return nil
end

function M.first_error(errors)
  if type(errors) == "table" and #errors > 0 then
    local first = errors[1]
    if type(first.path) == "string" and first.path ~= "" then
      return first.path .. ": " .. tostring(first.message)
    end
    return tostring(first.message)
  end
  return nil
end

-- Calls and milliseconds spent in Cococo's GraphQL this run, for the run log.
M.timing = { calls = 0, ms = 0, max = 0 }

-- At most this many records in one batched lookup or write.
M.MAX_BATCH = 100

-- Returns (data, nil) or (nil, message).
function M.query(document, variables)
  local started = time.now():epoch_millis()
  local ok, result = ctx.graphql.query(document, variables)
  local ms = time.now():epoch_millis() - started
  M.timing.calls = M.timing.calls + 1
  M.timing.ms = M.timing.ms + ms
  if ms > M.timing.max then M.timing.max = ms end
  if not ok then return nil, tostring(result) end
  local err = M.first_error(result.errors)
  if err then return nil, err end
  if result.data == nil then return nil, "query returned no data" end
  return result.data, nil
end

-- The Cococo id of the record whose externalId is `externalId`, or nil. A
-- failed lookup raises: it is not evidence that the record is missing.
function M.lookup_id(queryField, externalId)
  local document = "query($value: String) { " .. queryField .. "(externalId: $value) { id } }"
  local data, err = M.query(document, { value = tostring(externalId) })
  if err then error("lift sync: " .. queryField .. " lookup failed: " .. err) end
  local record = data[queryField]
  if record == nil or json.isnull(record) then return nil end
  return record.id
end

-- Runs an upsert mutation whose payload carries `errors` and one record under
-- `recordField`. Returns that record's Cococo id, or nil after logging why not.
function M.upsert(document, field, recordField, input, label)
  local data, err = M.query(document, { input = input })
  if err then
    ctx.log.warn(field .. " failed " .. label .. " err=" .. err, nil)
    return nil
  end
  local payload = data[field]
  if payload == nil or json.isnull(payload) then return nil end
  local rejected = M.first_error(payload.errors)
  if rejected then
    ctx.log.warn(field .. " rejected " .. label .. " err=" .. rejected, nil)
    return nil
  end
  local record = payload[recordField]
  if record == nil or json.isnull(record) then return nil end
  return record.id
end

-- Several externalId lookups in one query. `wanted` is a list of
-- { alias, field, externalId } (field such as "getJobBy"). Returns alias → id
-- for the records that exist. A failed query raises.
local function lookup_chunk(wanted, ids)
  local declarations, selections, variables = {}, {}, {}
  for i, want in ipairs(wanted) do
    local name = "v" .. tostring(i)
    declarations[#declarations + 1] = "$" .. name .. ": String"
    selections[#selections + 1] = want.alias .. ": " .. want.field .. "(externalId: $" .. name .. ") { id }"
    variables[name] = tostring(want.externalId)
  end
  local document = "query Lookup(" .. table.concat(declarations, ", ") .. ") { " .. table.concat(selections, " ") .. " }"
  local data, err = M.query(document, variables)
  if err then error("lift sync: lookup failed: " .. err) end
  for _, want in ipairs(wanted) do
    local record = data[want.alias]
    if record ~= nil and not json.isnull(record) then ids[want.alias] = record.id end
  end
end

-- Batch exact lookups using GraphQL aliases, as the Tharstern integration
-- does: `queryField(argument: value) { selection }` for every distinct value,
-- MAX_BATCH to a request, values passed as variables of `argType`. Returns
-- value (as text) → record, for the values that exist.
function M.lookup_by(queryField, argument, argType, values, selection)
  local unique, seen, results = {}, {}, {}
  for _, value in ipairs(values or {}) do
    local key = tostring(value)
    if not seen[key] then
      seen[key] = true
      unique[#unique + 1] = key
    end
  end
  for first = 1, #unique, M.MAX_BATCH do
    local last = math.min(first + M.MAX_BATCH - 1, #unique)
    local variables, definitions, fields = {}, {}, {}
    for i = first, last do
      local n = tostring(i - first + 1)
      definitions[#definitions + 1] = "$v" .. n .. ": " .. argType
      fields[#fields + 1] = "r" .. n .. ": " .. queryField .. "(" .. argument .. ": $v" .. n .. ") { " .. selection .. " }"
      variables["v" .. n] = unique[i]
    end
    local document = "query Batch(" .. table.concat(definitions, ", ") .. ") { " .. table.concat(fields, " ") .. " }"
    local data, err = M.query(document, variables)
    if err then error("lift sync: batch lookup " .. queryField .. " failed: " .. err) end
    for i = first, last do
      local item = data["r" .. tostring(i - first + 1)]
      if item ~= nil and not json.isnull(item) then results[unique[i]] = item end
    end
  end
  return results
end

-- Looks up, in batches, every externalId in `values` that `cache` does not
-- hold yet. The cache maps externalId → Cococo id, "" meaning looked up and
-- missing. One cache per lookup field, kept for one run.
function M.prefetch_ids(queryField, values, cache)
  local missing, seen = {}, {}
  for _, value in ipairs(values or {}) do
    if value ~= nil then
      local key = tostring(value)
      if cache[key] == nil and not seen[key] then
        seen[key] = true
        missing[#missing + 1] = key
      end
    end
  end
  if #missing == 0 then return end
  local found = M.lookup_by(queryField, "externalId", "String", missing, "id")
  for _, key in ipairs(missing) do
    local record = found[key]
    cache[key] = (record and record.id) or ""
  end
end

-- The Cococo id for `externalId` from a prefetched cache (looked up on its
-- own if it was not prefetched), or nil when there is none.
function M.cached_id(queryField, externalId, cache)
  if externalId == nil then return nil end
  local key = tostring(externalId)
  if cache[key] == nil then M.prefetch_ids(queryField, { key }, cache) end
  local id = cache[key]
  if id == "" then return nil end
  return id
end

-- Splits a list into consecutive slices of at most `size`.
function M.chunks(list, size)
  local slices, current = {}, {}
  for _, item in ipairs(list) do
    current[#current + 1] = item
    if #current == size then
      slices[#slices + 1] = current
      current = {}
    end
  end
  if #current > 0 then slices[#slices + 1] = current end
  return slices
end

function M.lookup_many(wanted)
  local ids = {}
  for _, slice in ipairs(M.chunks(wanted, M.MAX_BATCH)) do lookup_chunk(slice, ids) end
  return ids
end

-- The payload record field and input type of each upsert this sync uses.
M.WRITES = {
  upsertOrder = { record = "order", input = "UpsertOrderInput" },
  upsertOrderLine = { record = "orderLine", input = "UpsertOrderLineInput" },
  upsertJob = { record = "job", input = "UpsertJobInput" },
  upsertComponent = { record = "component", input = "UpsertComponentInput" },
  upsertOperation = { record = "operation", input = "UpsertOperationInput" },
  createJobGroup = { record = "jobGroup", input = "CreateJobGroupInput" },
}

-- Several writes in one mutation document, run in order by the platform.
-- `writes` is a list of { alias, field, input, label }. Returns alias → id for
-- the writes that succeeded and the number that failed; each failure is
-- logged with its label. A request that fails as a whole fails every write.
local function write_chunk(writes)
  local ids, failed = {}, 0
  if #writes == 0 then return ids, failed end
  local declarations, selections, variables = {}, {}, {}
  for i, write in ipairs(writes) do
    local shape = M.WRITES[write.field]
    if shape == nil then error("lift sync: no write shape for " .. tostring(write.field)) end
    local name = "i" .. tostring(i)
    declarations[#declarations + 1] = "$" .. name .. ": " .. shape.input .. "!"
    selections[#selections + 1] = write.alias .. ": " .. write.field .. "(input: $" .. name .. ") { " ..
      shape.record .. " { id } errors { path message } }"
    variables[name] = write.input
  end
  local document = "mutation Write(" .. table.concat(declarations, ", ") .. ") { " .. table.concat(selections, " ") .. " }"
  local data, err = M.query(document, variables)
  if err then
    if #writes > 1 then
      -- The request was refused as a whole (an invalid variable, say): write
      -- each record on its own, so one bad record does not sink the rest and
      -- the log names the one that fails.
      for _, write in ipairs(writes) do
        local one, oneFailed = write_chunk({ write })
        if one[write.alias] ~= nil then ids[write.alias] = one[write.alias] end
        failed = failed + oneFailed
      end
      return ids, failed
    end
    ctx.log.warn(writes[1].field .. " refused " .. tostring(writes[1].label) .. " err=" .. err, nil)
    return ids, 1
  end
  for _, write in ipairs(writes) do
    local payload = data[write.alias]
    local rejected = nil
    if payload == nil or json.isnull(payload) then
      rejected = "no payload"
    else
      rejected = M.first_error(payload.errors)
    end
    local record = payload and not json.isnull(payload) and payload[M.WRITES[write.field].record] or nil
    if rejected == nil and (record == nil or json.isnull(record)) then rejected = "no record returned" end
    if rejected then
      failed = failed + 1
      ctx.log.warn(write.field .. " rejected " .. tostring(write.label) .. " err=" .. rejected, nil)
    else
      ids[write.alias] = record.id
    end
  end
  return ids, failed
end

-- Several writes, sent in batches of at most MAX_BATCH (see write_chunk).
-- Returns alias → id for the writes that succeeded and the number that failed.
function M.write_many(writes)
  local ids, failed = {}, 0
  for _, slice in ipairs(M.chunks(writes, M.MAX_BATCH)) do
    local sliceIds, sliceFailed = write_chunk(slice)
    for alias, id in pairs(sliceIds) do ids[alias] = id end
    failed = failed + sliceFailed
  end
  return ids, failed
end

-- Stored state for one sync, or an empty table when none is stored. `schema`
-- names the data container schema; the default is sync_state.
function M.get_state(key, schema)
  local ok, container = ctx.store.get(key, schema or STATE_SCHEMA)
  if not ok then error("lift sync: state read failed: " .. tostring(container)) end
  if type(container) == "table" and type(container.data) == "table" then return container.data end
  return {}
end

-- A copy of `value` without empty tables, at any depth. The store turns an
-- empty Lua table into a JSON object, which a schema's arrays refuse (an
-- empty retry list failed this way); every reader treats a missing list or
-- map as empty.
local function compact(value)
  if type(value) ~= "table" then return value end
  local out = {}
  if #value > 0 then
    for _, item in ipairs(value) do out[#out + 1] = compact(item) end
    return out
  end
  for k, v in pairs(value) do
    local c = compact(v)
    local empty = false
    if type(c) == "table" then
      empty = true
      for _ in pairs(c) do empty = false break end
    end
    if not empty then out[k] = c end
  end
  return out
end

M.compact = compact

function M.put_state(key, state, schema)
  local ok, err = ctx.store.put(key, compact(state), schema or STATE_SCHEMA)
  if not ok then error("lift sync: state write failed: " .. tostring(err)) end
end

-- Forgets a sync's state, so its next run starts from the beginning.
function M.reset_state(key, schema)
  local previous = M.get_state(key, schema)
  local ok, err = ctx.store.delete(key, schema or STATE_SCHEMA)
  if not ok then error("lift sync: state reset failed: " .. tostring(err)) end
  return previous
end

-- A deadline check for one run: returns a function that is true once the
-- budget is spent.
function M.budget()
  local started = time.now():epoch_millis()
  return function() return time.now():epoch_millis() - started > M.BUDGET_MS end
end

-- The page size for a run: the sync's own, or a smaller one asked for by a
-- command (to test with a few records). Never larger than the sync's own.
function M.batch_size(default, options)
  if type(options) == "table" and type(options.batch) == "number" then
    local requested = math.floor(options.batch)
    if requested >= 1 and requested < default then return requested end
  end
  return default
end

return M
