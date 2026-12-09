local t = require("test")
local subject = require("cococo.subject")

t.it("accepts only values shaped like an email address", function()
  local sync = subject.load()
  t.expect(sync.email(" ada@example.com ")):eq("ada@example.com")
  t.expect(sync.email("ask reception")):is_nil()
  t.expect(sync.email("a@b")):is_nil()
  t.expect(sync.email("two@@example.com")):is_nil()
  t.expect(sync.email("")):is_nil()
  t.expect(sync.email(nil)):is_nil()
end)

t.it("looks up several records by externalId in one aliased query", function()
  local seen = {}
  t.mock.host("ctx.graphql.query"):using(function(document, variables)
    seen.document, seen.variables = document, variables
    return true, { data = { job = { id = "job_1" } } }
  end)
  local sync = subject.load()
  local ids = sync.lookup_many({
    { alias = "job", field = "getJobBy", externalId = 11 },
    { alias = "op", field = "getOperationBy", externalId = "11:1005" },
  })
  t.expect(ids.job):eq("job_1")
  t.expect(ids.op):is_nil()
  t.expect(seen.document):eq("query Lookup($v1: String, $v2: String) { job: getJobBy(externalId: $v1) { id } op: getOperationBy(externalId: $v2) { id } }")
  t.expect(seen.variables.v1):eq("11")
end)

t.it("raises when a lookup fails, since a failure is not a missing record", function()
  t.mock.host("ctx.graphql.query"):returns(false, "timeout")
  local sync = subject.load()
  t.expect((pcall(sync.lookup_many, { { alias = "a", field = "getJobBy", externalId = "1" } }))):eq(false)
end)

t.it("writes several records in one mutation and reports each rejection", function()
  local seen = {}
  t.mock.host("ctx.graphql.query"):using(function(document, variables)
    seen.document, seen.variables = document, variables
    return true, { data = {
      a = { job = { id = "job_1" }, errors = {} },
      b = { errors = { { path = "input.kind", message = "unknown" } } },
    } }
  end)
  t.mock.host("ctx.log.warn"):returns(nil)
  local sync = subject.load()
  local ids, failed = sync.write_many({
    { alias = "a", field = "upsertJob", input = { name = "J" }, label = "job" },
    { alias = "b", field = "upsertComponent", input = { name = "C" }, label = "component" },
  })
  t.expect(ids.a):eq("job_1")
  t.expect(ids.b):is_nil()
  t.expect(failed):eq(1)
  t.expect(seen.document):eq("mutation Write($i1: UpsertJobInput!, $i2: UpsertComponentInput!) { a: upsertJob(input: $i1) { job { id } errors { path message } } b: upsertComponent(input: $i2) { component { id } errors { path message } } }")
  t.expect(seen.variables.i2.name):eq("C")
end)

t.it("counts every write as failed when each is refused on its own too", function()
  t.mock.host("ctx.graphql.query"):returns(false, "denied")
  t.mock.host("ctx.log.warn"):returns(nil)
  local sync = subject.load()
  local ids, failed = sync.write_many({
    { alias = "a", field = "upsertJob", input = {}, label = "job" },
    { alias = "b", field = "upsertOrder", input = {}, label = "order" },
  })
  t.expect(failed):eq(2)
  t.expect(ids.a):is_nil()
end)

