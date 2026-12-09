-- Lift contacts → Cococo contacts, each linked to its customer.
--
-- Lift only lists contacts per customer and gives them no change date, so
-- there are two ways in: `sync_customer` refreshes one customer's contacts
-- (the customer sync calls it for every customer it writes), and `run` sweeps
-- every customer a page at a time to catch contact edits that did not touch
-- the customer.

local sync = ctx.script.load("sync")
local lift = ctx.script.load("lift")

local M = {}

M.STATE_KEY = "sync:contacts"

local UPSERT_MUTATION = [[
  mutation UpsertContact($input: UpsertContactInput!) {
    upsertContact(input: $input) {
      contact { id externalId }
      errors { path message }
    }
  }
]]

local PHONE_TYPES = { "office_phone", "mobile_phone", "home_phone" }

-- The first usable value among the contact's methods of the given type:
-- non-blank, and for email also shaped like an address.
local function method_value(contact, methodType)
  if type(contact.contactMethods) ~= "table" then return nil end
  for _, method in ipairs(contact.contactMethods) do
    if method.methodType == methodType then
      local value
      if methodType == "email" then
        value = sync.email(method.methodValue)
      else
        value = sync.present(method.methodValue)
      end
      if value then return value end
    end
  end
  return nil
end

-- The upsert input for one Lift contact, or nil when it has no usable name:
-- Cococo needs both a first and a last name.
function M.build_input(contact, id, customerId)
  local firstName = sync.present(contact.firstName)
  local lastName = sync.present(contact.lastName)
  if not firstName or not lastName then return nil end
  local phone = nil
  for _, methodType in ipairs(PHONE_TYPES) do
    phone = phone or method_value(contact, methodType)
  end
  return {
    id = id,
    customerId = customerId,
    externalId = tostring(contact.contactId),
    firstName = firstName,
    lastName = lastName,
    email = method_value(contact, "email"),
    phone = phone,
  }
end

-- Writes every contact of one Lift customer under the Cococo customer
-- `customerId`. Returns (true, counts) or (false, counts) when a write failed.
-- An inactive Lift contact is updated if Cococo already has it and otherwise
-- left out.
function M.sync_customer(liftCustomerId, customerId)
  local counts = { written = 0, skippedNames = 0, skippedInactive = 0 }
  local list = lift.customer_contacts(liftCustomerId)
  local ids, cache = {}, {}
  for _, contact in ipairs(list) do
    if contact.contactId == nil then error("lift contacts: contact without contactId for customer " .. tostring(liftCustomerId)) end
    ids[#ids + 1] = tostring(contact.contactId)
  end
  sync.prefetch_ids("getContactBy", ids, cache)
  for _, contact in ipairs(list) do
    local externalId = tostring(contact.contactId)
    local id = sync.cached_id("getContactBy", externalId, cache)
    if id == nil and contact.status == "I" then
      counts.skippedInactive = counts.skippedInactive + 1
    else
      local input = M.build_input(contact, id, customerId)
      if input == nil then
        counts.skippedNames = counts.skippedNames + 1
      elseif sync.upsert(UPSERT_MUTATION, "upsertContact", "contact", input, "externalId=" .. externalId) then
        counts.written = counts.written + 1
      else
        return false, counts
      end
    end
  end
  return true, counts
end

-- One step of the sweep: the next page of customers, newest change first, and
-- the contacts of each one Cococo already has. The offset is stored, so the
-- sweep resumes where it stopped and starts over after the last page. Sorting
-- newest-first means a customer edited mid-sweep can be seen twice but an
-- unedited one is never skipped.
function M.run(options)
  local spent = sync.budget()
  local state = sync.get_state(M.STATE_KEY)
  local offset = state.offset or 0
  local page = lift.customers_page(offset, sync.batch_size(25, options))
  local result = { customers = 0, written = 0, skippedNames = 0, skippedInactive = 0, missingCustomers = 0, done = false }
  local ids, cache = {}, {}
  for _, customer in ipairs(page.customers) do ids[#ids + 1] = tostring(customer.customerId) end
  sync.prefetch_ids("getCustomerBy", ids, cache)
  for _, customer in ipairs(page.customers) do
    if spent() then break end
    local customerId = sync.cached_id("getCustomerBy", tostring(customer.customerId), cache)
    if customerId == nil then
      result.missingCustomers = result.missingCustomers + 1
    else
      local ok, counts = M.sync_customer(customer.customerId, customerId)
      result.written = result.written + counts.written
      result.skippedNames = result.skippedNames + counts.skippedNames
      result.skippedInactive = result.skippedInactive + counts.skippedInactive
      if not ok then
        result.stoppedAt = customer.customerId
        break
      end
    end
    result.customers = result.customers + 1
  end
  local finishedPage = result.customers == #page.customers
  if finishedPage and page.hasMore ~= true then
    result.done = true
    sync.put_state(M.STATE_KEY, { offset = 0 })
  else
    sync.put_state(M.STATE_KEY, { offset = offset + result.customers })
  end
  result.offset = offset + result.customers
  ctx.log.info("contacts sweep customers=" .. tostring(result.customers) .. " written=" .. tostring(result.written) ..
    " offset=" .. tostring(result.offset) .. " done=" .. tostring(result.done), nil)
  return result
end

return M
