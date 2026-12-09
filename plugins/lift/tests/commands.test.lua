local t = require("test")
local subject = require("cococo.subject")

local function fixture(mode)
  local f = { mutations = 0 }
  local function api(document, variables)
    if string.find(document, "query LiftInstances", 1, true) then
      local edges = { { node = { id = "igi_other", integrationId = "other" } } }
      if mode ~= "missing" then
        edges[#edges + 1] = { node = { id = "igi_found", name = "Lift", integrationId = "com.wearecococo.lift-erp",
          status = mode == "paused" and "PAUSED" or "ACTIVE" } }
      end
      return { listIntegrationInstances = { edges = edges, pageInfo = { hasNextPage = false } } }
    end
    if string.find(document, "query LiftInstance", 1, true) then
      return { getIntegrationInstance = { id = variables.id, status = "ACTIVE",
        integrationId = mode == "wrong" and "other" or "com.wearecococo.lift-erp" } }
    end
    f.mutations = f.mutations + 1
    f.last = variables.input
    if mode == "rejected" then return { runIntegrationAction = { errors = { { path = "_", message = "failed" } } } } end
    return { runIntegrationAction = { result = { ok = true }, errors = {} } }
  end
  f.commands = subject.load()(api, function(text) f.output = json.decode(text) end)
  return f
end

t.it("runs an Action on the discovered instance", function()
  local f = fixture()
  f.commands.run("sync_orders", '{"batch":5}')
  t.expect(f.last.instanceId):eq("igi_found")
  t.expect(f.last.name):eq("sync_orders")
  t.expect(f.last.input.batch):eq(5)
  t.expect(f.output.ok):eq(true)
end)

t.it("accepts an explicit instance ID before the Action", function()
  local f = fixture()
  f.commands.run("igi_explicit", "sync_status")
  t.expect(f.last.instanceId):eq("igi_explicit")
  t.expect(f.last.name):eq("sync_status")
end)

t.it("refuses a missing Action name and non-object input before any call", function()
  local f = fixture()
  t.expect(pcall(f.commands.run)):eq(false)
  t.expect(pcall(f.commands.run, "sync_orders", "[1]")):eq(false)
  t.expect(f.mutations):eq(0)
end)

t.it("refuses a missing, paused or foreign instance", function()
  t.expect(pcall(fixture("missing").commands["sync-status"])):eq(false)
  t.expect(pcall(fixture("paused").commands["sync-status"])):eq(false)
  t.expect(pcall(fixture("wrong").commands["sync-status"], "igi_x")):eq(false)
end)

t.it("passes a batch size and reports Action errors", function()
  local f = fixture()
  f.commands["sync-customers"]("3")
  t.expect(f.last.name):eq("sync_customers")
  t.expect(f.last.input.batch):eq(3)
  t.expect(pcall(f.commands["sync-customers"], "zero")):eq(false)
  t.expect(pcall(fixture("rejected").commands["sync-contacts"])):eq(false)
  t.expect(pcall(f.commands["reset-sync"], "sync_jobs")):eq(false)
end)

t.it("sends a raw GET with an optional query and refuses a path without a leading slash", function()
  local f = fixture()
  f.commands.get("/api/v1/order-management/order-headers", '{"fetchSize":1}')
  t.expect(f.last.name):eq("lift_get")
  t.expect(f.last.input.path):eq("/api/v1/order-management/order-headers")
  t.expect(f.last.input.query.fetchSize):eq(1)
  t.expect(pcall(f.commands.get, "api/v1/x")):eq(false)
end)
