-- Lift → Cococo mapping rules for orders and production, with no I/O: every
-- function here takes Lift data (and the mapping configuration) and returns
-- Cococo inputs or decisions. The syncs (orders.lua, progress.lua) do the
-- reading and writing.
--
-- Principles: a Cococo Job is one produced thing; a Component is a part of it,
-- never a whole product. Lift kits become Job groups by default; a kit
-- configured as "assembly" becomes one Job whose children are Components.
-- Lift dashboard lots are progress on Operations, never objects of their own.
--
-- Everything that differs between Lift installations is configuration (the
-- instance's `mapping` JSON), merged over the defaults below.

local M = {}

-- Defaults, derived from a reference Lift installation (job flow 1006). Step overrides and
-- operation kinds are keyed by Lift stepNameCode (portable across
-- installations more often than stepId); a stepId key, as a string, wins.
M.DEFAULTS = {
  -- Lift orderStatusCode → Cococo JobStatus.
  statusCodes = {
    WAITING_FOR_INFO = "WAITING",
    SITE_SURVEY = "CONFIRMED", PRODUCTION_APPROVAL = "CONFIRMED", IN_SCHEDULING = "CONFIRMED", DESIGN = "CONFIRMED",
    PENDING_ART = "PREPRESS", PENDING_ART_APPROVAL = "PREPRESS", TO_BE_PROOFED = "PREPRESS",
    ON_PRESS_PROOF = "PREPRESS", APPROVED = "PREPRESS", COLOR_TEST = "PREPRESS", TO_BE_RIPPED = "PREPRESS",
    READY_TO_PRINT = "PRESS",
    IN_PRODUCTION = "POSTPRESS", IN_BINDERY = "POSTPRESS", ["IN_Q.C."] = "POSTPRESS",
    TO_BE_MAILED = "PACKING", IN_PACKING = "PACKING", READY_TO_SHIP = "PACKING",
    EMAIL_DIGITAL = "PACKING", READY_FOR_PICKUP = "PACKING",
    TO_BE_INSTALLED = "SHIPPED", SHIPPED = "SHIPPED",
    INVOICED = "COMPLETED",
    CANCELED = "CANCELLED",
  },
  -- Per-step JobStatus overrides (stepNameCode or stepId).
  stepStatus = {
    CREATE_SCREEN = "PREPRESS",
    ["PRE-PRINT_MOUNT"] = "PRESS",
    ["PRE-PRINT_CUT"] = "PRESS",
  },
  -- Step → Cococo OperationKind. A step not listed becomes no Operation.
  -- "CUSTOM" keeps the step, named by its Lift step name.
  operationKinds = {
    RIP_ART = "CUSTOM", CREATE_SCREEN = "CUSTOM", ["PRE-PRINT_MOUNT"] = "CUSTOM", ["PRE-PRINT_CUT"] = "PRECUTTING",
    PRINT = "PRINTING", PREPRODUCTION_QC = "CUSTOM", SUBLIMATION = "CUSTOM", LAMINATE = "LAMINATING",
    MEASURE = "CUSTOM", ["PRE-MASK_A"] = "CUSTOM", ["PRE-CUT_MOUNT"] = "CUSTOM", CUT = "CUTTING",
    CLEAR_COAT = "FLOOD_COATING", FOLDING = "FOLDING", BINDERY = "BINDING", BINDERY_STITCHING = "STITCHING",
    SEWING = "SEWING", WELDING = "CUSTOM", WEEDING = "CUSTOM", ["PRE-MASK"] = "CUSTOM", GROMMET = "EYELETS",
    WEBBING = "CUSTOM", KEDER = "CUSTOM", MOUNTING = "CUSTOM", BUILDING = "CUSTOM", SPECIAL_FINISHING = "CUSTOM",
    HAND_ASSEMBLY = "CUSTOM", DYESUB_FINISHING = "CUSTOM", ["Q.C."] = "CUSTOM", ROLL_ON_CORE = "REWINDING",
    MAILING = "PACKING", PACK = "PACKING", WEIGH = "PACKING", LABELING = "CUSTOM",
  },
  -- Line attributes are matched by their Lift label (fieldLabels=line).
  dimensions = { width = "Width (in)", height = "Height (in)", unit = "IN" },
  -- Label of the line flex field holding a product code / SKU; nil for none.
  productCodeLabel = "Product Code",
  -- "group" (bundle → Job group) or "assembly" (one Job, children are Components).
  kitMode = "group",
  -- Per-kit overrides, keyed by the parent line's Lift product id or name.
  kitModes = {},
  -- Assembly mode: ComponentKind per child product id or name; default OTHER.
  componentKinds = {},
  -- Is a kit parent line a Job of its own: "always", "if_routed", "never".
  kitParentJob = "if_routed",
  -- Cococo currency code for orders; nil leaves the platform default.
  currency = nil,
}

local ORDER_STATUS = {
  WAITING = "ON_HOLD", DRAFT = "CONFIRMED", CONFIRMED = "CONFIRMED", PREPRESS = "CONFIRMED",
  PRESS = "IN_PRODUCTION", POSTPRESS = "IN_PRODUCTION", PACKING = "IN_PRODUCTION",
  SHIPPED = "SHIPPED", COMPLETED = "COMPLETED", CANCELLED = "CANCELLED",
}

-- Mapping configuration: the defaults with the instance's JSON merged over
-- them. Map-valued keys merge entry by entry; other keys replace.
function M.config(raw)
  local given = raw
  if type(raw) == "string" then
    local text = string.trim(raw)
    if text == "" then
      given = {}
    else
      local ok, decoded = pcall(json.decode, text)
      if not ok or type(decoded) ~= "table" then error("lift mapping: configuration is not a JSON object") end
      given = decoded
    end
  end
  if given == nil or json.isnull(given) then given = {} end
  local cfg = {}
  for key, value in pairs(M.DEFAULTS) do
    if type(value) == "table" then cfg[key] = table.merge({}, value) else cfg[key] = value end
  end
  for key, value in pairs(given) do
    if type(value) == "table" and type(cfg[key]) == "table" and key ~= "dimensions" then
      for k, v in pairs(value) do cfg[key][k] = v end
    elseif type(value) == "table" and key == "dimensions" then
      cfg.dimensions = table.merge(table.merge({}, M.DEFAULTS.dimensions), value)
    else
      cfg[key] = value
    end
  end
  return cfg
end

-- ---------------------------------------------------------------- Lift values

-- The raw value of a Lift field: flat in basic mode, `{ value, … }` in
-- detailed mode or with labels. nil for missing or JSON null.
function M.v(field)
  if field == nil or json.isnull(field) then return nil end
  if type(field) == "table" then
    local value = field.value
    if value == nil or json.isnull(value) then return nil end
    return value
  end
  return field
end

-- A field's display text (detailed mode), else its value as text.
function M.display(field)
  if type(field) == "table" then
    local shown = field.displayValue
    if shown ~= nil and not json.isnull(shown) and tostring(shown) ~= "" then return tostring(shown) end
  end
  local value = M.v(field)
  if value == nil then return nil end
  return tostring(value)
end

function M.number(field)
  local value = M.v(field)
  if type(value) == "number" then return value end
  if type(value) == "string" then return tonumber(string.trim(value)) end
  return nil
end

function M.text(field)
  local value = M.v(field)
  if value == nil then return nil end
  local text = string.trim(tostring(value))
  if text == "" then return nil end
  return text
end

-- A Lift date ("2026-12-31", or with a time) as ISO8601, or nil.
function M.iso(field)
  local text = M.text(field)
  if text == nil then return nil end
  if string.match(text, "^%d%d%d%d%-%d%d%-%d%d$") then return text .. "T00:00:00Z" end
  return text
end

-- ---------------------------------------------------------------- Line numbers

-- Lift line number × 100, rounded: 1 → 100, 1.01 → 101. Cococo line numbers
-- are integers; this keeps them stable and kit children beside their parent.
function M.line_key(number)
  return math.floor(number * 100 + 0.5)
end

-- The Lift line number as Lift writes it: "1", "1.01".
function M.line_label(number)
  local key = M.line_key(number)
  if key % 100 == 0 then return tostring(key // 100) end
  return string.format("%d.%02d", key // 100, key % 100)
end

-- True when the number has more than two decimals (a kit inside a kit, if
-- Lift numbers those deeper; not seen so far).
function M.too_deep(number)
  return math.abs(number * 100 - M.line_key(number)) > 1e-6
end

-- Lines of one order with their kit roles. Returns a list in Lift order:
--   { line, number, key, label, id, role, parent }
-- role: "single" (no children), "parent" (has children), "child", or
-- "unsupported" (deeper numbering). parent is the parent entry for children.
function M.structure(orderLines)
  local entries, byKey = {}, {}
  for _, line in ipairs(orderLines or {}) do
    local number = M.number(line.lineNumber)
    local id = M.v(line.orderLineId)
    if number ~= nil and id ~= nil then
      local entry = { line = line, number = number, key = M.line_key(number), label = M.line_label(number), id = id }
      if M.too_deep(number) then entry.role = "unsupported" else entry.role = "single" end
      entries[#entries + 1] = entry
      if entry.role ~= "unsupported" then byKey[entry.key] = entry end
    end
  end
  for _, entry in ipairs(entries) do
    if entry.role == "single" and entry.key % 100 ~= 0 then
      local parent = byKey[(entry.key // 100) * 100]
      if parent ~= nil then
        entry.role = "child"
        entry.parent = parent
        parent.role = "parent"
        parent.children = parent.children or {}
        parent.children[#parent.children + 1] = entry
      else
        entry.role = "unsupported"
      end
    end
  end
  table.sort(entries, function(a, b) return a.key < b.key end)
  return entries
end

-- "group" or "assembly" for a kit parent entry.
function M.kit_mode(entry, cfg)
  local line = entry.line
  local productId = M.v(line.product)
  local productName = M.display(line.product)
  local mode = (productId ~= nil and cfg.kitModes[tostring(productId)]) or (productName ~= nil and cfg.kitModes[productName]) or cfg.kitMode
  if mode ~= "assembly" then return "group" end
  return "assembly"
end

-- ---------------------------------------------------------------- Steps

-- Lift steps keyed by stepId: { id, number, name, code, statusCode, flags }.
function M.steps(list)
  local byId = {}
  for _, step in ipairs(list or {}) do
    local id = M.v(step.stepId)
    if id ~= nil then
      byId[id] = {
        id = id,
        number = M.number(step.stepNumber) or 0,
        name = M.text(step.stepName) or tostring(id),
        code = M.text(step.stepNameCode),
        statusCode = M.text(step.orderStatusCode),
        completed = step.isCompletedStep == "Y",
        canceled = step.isCanceledStep == "Y",
        shipping = step.isShippingStep == "Y",
        invoice = step.isInvoiceStep == "Y",
      }
    end
  end
  return byId
end

local function by_step(map, step)
  if step == nil then return nil end
  local value = map[tostring(step.id)]
  if value == nil and step.code ~= nil then value = map[step.code] end
  return value
end

-- The Cococo JobStatus for a line at Lift step `stepId`. Returns the status
-- and, for EXCEPTION, the reason.
function M.job_status(stepId, steps, cfg)
  if stepId == -1 then return "CANCELLED" end
  local step = steps[stepId]
  if step == nil then return "EXCEPTION", "unknown Lift step " .. tostring(stepId) end
  local override = by_step(cfg.stepStatus, step)
  if override ~= nil then return override end
  if step.canceled then return "CANCELLED" end
  if step.completed then return "COMPLETED" end
  if step.invoice then return "SHIPPED" end
  if step.shipping then return "PACKING" end
  local mapped = step.statusCode and cfg.statusCodes[step.statusCode]
  if mapped ~= nil then return mapped end
  return "EXCEPTION", "no status mapping for Lift step " .. tostring(step.id) .. " (" .. tostring(step.code) .. ")"
end

-- The Ship-flag step's number, or nil when the flow has none.
function M.ship_number(steps)
  for _, step in pairs(steps) do
    if step.shipping then return step.number end
  end
  return nil
end

-- The Cococo OrderStatus: from the header's step, then PARTIALLY_SHIPPED when
-- some active lines have reached the Ship step and others have not. nil means
-- leave the order's status as it is (the header's step has no mapping).
function M.order_status(header, entries, steps, cfg)
  local jobStatus = M.job_status(M.v(header.orderStatus), steps, cfg)
  local status = ORDER_STATUS[jobStatus]
  if status == nil then return nil end
  if status == "IN_PRODUCTION" or status == "SHIPPED" then
    local ship = M.ship_number(steps)
    if ship ~= nil then
      local before, after = 0, 0
      for _, entry in ipairs(entries) do
        local lineStep = M.v(entry.line.lineStatus)
        local step = steps[lineStep]
        if lineStep ~= -1 and step ~= nil and not step.canceled then
          if step.number >= ship then after = after + 1 else before = before + 1 end
        end
      end
      if after > 0 and before > 0 then return "PARTIALLY_SHIPPED" end
    end
  end
  return status
end

-- The OperationKind for a step, or nil when the step is not an Operation.
function M.operation_kind(step, cfg)
  return by_step(cfg.operationKinds, step)
end

-- ---------------------------------------------------------------- Inputs

local function find_labelled(line, label)
  if label == nil then return nil end
  for i = 1, 4 do
    local field = line["attribute" .. i]
    if type(field) == "table" and field.label == label then return M.number(field) end
  end
  return nil
end

local function flex_labelled(line, label)
  if label == nil or type(line.flexFields) ~= "table" then return nil end
  for _, field in pairs(line.flexFields) do
    if type(field) == "table" and field.label == label then return M.text(field) end
  end
  return nil
end

-- { width, height, unit } from the labelled line attributes, or nil.
function M.dimensions(line, cfg)
  local width = find_labelled(line, cfg.dimensions.width)
  local height = find_labelled(line, cfg.dimensions.height)
  if width == nil or height == nil then return nil end
  return { width = width, height = height, unit = cfg.dimensions.unit }
end

function M.product_name(line)
  return M.display(line.product) or ("Lift product " .. tostring(M.v(line.product)))
end

function M.order_input(header, entries, steps, cfg, ids)
  local total = 0
  for _, entry in ipairs(entries) do total = total + (M.number(entry.line.extendedPrice) or 0) end
  local input = {
    id = ids.orderId,
    orderNumber = M.text(header.orderNumber) or tostring(M.v(header.headerId)),
    externalId = tostring(M.v(header.headerId)),
    customerId = ids.customerId,
    poReference = M.text(header.poNumber),
    orderDate = M.iso(header.creationDate),
    requiredDeliveryDate = M.iso(header.dueDate),
    promisedDeliveryDate = M.iso(header.shipDate),
    subtotalAmount = total,
    totalAmount = total,
    currency = cfg.currency,
    notes = M.text(header.orderTitle),
    tags = { "lift" },
  }
  local status = M.order_status(header, entries, steps, cfg)
  if status ~= nil then input.status = status end
  local orderType = M.display(header.orderType)
  if orderType ~= nil then input.tags[#input.tags + 1] = "lift:orderType:" .. orderType end
  return input
end

function M.group_key(entry)
  local parent = entry.role == "child" and entry.parent or entry
  if parent.role ~= "parent" then return nil end
  return "lift-kit:" .. tostring(parent.id)
end

function M.order_line_input(entry, cfg, ids)
  local line = entry.line
  local material = M.display(line.material)
  local size = M.dimensions(line, cfg)
  local parts = { "Lift line " .. entry.label }
  if material ~= nil then parts[#parts + 1] = material end
  if size ~= nil then parts[#parts + 1] = tostring(size.width) .. " × " .. tostring(size.height) .. " " .. string.lower(size.unit) end
  return {
    id = ids.lineId,
    orderId = ids.orderId,
    lineNumber = entry.key,
    sortOrder = entry.key,
    productName = M.product_name(line),
    productSku = flex_labelled(line, cfg.productCodeLabel),
    description = table.concat(parts, " · "),
    quantity = math.floor(M.number(line.quantity) or 0),
    unitPrice = M.number(line.unitPrice) or 0,
    lineTotal = M.number(line.extendedPrice) or 0,
    currency = cfg.currency,
    groupKey = M.group_key(entry),
    jobId = ids.jobId,
  }
end

function M.job_input(header, entry, steps, cfg, ids)
  local line = entry.line
  local status = M.job_status(M.v(line.lineStatus), steps, cfg)
  local tags = { "lift" }
  if entry.role == "parent" then tags[#tags + 1] = "lift:kit-parent" end
  if entry.role == "child" then tags[#tags + 1] = "lift:kit-child" end
  return {
    id = ids.jobId,
    externalId = tostring(entry.id),
    name = M.product_name(line),
    jobNumber = (M.text(header.orderNumber) or "") .. "-" .. entry.label,
    quantity = math.floor(M.number(line.quantity) or 0),
    dueAt = M.iso(line.shipDate) or M.iso(header.dueDate),
    status = status,
    description = M.text(header.orderTitle),
    billingCustomerId = ids.customerId,
    deliveryCustomerId = ids.customerId,
    jobGroupId = ids.jobGroupId,
    tags = tags,
  }
end

-- The Component for an entry. `kind` MAIN for a Job's own piece, otherwise the
-- configured kind of an assembly child.
function M.component_input(entry, cfg, ids, kind)
  local line = entry.line
  local input = {
    id = ids.componentId,
    jobId = ids.jobId,
    externalId = ids.componentExternalId,
    name = M.product_name(line),
    kind = kind,
    quantity = math.floor(M.number(line.quantity) or 0),
    sortOrder = entry.key,
  }
  local size = M.dimensions(line, cfg)
  if size ~= nil then
    input.finishedSize = {
      width = { value = size.width, unit = size.unit },
      height = { value = size.height, unit = size.unit },
    }
  end
  local material = M.display(line.material)
  if material ~= nil then input.media = { name = material } end
  return input
end

function M.component_kind(entry, cfg)
  local productId = M.v(entry.line.product)
  local productName = M.display(entry.line.product)
  return (productId ~= nil and cfg.componentKinds[tostring(productId)]) or
    (productName ~= nil and cfg.componentKinds[productName]) or "OTHER"
end

-- ---------------------------------------------------------------- Routes

-- The steps a line's Operations cover, sorted by step number: every step from
-- its order-machines rows and every step its dashboard lots stand at, keeping
-- only steps with an OperationKind. Each: { step, kind, machine, machineId }.
function M.route(machineRows, lots, steps, cfg)
  local byStep = {}
  local function add(stepId, machine, machineId)
    local step = steps[stepId]
    if step == nil then return end
    local kind = M.operation_kind(step, cfg)
    if kind == nil then return end
    local stop = byStep[stepId]
    if stop == nil then
      stop = { step = step, kind = kind }
      byStep[stepId] = stop
    end
    if machine ~= nil and stop.machine == nil then
      stop.machine = machine
      stop.machineId = machineId
    end
  end
  for _, row in ipairs(machineRows or {}) do add(M.v(row.stepId), M.text(row.machine), M.v(row.machineId)) end
  for _, lot in ipairs(lots or {}) do add(lot.stepId, lot.machine, lot.machineId) end
  local route = {}
  for _, stop in pairs(byStep) do route[#route + 1] = stop end
  table.sort(route, function(a, b)
    if a.step.number == b.step.number then return a.step.id < b.step.id end
    return a.step.number < b.step.number
  end)
  return route
end

-- Status and quantities for one Operation at `stop`, for a line of quantity
-- `quantity` at Lift step `lineStepId` with dashboard lots `lots`
-- ({ jobId, jobLineId, stepId, quantity, timer }).
function M.progress(stop, quantity, lineStepId, lots, steps)
  if lineStepId == -1 then return { status = "CANCELLED", atStep = 0, done = 0 } end
  local lineStep = steps[lineStepId]
  if lineStep ~= nil and lineStep.canceled then return { status = "CANCELLED", atStep = 0, done = 0 } end
  local number = stop.step.number
  local lineNumber = lineStep and lineStep.number or nil
  if lots == nil or #lots == 0 then
    if lineNumber ~= nil and lineNumber > number then
      return { status = "COMPLETED", atStep = 0, done = quantity }
    end
    return { status = "PENDING", atStep = 0, done = 0 }
  end
  local atStep, later, onBoard, timer = 0, 0, 0, false
  local mine = {}
  for _, lot in ipairs(lots) do
    onBoard = onBoard + lot.quantity
    local step = steps[lot.stepId]
    if lot.stepId == stop.step.id then
      atStep = atStep + lot.quantity
      if lot.timer then timer = true end
      mine[#mine + 1] = { jobId = lot.jobId, jobLineId = lot.jobLineId, quantity = lot.quantity }
    elseif step ~= nil and step.number > number then
      later = later + lot.quantity
    end
  end
  local done = later
  local off = quantity - onBoard
  if off > 0 and lineNumber ~= nil and lineNumber > number then done = done + off end
  local status = "PENDING"
  if done >= quantity and quantity > 0 then
    status = "COMPLETED"
  elseif atStep > 0 and timer then
    status = "RUNNING"
  elseif atStep > 0 then
    status = "AVAILABLE"
  end
  return { status = status, atStep = atStep, done = done, lots = mine }
end

-- Cococo's JSONMap carries string values only: numbers become text, and
-- missing values are left out.
function M.string_map(values)
  local map = {}
  for key, value in pairs(values) do
    if value ~= nil and not json.isnull(value) then
      if type(value) == "number" and value == math.floor(value) then
        map[key] = string.format("%d", value)
      else
        map[key] = tostring(value)
      end
    end
  end
  return map
end

function M.operation_input(entry, stop, progress, ids)
  local name = stop.step.name
  if stop.machine ~= nil then name = name .. " · " .. stop.machine end
  local input = {
    id = ids.operationId,
    jobId = ids.jobId,
    componentId = ids.componentId,
    externalId = tostring(entry.id) .. ":" .. tostring(stop.step.id),
    name = name,
    kind = stop.kind,
    status = progress.status,
    productionQuantity = math.floor(M.number(entry.line.quantity) or 0),
    -- Lift's line quantity counts finished pieces. Cococo requires the unit
    -- once it plans waste for the operation's kind (seen for PRINTING).
    quantityUnit = "PC",
    sortOrder = math.floor(stop.step.number * 100 + 0.5),
    metadata = M.string_map({
      liftOrderLineId = entry.id,
      liftStepId = stop.step.id,
      liftStepNumber = stop.step.number,
      liftMachine = stop.machine,
      liftMachineId = stop.machineId,
      qtyAtStep = progress.atStep,
      qtyDone = progress.done,
      lots = (progress.lots ~= nil and #progress.lots > 0) and json.encode(progress.lots) or nil,
    }),
  }
  if stop.kind == "CUSTOM" then input.customKind = stop.step.name end
  return input
end

-- Should this entry have a Job of its own? `routed` says whether the line has
-- any order-machines rows or dashboard lots.
function M.has_job(entry, cfg, routed, mode)
  if entry.role == "unsupported" then return false end
  if entry.role == "child" then return mode ~= "assembly" end
  if entry.role == "parent" then
    if mode == "assembly" then return true end
    if cfg.kitParentJob == "always" then return true end
    if cfg.kitParentJob == "never" then return false end
    return routed
  end
  return true
end

-- A short checksum of a text (32-bit polynomial, as 8 hex digits). Not
-- cryptographic: it only tells "changed" from "unchanged" in stored state.
function M.checksum(text)
  local a, b = 0, 0
  for i = 1, #text do
    local byte = string.byte(text, i) or 0
    a = (a * 31 + byte) % 65536
    b = (b * 37 + byte + i) % 65536
  end
  return string.format("%04x%04x%x", a, b, #text % 4096)
end

-- The text a fingerprint is taken of: every Lift field the mapping reads from
-- one order, plus `extra` (its lots and the mapping configuration).
function M.fingerprint_text(header, extra)
  local parts = {
    tostring(M.v(header.orderStatus)), tostring(M.text(header.orderTitle)), tostring(M.text(header.poNumber)),
    tostring(M.text(header.dueDate)), tostring(M.text(header.shipDate)), tostring(M.v(header.customer)),
    tostring(M.text(header.creationDate)), tostring(M.v(header.orderType)), tostring(M.text(header.orderNumber)),
  }
  for _, line in ipairs(header.orderLines or {}) do
    parts[#parts + 1] = table.concat({
      tostring(M.v(line.orderLineId)), tostring(M.v(line.lineNumber)), tostring(M.v(line.lineStatus)),
      tostring(M.v(line.quantity)), tostring(M.v(line.product)), tostring(M.v(line.material)),
      tostring(M.v(line.unitPrice)), tostring(M.v(line.extendedPrice)), tostring(M.v(line.shipDate)),
      tostring(M.v(line.attribute1)), tostring(M.v(line.attribute2)),
      tostring(M.v(line.attribute3)), tostring(M.v(line.attribute4)),
    }, ",")
  end
  if extra ~= nil then parts[#parts + 1] = extra end
  return table.concat(parts, "|")
end

-- A compact fingerprint of what the sync maps from one order, so an unchanged
-- order is not written again.
function M.fingerprint(header, extra)
  return M.checksum(M.fingerprint_text(header, extra))
end

return M
