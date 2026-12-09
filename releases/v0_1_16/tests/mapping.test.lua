local t = require("test")
local subject = require("cococo.subject")

-- A slice of a reference installation's job flow 1006, as Lift's steps endpoint returns it.
local STEPS = {
  { stepId = 1057, stepNumber = 1, stepName = "Waiting For Info", stepNameCode = "WAITING_FOR_INFO", orderStatusCode = "WAITING_FOR_INFO", isCompletedStep = "N", isCanceledStep = "N", isShippingStep = "N", isInvoiceStep = "N" },
  { stepId = 1040, stepNumber = 6, stepName = "Obtain Art", stepNameCode = "OBTAIN_ART", orderStatusCode = "PENDING_ART", isCompletedStep = "N", isCanceledStep = "N", isShippingStep = "N", isInvoiceStep = "N" },
  { stepId = 1056, stepNumber = 7.05, stepName = "Approved", stepNameCode = "APPROVED", orderStatusCode = "APPROVED", isCompletedStep = "N", isCanceledStep = "N", isShippingStep = "N", isInvoiceStep = "N" },
  { stepId = 1004, stepNumber = 10, stepName = "Rip Art", stepNameCode = "RIP_ART", orderStatusCode = "TO_BE_RIPPED", isCompletedStep = "N", isCanceledStep = "N", isShippingStep = "N", isInvoiceStep = "N" },
  { stepId = 1101, stepNumber = 13, stepName = "Pre-Print Cut", stepNameCode = "PRE-PRINT_CUT", orderStatusCode = "IN_PRODUCTION", isCompletedStep = "N", isCanceledStep = "N", isShippingStep = "N", isInvoiceStep = "N" },
  { stepId = 1005, stepNumber = 14, stepName = "Print", stepNameCode = "PRINT", orderStatusCode = "READY_TO_PRINT", isCompletedStep = "N", isCanceledStep = "N", isShippingStep = "N", isInvoiceStep = "N" },
  { stepId = 1043, stepNumber = 15.07, stepName = "Cut", stepNameCode = "CUT", orderStatusCode = "IN_PRODUCTION", isCompletedStep = "N", isCanceledStep = "N", isShippingStep = "N", isInvoiceStep = "N" },
  { stepId = 1012, stepNumber = 15.28, stepName = "Pack", stepNameCode = "PACK", orderStatusCode = "IN_PACKING", isCompletedStep = "N", isCanceledStep = "N", isShippingStep = "N", isInvoiceStep = "N" },
  { stepId = 1013, stepNumber = 15.29, stepName = "Ship", stepNameCode = "SHIP", orderStatusCode = "READY_TO_SHIP", isCompletedStep = "N", isCanceledStep = "N", isShippingStep = "Y", isInvoiceStep = "N" },
  { stepId = 1019, stepNumber = 17, stepName = "Invoice", stepNameCode = "INVOICE", orderStatusCode = "SHIPPED", isCompletedStep = "N", isCanceledStep = "N", isShippingStep = "N", isInvoiceStep = "Y" },
  { stepId = 1020, stepNumber = 18, stepName = "Completed", stepNameCode = "COMPLETED", orderStatusCode = "INVOICED", isCompletedStep = "Y", isCanceledStep = "N", isShippingStep = "N", isInvoiceStep = "N" },
  { stepId = 1055, stepNumber = 19, stepName = "Canceled", stepNameCode = "CANCELED", orderStatusCode = "CANCELED", isCompletedStep = "N", isCanceledStep = "Y", isShippingStep = "N", isInvoiceStep = "N" },
  { stepId = 9999, stepNumber = 20, stepName = "Mystery", stepNameCode = "MYSTERY", orderStatusCode = "SOMETHING_NEW", isCompletedStep = "N", isCanceledStep = "N", isShippingStep = "N", isInvoiceStep = "N" },
}

