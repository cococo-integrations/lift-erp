local t = require("test")
local subject = require("cococo.subject")

-- Loads the contacts library with the Lift client and the sync helper replaced.
local function load(liftContacts, existing)
  local fixture = { upserts = {}, failOn = nil }
  local function sync_lookup(field, externalId)
    if field == "getContactBy" then return (existing or {})[externalId] end
    return "cus_" .. externalId
  end
  local sync = {
    present = function(value)
      if type(value) ~= "string" then return value end
      local trimmed = string.trim(value)
      if trimmed == "" then return nil end
      return trimmed
    end,
    email = function(value)
      if type(value) == "string" and string.match(string.trim(value), "^[^@%s]+@[^@%s]+%.[^@%s]+$") then return string.trim(value) end
      return nil
    end,
    prefetch_ids = function(field, values, cache)
      fixture.prefetches = (fixture.prefetches or 0) + 1
      for _, value in ipairs(values) do cache[value] = sync_lookup(field, value) or "" end
    end,
    cached_id = function(field, externalId, cache)
      local id = cache[tostring(externalId)]
      if id == nil then id = sync_lookup(field, tostring(externalId)) or "" end
      if id == "" then return nil end
      return id
    end,
    upsert = function(document, field, recordField, input)
      if fixture.failOn == input.externalId then return nil end
      fixture.upserts[#fixture.upserts + 1] = input
      return "con_" .. input.externalId
    end,
  }
  local lift = { customer_contacts = function() return liftContacts end }
  t.mock.host("ctx.script.load"):using(function(name)
    if name == "sync" then return sync end
    return lift
  end)
  return subject.load(), fixture
end

t.it("maps names, email and the first available phone", function()
  local contacts = load({})
  local input = contacts.build_input({
    contactId = 77, firstName = " Ada ", lastName = "Lovelace",
    contactMethods = {
      { methodType = "mobile_phone", methodValue = "555-0102" },
      { methodType = "email", methodValue = " " },
      { methodType = "email", methodValue = "ada@example.com" },
      { methodType = "office_phone", methodValue = "555-0101" },
    },
  }, nil, "cus_1")
  t.expect(input.externalId):eq("77")
  t.expect(input.customerId):eq("cus_1")
  t.expect(input.firstName):eq("Ada")
  t.expect(input.email):eq("ada@example.com")
  t.expect(input.phone):eq("555-0101")
end)

t.it("leaves out an email that is not shaped like an address", function()
  local contacts = load({})
  local input = contacts.build_input({ contactId = 5, firstName = "Free", lastName = "Text",
    contactMethods = { { methodType = "email", methodValue = "ask reception" }, { methodType = "office_phone", methodValue = "555-0100" } } }, nil, "cus_1")
  t.expect(input.email):is_nil()
  t.expect(input.phone):eq("555-0100")
end)

t.it("returns no input when a name part is missing", function()
  local contacts = load({})
  t.expect(contacts.build_input({ contactId = 1, firstName = "Solo", lastName = "" }, nil, "cus_1")):is_nil()
end)

t.it("skips new inactive and unnamed contacts but updates a known inactive one", function()
  local contacts, fixture = load({
    { contactId = 1, firstName = "New", lastName = "Inactive", status = "I" },
    { contactId = 2, firstName = "Known", lastName = "Inactive", status = "I" },
    { contactId = 3, firstName = "Nameless", status = "A" },
    { contactId = 4, firstName = "Good", lastName = "Contact", status = "A" },
  }, { ["2"] = "con_existing" })
  local ok, counts = contacts.sync_customer(900, "cus_900")
  t.expect(ok):eq(true)
  t.expect(counts.written):eq(2)
  t.expect(counts.skippedInactive):eq(1)
  t.expect(counts.skippedNames):eq(1)
  t.expect(fixture.upserts[1].id):eq("con_existing")
  t.expect(fixture.upserts[2].externalId):eq("4")
end)

t.it("reports failure when a contact write is refused", function()
  local contacts, fixture = load({
    { contactId = 1, firstName = "A", lastName = "One", status = "A" },
    { contactId = 2, firstName = "B", lastName = "Two", status = "A" },
  })
  fixture.failOn = "1"
  local ok, counts = contacts.sync_customer(900, "cus_900")
  t.expect(ok):eq(false)
  t.expect(counts.written):eq(0)
end)

t.it("looks up all of a customer's contacts in one batch", function()
  local contacts, fixture = load({
    { contactId = 1, firstName = "A", lastName = "One" },
    { contactId = 2, firstName = "B", lastName = "Two" },
    { contactId = 3, firstName = "C", lastName = "Three" },
  }, { ["2"] = "con_existing" })
  local ok, counts = contacts.sync_customer(9, "cus_9")
  t.expect(ok):eq(true)
  t.expect(counts.written):eq(3)
  t.expect(fixture.prefetches):eq(1)
  t.expect(fixture.upserts[2].id):eq("con_existing")
end)