t.it("retries a refused batch one record at a time, so one bad record does not sink the rest", function()
  local calls, warned = 0, {}
  t.mock.host("ctx.graphql.query"):using(function(document, variables)
    calls = calls + 1
    if variables.i2 ~= nil or variables.i1.bad then
      return true, { errors = { { message = 'Variable "$i1" has an invalid value.' } } }
    end
    return true, { data = { a = { job = { id = "job_1" }, errors = {} } } }
  end)
  t.mock.host("ctx.log.warn"):using(function(message) warned[#warned + 1] = message end)
  local sync = subject.load()
  local ids, failed = sync.write_many({
    { alias = "a", field = "upsertJob", input = { name = "J" }, label = "job 1" },
    { alias = "b", field = "upsertOperation", input = { bad = true }, label = "operation 1:1005" },
  })
  t.expect(calls):eq(3)
  t.expect(ids.a):eq("job_1")
  t.expect(ids.b):is_nil()
  t.expect(failed):eq(1)
  t.expect(#warned):eq(1)
  t.expect(string.find(warned[1], "operation 1:1005", 1, true) ~= nil):eq(true)
end)

t.it("sends large batches in requests of at most 100 records", function()
  local sizes, seen = {}, { mutation = 0, query = 0 }
  t.mock.host("ctx.graphql.query"):using(function(document, variables)
    local n, data = 0, {}
    for _ in pairs(variables) do n = n + 1 end
    sizes[#sizes + 1] = n
    local isWrite = string.sub(document, 1, 8) == "mutation"
    local kind = isWrite and "mutation" or "query"
    for i = seen[kind] + 1, seen[kind] + n do
      if isWrite then data["w" .. i] = { job = { id = "id_w" .. i }, errors = {} } else data["k" .. i] = { id = "id_k" .. i } end
    end
    seen[kind] = seen[kind] + n
    return true, { data = data }
  end)
  local sync = subject.load()
  local writes, wanted = {}, {}
  for i = 1, 250 do
    writes[i] = { alias = "w" .. i, field = "upsertJob", input = { name = "J" }, label = "job " .. i }
    wanted[i] = { alias = "k" .. i, field = "getJobBy", externalId = tostring(i) }
  end
  local ids, failed = sync.write_many(writes)
  t.expect(failed):eq(0)
  t.expect(ids.w250):eq("id_w250")
  t.expect(table.concat(sizes, ",")):eq("100,100,50")
  local found = sync.lookup_many(wanted)
  t.expect(found.k101):eq("id_k101")
  t.expect(sync.timing.calls):eq(6)
end)

t.it("batches distinct externalId lookups into one aliased query and caches misses", function()
  local documents = {}
  t.mock.host("ctx.graphql.query"):using(function(document, variables)
    documents[#documents + 1] = document
    local data = {}
    for name, value in pairs(variables) do
      if value ~= "missing" then data["r" .. string.sub(name, 2)] = { id = "id_" .. value } end
    end
    return true, { data = data }
  end)
  local sync = subject.load()
  local cache = {}
  sync.prefetch_ids("getJobBy", { 11, "12", 11, "missing" }, cache)
  t.expect(#documents):eq(1)
  t.expect(documents[1]):eq("query Batch($v1: String, $v2: String, $v3: String) { r1: getJobBy(externalId: $v1) { id } r2: getJobBy(externalId: $v2) { id } r3: getJobBy(externalId: $v3) { id } }")
  t.expect(cache["11"]):eq("id_11")
  t.expect(cache["missing"]):eq("")
  -- Answered from the cache: no further requests, a miss is nil.
  t.expect(sync.cached_id("getJobBy", 12, cache)):eq("id_12")
  t.expect(sync.cached_id("getJobBy", "missing", cache)):is_nil()
  t.expect(#documents):eq(1)
  -- Not prefetched: looked up on its own.
  t.expect(sync.cached_id("getJobBy", 13, cache)):eq("id_13")
  t.expect(#documents):eq(2)
  sync.prefetch_ids("getJobBy", { 11, 12, 13 }, cache)
  t.expect(#documents):eq(2)
end)

t.it("looks up records by another argument and type, such as orders' lines by id", function()
  local seen
  t.mock.host("ctx.graphql.query"):using(function(document, variables)
    seen = document
    return true, { data = { r1 = { orderLines = { { id = "ol_1", lineNumber = 100 } } } } }
  end)
  local sync = subject.load()
  local found = sync.lookup_by("getOrder", "id", "OrderID!", { "ord_1" }, "orderLines { id lineNumber }")
  t.expect(found.ord_1.orderLines[1].id):eq("ol_1")
  t.expect(seen):eq("query Batch($v1: OrderID!) { r1: getOrder(id: $v1) { orderLines { id lineNumber } } }")
  local count = 0
  for _ in pairs(sync.lookup_by("getOrder", "id", "OrderID!", {}, "id")) do count = count + 1 end
  t.expect(count):eq(0)
end)

t.it("stores no empty tables, which the store would turn into objects", function()
  local sync = subject.load()
  local stored = sync.compact({ retry = {}, cursor = "2026-12-08", offset = 0,
    lines = { ["11"] = { { jobId = 1 } }, ["12"] = {} }, onBoard = {} })
  t.expect(stored.retry):is_nil()
  t.expect(stored.onBoard):is_nil()
  t.expect(stored.lines["12"]):is_nil()
  t.expect(stored.lines["11"][1].jobId):eq(1)
  t.expect(stored.offset):eq(0)
  t.expect(stored.cursor):eq("2026-12-08")
  local kept = sync.compact({ retry = { "9785825" } })
  t.expect(kept.retry[1]):eq("9785825")
end)
