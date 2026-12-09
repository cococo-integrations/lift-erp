local t = require("test")
local subject = require("cococo.subject")

-- Loads the lift library over a fake raw.lua. `responses` is one response for
-- every call, or a list of responses taken in order.
local function load(responses)
  local sent = {}
  t.mock.host("ctx.config.get"):using(function(key, default)
    if key == "username" then return true, "api-user" end
    if key == "password" then return true, "secret" end
    return true, default
  end)
  t.mock.host("ctx.script.load"):using(function(name)
    return { get = function(input, config)
      sent[#sent + 1] = { path = input.path, query = input.query, config = config }
      if responses[1] ~= nil then return responses[#sent] end
      return responses
    end }
  end)
  return subject.load(), sent
end

t.it("reads order headers in detailed mode with the filter merged in", function()
  local lift, sent = load({ status = 200, body = { orders = { { headerId = { value = 1 } } }, hasMore = true } })
  local page = lift.order_headers({ orderNumber = "D0004863" }, 0, 1, true)
  t.expect(#page.orders):eq(1)
  t.expect(page.hasMore):eq(true)
  t.expect(sent[1].path):eq("/api/v1/order-management/order-headers")
  t.expect(sent[1].query.fieldMode):eq("detailed")
  t.expect(sent[1].query.fieldLabels):eq("line")
  t.expect(sent[1].query.flexFields):eq("line")
  t.expect(sent[1].query.orderNumber):eq("D0004863")
  t.expect(sent[1].query.fetchSize):eq(1)
  t.expect(sent[1].config.username):eq("api-user")
  t.expect(sent[1].config.password):eq("secret")
end)

t.it("raises on a Lift error instead of treating it as an empty page", function()
  local lift = load({ status = 500, text = "ORA-00001" })
  t.expect((pcall(lift.order_headers, nil, 0, 25, false))):eq(false)
  t.expect((pcall(lift.customers_page, 0, 25))):eq(false)
  t.expect((pcall(lift.steps))):eq(false)
end)

t.it("treats a body without its list as an empty page", function()
  local lift = load({ status = 200, body = { hasMore = false } })
  t.expect(#lift.order_headers(nil, 0, 25, false).orders):eq(0)
  t.expect(#lift.customers_page(0, 25).customers):eq(0)
  t.expect(#lift.customer_contacts(7)):eq(0)
  t.expect(#lift.dashboard_steps()):eq(0)
end)

t.it("reads customers newest first and contacts by internal customer id", function()
  local lift, sent = load({ status = 200, body = { customers = { { customerId = 3 } }, contacts = { { contactId = 9 } }, hasMore = false } })
  t.expect(#lift.customers_page(50, 25).customers):eq(1)
  t.expect(sent[1].path):eq("/api/v1/customer-management/customers")
  t.expect(sent[1].query.sortLastUpdateDate):eq("desc")
  t.expect(sent[1].query.fetchOffset):eq(50)
  t.expect(lift.customer_contacts(3201)[1].contactId):eq(9)
  t.expect(sent[2].path):eq("/api/v1/customer-management/customers/3201/contacts")
  t.expect(sent[2].query.customer_ref_type):eq("customer_id")
end)

t.it("refuses a customer id that would change the path", function()
  local lift, sent = load({ status = 200, body = {} })
  t.expect((pcall(lift.customer_contacts, "3/../flags"))):eq(false)
  t.expect(#sent):eq(0)
end)

t.it("returns the step list as Lift sends it, a bare array", function()
  local lift, sent = load({ status = 200, body = { { stepId = 1005, stepNumber = 14 } } })
  t.expect(lift.steps()[1].stepId):eq(1005)
  t.expect(sent[1].path):eq("/api/v1/order-management/steps")
end)

t.it("pages through an order's machines within its creation day", function()
  local lift, sent = load({
    { status = 200, body = { machines = { { stepId = 1 }, { stepId = 2 } }, hasMore = true } },
    { status = 200, body = { machines = { { stepId = 3 } }, hasMore = false } },
  })
  local rows = lift.order_machines("D0004863", "2026-12-04")
  t.expect(#rows):eq(3)
  t.expect(sent[1].query.creationDateFrom):eq("2026-12-04")
  t.expect(sent[1].query.creationDateTo):eq("2026-12-04")
  t.expect(sent[2].query.fetchOffset):eq(2)
end)

t.it("reads dashboard orders and reports whether more pages follow", function()
  local lift, sent = load({ status = 200, body = { orders = { { orderNumber = "D1", lines = {} } }, pagination = { hasMore = true } } })
  local page = lift.dashboard_orders(1005, 200, 200)
  t.expect(#page.orders):eq(1)
  t.expect(page.hasMore):eq(true)
  t.expect(sent[1].path):eq("/api/v1/production-management/production-dashboard")
  t.expect(sent[1].query.stepId):eq(1005)
  t.expect(sent[1].query.fetchOffset):eq(200)
  t.expect(sent[1].query.includeLines):eq(true)
end)