local function w(value, extra)
  local field = { value = value }
  for k, v in pairs(extra or {}) do field[k] = v end
  return field
end

-- A detailed-mode line, as order-headers returns it with fieldLabels=line.
local function line(id, number, status, quantity, extra)
  local result = {
    orderLineId = w(id), lineNumber = w(number), lineStatus = w(status), quantity = w(quantity),
    product = w(500 + id % 100, { displayValue = "Product " .. tostring(id) }),
    material = w(335314, { displayValue = "FLATMAXX" }),
    attribute1 = w("89.75", { label = "Height (in)" }),
    attribute2 = w("33.5", { label = "Width (in)" }),
    attribute4 = w("20.8793", { label = "Total SQFT" }),
    unitPrice = w(10), extendedPrice = w(10 * quantity), shipDate = w("2026-12-31"),
  }
  for k, v in pairs(extra or {}) do result[k] = v end
  return result
end

local function load()
  local mapping = subject.load()
  return mapping, mapping.config(nil), mapping.steps(STEPS)
end

t.it("merges instance configuration over the defaults", function()
  local mapping = subject.load()
  local cfg = mapping.config('{"currency":"USD","stepStatus":{"PRINT":"PREPRESS"},"dimensions":{"unit":"MILLIMETER"}}')
  t.expect(cfg.currency):eq("USD")
  t.expect(cfg.stepStatus.PRINT):eq("PREPRESS")
  t.expect(cfg.stepStatus.CREATE_SCREEN):eq("PREPRESS")
  t.expect(cfg.dimensions.unit):eq("MILLIMETER")
  t.expect(cfg.dimensions.width):eq("Width (in)")
  t.expect(mapping.config("").kitMode):eq("group")
  t.expect((pcall(mapping.config, "[1,"))):eq(false)
end)

t.it("numbers order lines by Lift line number × 100", function()
  local mapping = load()
  t.expect(mapping.line_key(1)):eq(100)
  t.expect(mapping.line_key(1.01)):eq(101)
  t.expect(mapping.line_key(15.29)):eq(1529)
  t.expect(mapping.line_label(2)):eq("2")
  t.expect(mapping.line_label(3.02)):eq("3.02")
  t.expect(mapping.too_deep(1.01)):eq(false)
  t.expect(mapping.too_deep(1.011)):eq(true)
end)

