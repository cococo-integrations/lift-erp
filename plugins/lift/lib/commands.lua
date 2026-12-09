-- Dependencies are injected so argument handling and failure reporting can be
-- tested without running live integration Actions.
return function(api, emit)
  local INTEGRATION_ID = "com.wearecococo.lift-erp"
  local commands = {}

  local instance_query = [[query LiftInstance($id: IntegrationInstanceID!) {
    getIntegrationInstance(id: $id) { id name integrationId version status }
  }]]
  local discovery = [[query LiftInstances($after: String) {
    listIntegrationInstances(first: 100, after: $after) {
      edges { node { id name integrationId version status } }
      pageInfo { hasNextPage endCursor }
    }
  }]]
  local mutation = [[mutation LiftAction($input: RunIntegrationActionInput!) {
    runIntegrationAction(input: $input) { result errors { path message } }
  }]]

  local function instances()
    local matches, seenPages = {}, {}
    local after = json.null()
    while true do
      local page = api(discovery, { after = after }).listIntegrationInstances
      if type(page) ~= "table" or type(page.edges) ~= "table" or type(page.pageInfo) ~= "table" then
        error("Instance discovery returned no valid page; supply an explicit igi_... ID")
      end
      for _, edge in ipairs(page.edges) do
        local node = edge.node
        if type(node) == "table" and node.integrationId == INTEGRATION_ID then matches[#matches + 1] = node end
      end
      if page.pageInfo.hasNextPage ~= true then return matches end
      local next_page = page.pageInfo.endCursor
      if type(next_page) ~= "string" or next_page == "" or seenPages[next_page] then
        error("Instance discovery pagination did not advance; supply an explicit igi_... ID")
      end
      seenPages[next_page] = true
      after = next_page
    end
  end

  local function instance(id)
    if id == nil then
      local matches = instances()
      if #matches == 0 then error("No Lift ERP instance found in the selected environment") end
      if #matches > 1 then
        local choices = {}
        for _, value in ipairs(matches) do
          choices[#choices + 1] = tostring(value.name) .. " (" .. value.id .. ", " .. tostring(value.status) .. ")"
        end
        error("Several Lift ERP instances found; give an instance ID first: " .. table.concat(choices, "; "))
      end
      return matches[1]
    end
    local value = api(instance_query, { id = id }).getIntegrationInstance
    if value == nil or json.isnull(value) then error("Integration instance not found: " .. id) end
    if value.integrationId ~= INTEGRATION_ID then error("Selected instance is not a Lift ERP integration") end
    return value
  end

  -- Splits an optional leading igi_... instance ID from the other arguments.
  local function split(...)
    local args = { ... }
    if type(args[1]) == "string" and string.match(args[1], "^igi_") then
      return args[1], args[2], args[3]
    end
    return nil, args[1], args[2]
  end

  local function object(raw, usage)
    if raw == nil then return json.object() end
    if type(raw) ~= "string" or not string.match(raw, "^%s*{") then error("Input must be a JSON object. " .. usage) end
    local ok, value = pcall(json.decode, raw)
    if not ok then error("Input is not valid JSON. " .. usage) end
    return value
  end

  local function run(id, name, input)
    local selected = instance(id)
    if selected.status ~= "ACTIVE" then
      error("Integration instance must be ACTIVE; current status: " .. tostring(selected.status))
    end
    local payload = api(mutation, { input = { instanceId = selected.id, name = name, input = input } }).runIntegrationAction
    if payload == nil or json.isnull(payload) then error("Action returned no payload") end
    if type(payload.errors) == "table" and #payload.errors > 0 then
      error("Action " .. name .. " failed: " .. json.encode(payload.errors))
    end
    local result = payload.result
    if result == nil then result = json.null() end
    emit(json.encode(result))
    if type(result) == "table" and result.stoppedAt ~= nil and not json.isnull(result.stoppedAt) then
      error("Sync stopped at record " .. tostring(result.stoppedAt) .. "; inspect the integration logs")
    end
  end

  commands.instances = function() emit(json.encode(json.array(instances()))) end

  commands.status = function(...)
    local id = split(...)
    emit(json.encode(instance(id)))
  end

  -- Raw read-only GET: shows exactly what Lift returns, without contract checks.
  commands.get = function(...)
    local usage = [[Usage: cococo lift get [INSTANCE_ID] /PATH [JSON_QUERY], e.g. /api/v1/flags-management/flags '{"fetchSize":1}']]
    local id, path, raw = split(...)
    if type(path) ~= "string" or not string.match(path, "^/") then error(usage) end
    local input = { path = path }
    if raw ~= nil then input.query = object(raw, usage) end
    run(id, "lift_get", input)
  end

  commands.run = function(...)
    local usage = "Usage: cococo lift run [INSTANCE_ID] ACTION [JSON]"
    local id, name, raw = split(...)
    if type(name) ~= "string" or name == "" then error(usage) end
    run(id, name, object(raw, usage))
  end

  local function sync(name)
    return function(...)
      local id, batch = split(...)
      local input = json.object()
      if batch ~= nil then
        local count = tonumber(batch)
        if count == nil or count < 1 or count ~= math.floor(count) then error("Batch must be a positive integer") end
        input.batch = count
      end
      run(id, name, input)
    end
  end
  commands["sync-customers"] = sync("sync_customers")
  commands["sync-contacts"] = sync("sync_contacts")

  commands["sync-status"] = function(...)
    local id = split(...)
    run(id, "sync_status", json.object())
  end

  commands["reset-sync"] = function(...)
    local id, name = split(...)
    if name ~= "sync_customers" and name ~= "sync_contacts" then
      error("Usage: cococo lift reset-sync [INSTANCE_ID] sync_customers|sync_contacts")
    end
    run(id, "reset_sync", { sync = name })
  end

  return commands
end
