local t = require("test")
local subject = require("cococo.subject")

local CONFIG = { username = "user", password = "secret" }

t.it("sends a GET with Basic credentials and decodes a JSON body", function()
  local sent
  t.mock.host("ctx.device.http"):using(function(device, request)
    sent = request
    return true, { status = 200, headers = { ["content-type"] = "application/json" }, body = '{"orders":[{"headerId":7}]}' }
  end)
  local result = subject.load().get({ path = "/api/v1/order-management/order-headers", query = { fetchSize = 1 } }, CONFIG)
  t.expect(sent.method):eq("GET")
  t.expect(sent.query.fetchSize):eq(1)
  t.expect(sent.auth.basic.username):eq("user")
  t.expect(result.status):eq(200)
  t.expect(result.body.orders[1].headerId):eq(7)
end)

t.it("returns a non-JSON error body as text with its status", function()
  t.mock.host("ctx.device.http"):returns(true, { status = 555, headers = {}, body = "<html>ORA-06502</html>" })
  local result = subject.load().get({ path = "/api/v1/x" }, CONFIG)
  t.expect(result.status):eq(555)
  t.expect(result.text):eq("<html>ORA-06502</html>")
  t.expect(result.body):is_nil()
end)

t.it("refuses absolute URLs, traversal and structured query values before any request", function()
  local calls = 0
  t.mock.host("ctx.device.http"):using(function() calls = calls + 1 return true, { status = 200, headers = {}, body = "{}" } end)
  local raw = subject.load()
  t.expect(pcall(raw.get, { path = "https://example.com/x" }, CONFIG)):eq(false)
  t.expect(pcall(raw.get, { path = "/api/../secret" }, CONFIG)):eq(false)
  t.expect(pcall(raw.get, { path = "/api/v1/x", query = { filter = { a = 1 } } }, CONFIG)):eq(false)
  t.expect(calls):eq(0)
end)

t.it("keeps only the first items of a large array and reports the full count", function()
  t.mock.host("ctx.device.http"):returns(true, { status = 200, headers = {}, body = '[{"id":1},{"id":2},{"id":3}]' })
  local result = subject.load().get({ path = "/api/v1/x", limit = 2 }, CONFIG)
  t.expect(#result.body):eq(2)
  t.expect(result.counts.items):eq(3)
end)

t.it("trims arrays directly under an object and leaves other fields alone", function()
  t.mock.host("ctx.device.http"):returns(true, { status = 200, headers = {}, body = '{"orders":[1,2,3,4],"hasMore":true}' })
  local result = subject.load().get({ path = "/api/v1/x", limit = 1 }, CONFIG)
  t.expect(#result.body.orders):eq(1)
  t.expect(result.counts.orders):eq(4)
  t.expect(result.body.hasMore):eq(true)
end)