t.it("finds kit parents and children from the line numbers alone", function()
  local mapping = load()
  local entries = mapping.structure({
    line(11, 1, 1056, 1), line(12, 1.01, 1040, 2), line(13, 1.02, 1040, 1),
    line(14, 2, 1040, 5), line(15, 3.01, 1040, 1), line(16, 4.011, 1040, 1),
  })
  t.expect(#entries):eq(6)
  t.expect(entries[1].role):eq("parent")
  t.expect(#entries[1].children):eq(2)
  t.expect(entries[2].role):eq("child")
  t.expect(entries[2].parent.id):eq(11)
  t.expect(entries[4].role):eq("single")
  -- A child without its parent line, and a deeper number, are not guessed at.
  t.expect(entries[5].role):eq("unsupported")
  t.expect(entries[6].role):eq("unsupported")
end)

t.it("maps step to JobStatus by override, then flags, then status code", function()
  local mapping, cfg, steps = load()
  t.expect(mapping.job_status(1057, steps, cfg)):eq("WAITING")
  t.expect(mapping.job_status(1040, steps, cfg)):eq("PREPRESS")
  t.expect(mapping.job_status(1101, steps, cfg)):eq("PRESS")
  t.expect(mapping.job_status(1005, steps, cfg)):eq("PRESS")
  t.expect(mapping.job_status(1043, steps, cfg)):eq("POSTPRESS")
  t.expect(mapping.job_status(1013, steps, cfg)):eq("PACKING")
  -- Lift's codes name the stage reached: Invoice is SHIPPED, Completed is INVOICED.
  t.expect(mapping.job_status(1019, steps, cfg)):eq("SHIPPED")
  t.expect(mapping.job_status(1020, steps, cfg)):eq("COMPLETED")
  t.expect(mapping.job_status(1055, steps, cfg)):eq("CANCELLED")
  t.expect(mapping.job_status(-1, steps, cfg)):eq("CANCELLED")
  local status, reason = mapping.job_status(9999, steps, cfg)
  t.expect(status):eq("EXCEPTION")
  t.expect(reason ~= nil):eq(true)
  t.expect(mapping.job_status(424242, steps, cfg)):eq("EXCEPTION")
  local custom = mapping.config({ stepStatus = { ["1005"] = "POSTPRESS" } })
  t.expect(mapping.job_status(1005, steps, custom)):eq("POSTPRESS")
end)

t.it("derives the order status, including partial shipment", function()
  local mapping, cfg, steps = load()
  local shipping = mapping.structure({ line(1, 1, 1013, 1), line(2, 2, 1012, 1), line(3, 3, -1, 1) })
  t.expect(mapping.order_status({ orderStatus = w(1012) }, shipping, steps, cfg)):eq("PARTIALLY_SHIPPED")
  local packing = mapping.structure({ line(1, 1, 1012, 1), line(2, 2, 1012, 1) })
  t.expect(mapping.order_status({ orderStatus = w(1012) }, packing, steps, cfg)):eq("IN_PRODUCTION")
  t.expect(mapping.order_status({ orderStatus = w(1040) }, packing, steps, cfg)):eq("CONFIRMED")
  t.expect(mapping.order_status({ orderStatus = w(1057) }, packing, steps, cfg)):eq("ON_HOLD")
  t.expect(mapping.order_status({ orderStatus = w(1020) }, packing, steps, cfg)):eq("COMPLETED")
  t.expect(mapping.order_status({ orderStatus = w(9999) }, packing, steps, cfg)):is_nil()
end)

t.it("reads dimensions by label, not by attribute slot", function()
  local mapping, cfg = load()
  local size = mapping.dimensions(line(1, 1, 1040, 1), cfg)
  t.expect(size.width):eq(33.5)
  t.expect(size.height):eq(89.75)
  t.expect(size.unit):eq("IN")
  local unlabelled = line(1, 1, 1040, 1, { attribute1 = "89.75", attribute2 = "33.5" })
  t.expect(mapping.dimensions(unlabelled, cfg)):is_nil()
end)

t.it("builds order, line, job and component inputs", function()
  local mapping, cfg, steps = load()
  local header = {
    headerId = 9786423, orderNumber = w("D0004863"), orderTitle = "Expo signage", poNumber = "A0000395",
    orderStatus = w(1040, { displayValue = "Pending Art" }), customer = w(65712), orderType = w(1020, { displayValue = "Standard Graphics" }),
    creationDate = "2026-12-04", dueDate = "  ", shipDate = "2026-12-31",
  }
  local entries = mapping.structure({ line(11, 1, 1056, 1), line(12, 1.01, 1040, 2) })
  local order = mapping.order_input(header, entries, steps, cfg, { customerId = "cus_1" })
  t.expect(order.externalId):eq("9786423")
  t.expect(order.orderNumber):eq("D0004863")
  t.expect(order.status):eq("CONFIRMED")
  t.expect(order.totalAmount):eq(30)
  t.expect(order.requiredDeliveryDate):is_nil()
  t.expect(order.promisedDeliveryDate):eq("2026-12-31T00:00:00Z")
  t.expect(order.tags[2]):eq("lift:orderType:Standard Graphics")

  local child = mapping.order_line_input(entries[2], cfg, { orderId = "ord_1", jobId = "job_12" })
  t.expect(child.lineNumber):eq(101)
  t.expect(child.groupKey):eq("lift-kit:11")
  t.expect(child.quantity):eq(2)
  t.expect(child.description):eq("Lift line 1.01 · FLATMAXX · 33.5 × 89.75 in")
  t.expect(mapping.order_line_input(entries[1], cfg, {}).groupKey):eq("lift-kit:11")

  local job = mapping.job_input(header, entries[2], steps, cfg, { customerId = "cus_1", jobGroupId = "grp_1" })
  t.expect(job.externalId):eq("12")
  t.expect(job.jobNumber):eq("D0004863-1.01")
  t.expect(job.status):eq("PREPRESS")
  t.expect(job.jobGroupId):eq("grp_1")
  t.expect(job.tags[2]):eq("lift:kit-child")

  local component = mapping.component_input(entries[2], cfg, { jobId = "job_12", componentExternalId = "12:main" }, "MAIN")
  t.expect(component.kind):eq("MAIN")
  t.expect(component.finishedSize.width.value):eq(33.5)
  t.expect(component.media.name):eq("FLATMAXX")
end)

t.it("decides which lines get a Job of their own", function()
  local mapping, cfg = load()
  local entries = mapping.structure({ line(11, 1, 1056, 1), line(12, 1.01, 1040, 2), line(14, 2, 1040, 1) })
  t.expect(mapping.has_job(entries[1], cfg, true, "group")):eq(true)
  t.expect(mapping.has_job(entries[1], cfg, false, "group")):eq(false)
  t.expect(mapping.has_job(entries[2], cfg, false, "group")):eq(true)
  t.expect(mapping.has_job(entries[3], cfg, false, "group")):eq(true)
  -- Assembly: the parent is the Job and its children are its Components.
  t.expect(mapping.has_job(entries[1], cfg, false, "assembly")):eq(true)
  t.expect(mapping.has_job(entries[2], cfg, false, "assembly")):eq(false)
  local always = mapping.config({ kitParentJob = "always" })
  t.expect(mapping.has_job(entries[1], always, false, "group")):eq(true)
  local book = mapping.config({ kitModes = { ["Product 11"] = "assembly" }, componentKinds = { ["Product 12"] = "COVER" } })
  t.expect(mapping.kit_mode(entries[1], book)):eq("assembly")
  t.expect(mapping.component_kind(entries[2], book)):eq("COVER")
  t.expect(mapping.component_kind(entries[3], book)):eq("OTHER")
end)

t.it("builds a route from machines and lots, keeping only Operation steps", function()
  local mapping, cfg, steps = load()
  local route = mapping.route(
    { { stepId = 1043, machine = "Elitron", machineId = 46 }, { stepId = 1005, machine = "Vutek", machineId = 1230 }, { stepId = 1056 } },
    { { stepId = 1012, quantity = 2 }, { stepId = 1013, quantity = 1 } },
    steps, cfg)
  t.expect(#route):eq(3)
  t.expect(route[1].step.name):eq("Print")
  t.expect(route[1].kind):eq("PRINTING")
  t.expect(route[1].machine):eq("Vutek")
  t.expect(route[2].kind):eq("CUTTING")
  t.expect(route[3].kind):eq("PACKING")
end)

t.it("turns dashboard lots into Operation progress", function()
  local mapping, cfg, steps = load()
  local route = mapping.route({ { stepId = 1004 }, { stepId = 1005 }, { stepId = 1043 } }, nil, steps, cfg)
  -- D0004749 line 1, quantity 10: 4 at Rip Art, 4 at Print (timer running), 2 at Cut.
  local lots = {
    { jobId = 1891916, jobLineId = 1, stepId = 1004, quantity = 4 },
    { jobId = 1891911, jobLineId = 2, stepId = 1005, quantity = 4, timer = true },
    { jobId = 1891917, jobLineId = 3, stepId = 1043, quantity = 2 },
  }
  local rip = mapping.progress(route[1], 10, 1004, lots, steps)
  t.expect(rip.status):eq("AVAILABLE")
  t.expect(rip.atStep):eq(4)
  t.expect(rip.done):eq(6)
  local print = mapping.progress(route[2], 10, 1004, lots, steps)
  t.expect(print.status):eq("RUNNING")
  t.expect(print.lots[1].jobId):eq(1891911)
  local cut = mapping.progress(route[3], 10, 1004, lots, steps)
  t.expect(cut.status):eq("AVAILABLE")
  t.expect(cut.done):eq(0)

  -- Everything moved past Print except what has already left the dashboard.
  local past = mapping.progress(route[2], 10, 1043, { { stepId = 1043, quantity = 4 } }, steps)
  t.expect(past.status):eq("COMPLETED")
  t.expect(past.done):eq(10)

  -- Off the dashboard: settled from the line's own step.
  t.expect(mapping.progress(route[2], 10, 1020, nil, steps).status):eq("COMPLETED")
  t.expect(mapping.progress(route[2], 10, 1040, nil, steps).status):eq("PENDING")
  t.expect(mapping.progress(route[2], 10, -1, nil, steps).status):eq("CANCELLED")
end)

t.it("builds an Operation input with Lift references in its metadata", function()
  local mapping, cfg, steps = load()
  local entries = mapping.structure({ line(11, 1, 1005, 3) })
  local route = mapping.route({ { stepId = 1004, machine = "Rho 2500 L", machineId = 50 } }, nil, steps, cfg)
  local progress = mapping.progress(route[1], 3, 1005, nil, steps)
  local input = mapping.operation_input(entries[1], route[1], progress, { jobId = "job_11", componentId = "cmp_11" })
  t.expect(input.externalId):eq("11:1004")
  t.expect(input.name):eq("Rip Art · Rho 2500 L")
  t.expect(input.kind):eq("CUSTOM")
  t.expect(input.customKind):eq("Rip Art")
  t.expect(input.status):eq("COMPLETED")
  t.expect(input.sortOrder):eq(1000)
  t.expect(input.quantityUnit):eq("PC")
  -- JSONMap: string values only.
  t.expect(input.metadata.liftMachineId):eq("50")
  t.expect(input.metadata.liftStepNumber):eq("10")
  t.expect(input.metadata.liftOrderLineId):eq("11")
  for _, value in pairs(input.metadata) do t.expect(type(value)):eq("string") end
  t.expect(input.metadata.lots):is_nil()
end)

t.it("fingerprints what the sync maps, so unchanged orders are skipped", function()
  local mapping = load()
  local header = { orderStatus = w(1040), orderLines = { line(11, 1, 1040, 1) } }
  local first = mapping.fingerprint(header, nil)
  t.expect(mapping.fingerprint(header, nil)):eq(first)
  header.orderLines[1].lineStatus = w(1056)
  t.expect(mapping.fingerprint(header, nil) ~= first):eq(true)
  t.expect(mapping.fingerprint(header, "lots") ~= mapping.fingerprint(header, nil)):eq(true)
end)

t.it("carries an operation's lots in its metadata as JSON text", function()
  local mapping, cfg, steps = load()
  local entries = mapping.structure({ line(11, 1, 1005, 10) })
  local route = mapping.route({ { stepId = 1005 } }, nil, steps, cfg)
  local progress = mapping.progress(route[1], 10, 1005, { { jobId = 7, jobLineId = 8, stepId = 1005, quantity = 4, timer = true } }, steps)
  local input = mapping.operation_input(entries[1], route[1], progress, {})
  t.expect(type(input.metadata.lots)):eq("string")
  t.expect(json.decode(input.metadata.lots)[1].jobLineId):eq(8)
  t.expect(input.metadata.qtyAtStep):eq("4")
  t.expect(input.metadata.liftStepNumber):eq("14")
  t.expect(mapping.string_map({ a = 15.07, b = true, c = nil }).a):eq("15.07")
end)
