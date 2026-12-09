-- A raw, read-only request to Lift: every sync reads through it, and lift_get
-- returns exactly what Lift sent, so an unexpected shape or a server error can
-- be seen. GET only: nothing here can change Lift.

local M = {}

local MAX_TEXT = 20000

-- A relative Lift path such as /api/v1/order-management/order-headers.
local function check_path(path)
  if type(path) ~= "string" or not string.match(path, "^/[%w%-%._~/{}]*$") then
    error("lift raw: path must be a relative Lift path starting with /")
  end
  if string.find(path, "..", 1, true) or string.find(path, "//", 1, true) then
    error("lift raw: path may not contain .. or //")
  end
  return path
end

-- Query values must be plain scalars; they are sent as given.
local function check_query(query)
  local clean = {}
  if query == nil or json.isnull(query) then return clean end
  if type(query) ~= "table" then error("lift raw: query must be an object") end
  for key, value in pairs(query) do
    local kind = type(value)
    if type(key) ~= "string" or (kind ~= "string" and kind ~= "number" and kind ~= "boolean") then
      error("lift raw: query values must be strings, numbers or booleans")
    end
    clean[key] = value
  end
  return clean
end

-- The first `limit` items of an array, and how many there were.
local function head(items, limit)
  local kept = {}
  for i = 1, math.min(#items, limit) do kept[i] = items[i] end
  return kept, #items
end

-- Cuts a large body down for inspection: a top-level array, or each array
-- directly under a top-level object, keeps its first `limit` items. Returns the
-- trimmed body and the original item counts.
function M.trim(body, limit)
  if type(body) ~= "table" or json.isnull(body) then return body, nil end
  if #body > 0 then
    local kept, count = head(body, limit)
    return kept, { items = count }
  end
  local counts = {}
  for key, value in pairs(body) do
    if type(value) == "table" and not json.isnull(value) and #value > 0 then
      body[key], counts[key] = head(value, limit)
    end
  end
  return body, counts
end

function M.get(input, config)
  if type(input) ~= "table" then error("lift raw: input must be an object with a path") end
  if type(config.username) ~= "string" or type(config.password) ~= "string" then
    error("lift raw: configuration is missing username or password")
  end
  local ok, response = ctx.device.http("lift", {
    method = "GET",
    path = check_path(input.path),
    query = check_query(input.query),
    headers = { Accept = "application/json" },
    auth = { basic = { username = config.username, password = config.password } },
    timeoutMs = 30000,
  })
  if not ok then error("lift raw: request failed: " .. tostring(response)) end
  local text = response.body or ""
  local result = { status = response.status, contentType = response.headers["content-type"] or response.headers["Content-Type"], bytes = #text }
  local decoded, value = pcall(json.decode, text)
  if decoded and value ~= nil then
    if type(input.limit) == "number" and input.limit >= 1 then
      result.body, result.counts = M.trim(value, math.floor(input.limit))
    else
      result.body = value
    end
  else
    -- Not JSON (an HTML error page, say): return the start of it as text.
    result.text = string.sub(text, 1, MAX_TEXT)
    result.truncated = #text > MAX_TEXT
  end
  return result
end

return M
