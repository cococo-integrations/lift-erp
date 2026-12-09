register {
  name = "Lift ERP",
  namespace = "lift",
  capabilities = { "graphql" },
}

-- Every command takes an optional integration instance ID (igi_...) first;
-- without one, the single Lift ERP instance in the selected environment is used.
--
--   cococo lift instances
--   cococo lift status
--   cococo lift get /api/v1/order-management/order-headers '{"fetchSize":1}'
--   cococo lift sync-customers 5
--   cococo lift sync-contacts
--   cococo lift sync-status
--   cococo lift reset-sync sync_customers
--   cococo lift run ACTION '{...}'
local commands = require("lib.commands")(graphql, print)
exports.instances = commands.instances
exports.status = commands.status
exports.get = commands.get
exports.run = commands.run
exports["sync-customers"] = commands["sync-customers"]
exports["sync-contacts"] = commands["sync-contacts"]
exports["sync-status"] = commands["sync-status"]
exports["reset-sync"] = commands["reset-sync"]
