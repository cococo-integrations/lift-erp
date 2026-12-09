-- Lift production dashboard → Cococo operation progress.
--
-- Lift's dashboard lists the lots ("dashboard jobs") queued at each step: a
-- quantity of one order line standing at one step. Lots are not Cococo
-- objects; they are where an order line's quantity is. Each run sweeps every
-- step that has orders, groups the lots by order, and compares each order's
-- lots with the checksum stored on the last run. An order whose lots changed,
-- appeared or left the dashboard has its new lots stored and is re-synced
-- through orders.lua, which turns lots into Operation status and quantities.
--
-- A sweep that runs out of time is discarded (nothing is stored), because a
-- partial sweep cannot tell an order that left the dashboard from one not yet
-- read. Orders still to re-sync carry over to the next run.

local sync = ctx.script.load("sync")
local lift = ctx.script.load("lift")
local mapping = ctx.script.load("mapping")
local orders = ctx.script.load("orders")

local M = {}

M.STATE_KEY = "sync:progress"
M.STATE_SCHEMA = "progress_state"

local MAX_PENDING = 2000

-- Folds one page of dashboard orders into `board`:
-- orderNumber → orderLineId (text) → list of lots. Lots are keyed by
-- jobLineId so an order listed at several steps is not counted twice.
function M.collect(board, seen, dashboardOrders)
  for _, order in ipairs(dashboardOrders) do
    local orderNumber = order.orderNumber
    if type(orderNumber) == "string" and orderNumber ~= "" then
      board[orderNumber] = board[orderNumber] or {}
      for _, line in ipairs(order.lines or {}) do
        local jobLineId = mapping.v(line.jobLineId)
        if jobLineId ~= nil and not seen[jobLineId] then
          seen[jobLineId] = true
          local lineId = tostring(mapping.v(line.orderLineId))
          local lots = board[orderNumber][lineId] or {}
          lots[#lots + 1] = {
            jobId = mapping.v(line.jobId),
            jobLineId = jobLineId,
            stepId = mapping.v(line.stepId),
            quantity = mapping.number(line.mfgQty) or 0,
            timer = line.timerStarted == true,
            machine = mapping.text(line.machineName),
            machineId = mapping.v(line.machineId),
          }
          board[orderNumber][lineId] = lots
        end
      end
    end
  end
end

-- Reads the whole dashboard. Returns the board, or nil when the budget ran
-- out before every step was read.
function M.sweep(spent)
  local board, seen = {}, {}
  for _, step in ipairs(lift.dashboard_steps()) do
    local stepId = mapping.v(step.stepId)
    if stepId ~= nil and (mapping.number(step.orderCount) or 0) > 0 then
      local offset = 0
      while true do
        if spent() then return nil end
        local page = lift.dashboard_orders(stepId, offset, 200)
        M.collect(board, seen, page.orders)
        if not page.hasMore or #page.orders == 0 then break end
        offset = offset + #page.orders
      end
    end
  end
  return board
end

-- Compares a fresh board with the stored checksums. Returns the new
-- checksums and the order numbers whose lots changed, appeared or left.
function M.diff(board, onBoard)
  local checksums, changed = {}, {}
  for orderNumber, lines in pairs(board) do
    local sum = mapping.checksum(orders.lots_text(lines))
    checksums[orderNumber] = sum
    if onBoard[orderNumber] ~= sum then changed[#changed + 1] = orderNumber end
  end
  for orderNumber in pairs(onBoard) do
    if checksums[orderNumber] == nil then changed[#changed + 1] = orderNumber end
  end
  table.sort(changed)
  return checksums, changed
end

local function add_pending(pending, orderNumber)
  for _, existing in ipairs(pending) do if existing == orderNumber then return end end
  if #pending < MAX_PENDING then pending[#pending + 1] = orderNumber end
end

function M.run(options, config)
  local started = time.now():epoch_millis()
  local spent = sync.budget()
  local state = sync.get_state(M.STATE_KEY, M.STATE_SCHEMA)
  local onBoard = type(state.onBoard) == "table" and state.onBoard or {}
  local pending = {}
  for _, orderNumber in ipairs(state.pending or {}) do add_pending(pending, orderNumber) end
  local result = { swept = false, onBoard = 0, changed = 0, resynced = 0, failed = 0 }

  local board = M.sweep(spent)
  if board ~= nil then
    local checksums, changed = M.diff(board, onBoard)
    for _, orderNumber in ipairs(changed) do
      local lines = board[orderNumber]
      if lines ~= nil then
        sync.put_state(orders.lots_key(orderNumber), { lines = lines }, orders.LOTS_SCHEMA)
      else
        sync.reset_state(orders.lots_key(orderNumber), orders.LOTS_SCHEMA)
      end
      add_pending(pending, orderNumber)
    end
    onBoard = checksums
    result.swept = true
    result.changed = #changed
    -- Stored before any order is written, so a failure below loses nothing.
    sync.put_state(M.STATE_KEY, { onBoard = onBoard, pending = pending }, M.STATE_SCHEMA)
  else
    ctx.log.warn("progress: dashboard sweep ran out of time; nothing stored this run", nil)
  end
  for _ in pairs(onBoard) do result.onBoard = result.onBoard + 1 end

  local remaining = {}
  if #pending > 0 then
    local run = orders.context(config)
    for _, orderNumber in ipairs(pending) do
      if spent() then
        remaining[#remaining + 1] = orderNumber
      else
        local outcome = orders.sync_one(run, { orderNumber = orderNumber })
        result.resynced = result.resynced + 1
        if outcome == "failed" or outcome == "no_customer" then
          result.failed = result.failed + 1
          remaining[#remaining + 1] = orderNumber
        end
      end
    end
  end
  sync.put_state(M.STATE_KEY, { onBoard = onBoard, pending = remaining }, M.STATE_SCHEMA)
  result.pending = #remaining
  result.timing = orders.timing(started)
  ctx.log.info("progress swept=" .. tostring(result.swept) .. " onBoard=" .. tostring(result.onBoard) ..
    " changed=" .. tostring(result.changed) .. " resynced=" .. tostring(result.resynced) ..
    " pending=" .. tostring(result.pending) .. " " .. orders.timing_text(result.timing), nil)
  return result
end

return M
