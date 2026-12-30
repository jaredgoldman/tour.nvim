-- Translate validated HTTP scenarios into one operation per path and method.
local M = {}

local function parameter(op, location, name, example)
  for _, param in ipairs(op.parameters) do
    if param.name == name and param["in"] == location then
      return
    end
  end
  table.insert(op.parameters, {
    name = name,
    ["in"] = location,
    required = location == "path",
    schema = { type = "string" },
    example = example,
  })
end

---@param id string
---@param spec table Validated request batch
---@return table
function M.document(id, spec)
  local doc = {
    openapi = "3.1.0",
    info = { title = id, version = "1.0.0", description = spec.setup },
    servers = { { url = spec.baseUrl } },
    paths = {},
    ["x-tour-teardown"] = spec.teardown,
  }
  local routes = {}
  local function add(r, index)
    local path, query = r.path:match("^([^?]+)%??(.*)$")
    path = path:gsub("{{([%w_]+)}}", function(name)
      return "{" .. name .. "}"
    end)
    -- OpenAPI considers /items/{id} and /items/{otherId} the same path.
    local shape = path:gsub("{[%w_]+}", "{}")
    routes[shape] = routes[shape] or path
    path = routes[shape]
    local method = r.method:lower()
    doc.paths[path] = doc.paths[path] or {}
    local op = doc.paths[path][method]
      or {
        summary = r.name,
        parameters = {},
        responses = {},
        security = {},
        ["x-tour-scenarios"] = {},
      }
    doc.paths[path][method] = op
    for name in path:gmatch("{([%w_]+)}") do
      parameter(op, "path", name)
    end
    for part in query:gmatch("[^&]+") do
      local key, value = part:match("^([^=]+)=?(.*)$")
      assert(key and not key:find("[{}]"), "Expected a literal query parameter name")
      parameter(op, "query", key, value)
    end
    local security = vim.empty_dict()
    if r.auth == "bearer" then
      doc.components = { securitySchemes = { bearerAuth = { type = "http", scheme = "bearer" } } }
      security = { bearerAuth = {} }
    end
    if not vim.tbl_contains(op.security, security, { deep = true }) then
      table.insert(op.security, security)
    end
    op.responses[tostring(r.status)] = { description = "Expected HTTP " .. r.status }
    if r.body then
      op.requestBody = op.requestBody or { content = { ["application/json"] = { examples = {} } } }
      op.requestBody.content["application/json"].examples["request" .. index] =
        { summary = r.name, value = r.body }
    end
    table.insert(op["x-tour-scenarios"], {
      order = index,
      name = r.name,
      phase = r.phase or "verify",
      before = r.before,
      path = r.path,
      status = r.status,
      capture = r.capture,
      auth = r.auth,
    })
  end
  local count = #spec.requests
  for i, r in ipairs(spec.requests) do
    add(r, i)
  end
  for i = #spec.requests, 1, -1 do
    local r = spec.requests[i]
    if r.cleanupId then
      count = count + 1
      add(
        {
          name = "Remove " .. r.cleanupId,
          method = "DELETE",
          phase = "teardown",
          path = r.path .. "/{{" .. r.cleanupId .. "}}",
          auth = r.auth,
          status = r.cleanupStatus,
        },
        count
      )
    end
  end
  return doc
end

return M
