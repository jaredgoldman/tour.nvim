-- Keep Bruno access separate from checkout tools. Never send raw files,
-- executable blocks, credential values or environment values to the model.
local bruno = require("pr_tour.bruno")
local config = require("pr_tour.config")
local M = {}

local function resolve(path)
  assert(type(path) == "string" and not path:find("[%c\\]"), "Expected a Bruno path")
  local root =
    assert(vim.uv.fs_realpath(vim.fn.expand(config.options.bruno_dir)), "Bruno directory missing")
  local parts = vim.split(path, "/", { plain = true })
  assert(parts[1] == "PR Tour" or vim.tbl_contains(config.options.bruno_read_collections, parts[1]), "Unknown collection")
  for _, part in ipairs(parts) do
    assert(
      part ~= "" and part:sub(1, 1) ~= "." and part:lower() ~= "environments",
      "Restricted Bruno path"
    )
  end
  local file = root .. "/" .. path
  assert(
    vim.uv.fs_realpath(file) == file and not vim.fs.root(file, ".git"),
    "Missing or unsafe Bruno path"
  )
  return file, assert(vim.uv.fs_lstat(file))
end

local function load_request(path)
  local file, stat = resolve(path)
  assert(
    path:match("%.bru$")
      and not path:match("/folder%.bru$")
      and not path:match("/collection%.bru$")
      and stat.type == "file"
      and stat.nlink == 1
      and stat.size <= 65536,
    "Expected a small Bruno request"
  )
  local text = table.concat(vim.fn.readfile(file, "b"), "\n")
  local method, url, body_type, auth =
    text:match("\n(%l+) {\n  url: ([^\n]+)\n  body: (%w+)\n  auth: (%w+)\n}")
  assert(method, "Unsupported request format")
  local base, route = url:match("^{{([%w_]+)}}(.+)$")
  local origin
  if not base then
    origin, route = url:match("^(https://[%w.:%-]+)(/.*)$")
    assert(origin, "Unsupported request URL")
  end
  local headers = text:match("\nheaders {\n(.-)\n}")
  local refs = vim.empty_dict()
  if headers then
    for line in headers:gmatch("[^\n]+") do
      local name, value = line:match("^  ([%w_%-]+): (.*)$")
      if name then
        refs[name] = bruno.valid_header(name, value) and value or "[redacted]"
      end
    end
  end
  local req = {
    baseVariable = base,
    origin = origin,
    headers = headers and refs or nil,
    method = method:upper(),
    path = route,
    auth = auth,
    status = tonumber(text:match("\nassert {\n  res.status: eq (%d+)\n}")),
  }
  if body_type == "json" then
    local raw = text:match("\nbody:json {\n(.-)\n}")
    local ok, body = pcall(vim.json.decode, raw or "")
    assert(ok and type(body) == "table", "Expected a JSON request body")
    req.body = body
  else
    assert(body_type == "none", "Unsupported request body")
  end
  return req, text, file
end

local function sensitive(key)
  local name = tostring(key):lower():gsub("[^a-z]", "")
  return name:find("password")
    or name:find("token")
    or name:find("secret")
    or name:find("authorization")
    or name:find("apikey")
    or name:find("cookie")
end

local function redact(body)
  for key, value in pairs(body or {}) do
    if sensitive(key) then
      body[key] = "[redacted]"
    elseif type(value) == "table" then
      redact(value)
    end
  end
end

local function check_body(body)
  local checked = vim.deepcopy(body)
  redact(checked)
  assert(vim.deep_equal(checked, body), "Credential fields cannot be written from chat")
end

local function read(args)
  if args.path == "@guide" then
    return bruno.instructions() .. [=[

For an explicitly requested external service, keep baseUrl local and add origin to the individual request.
Example: {"name":"Provider","method":"POST","origin":"https://sandbox.example.test","path":"/webhooks","headers":{"X-Vendor-Api-Key":"{{vendorBackendKey}}"},"auth":"none"}
Verify the provider path, status and JSON body against its documentation. Omit status for external requests if unknown. Never guess webhook fields.
Headers are a map of names to dedicated {{variable}} references. Accept and Content-Type also allow literal MIME types.
Ask the reviewer to set credentials as secrets in Bruno. Never ask for their values or reuse token.
External requests use auth none and no managed cleanup. To change hosts create a new request.]=]
  end
  local file, stat = resolve(args.path)
  if stat.type == "directory" then
    local entries = {}
    for name, kind in vim.fs.dir(file) do
      if not name:find("^%.") and not name:find("%c") and name:lower() ~= "environments" then
        if kind == "directory" then
          table.insert(entries, name .. "/")
        elseif
          kind == "file"
          and name:match("%.bru$")
          and name ~= "folder.bru"
          and name ~= "collection.bru"
        then
          table.insert(entries, name)
        end
      end
    end
    table.sort(entries)
    return table.concat(entries, "\n"):sub(1, 16000)
  end
  local req, text = load_request(args.path)
  redact(req.body)
  req.path = req.path:gsub("([?&][^=&]+=)([^&]*)", function(key, value)
    return key .. (sensitive(key) and "[redacted]" or value)
  end)
  req.scripted = text:find("\nscript:", 1, true) ~= nil
  req.bearerVariable = text:match("\nauth:bearer {\n  token: {{([%w_]+)}}")
  local captures = {}
  for name in text:gmatch('bru%.setVar%("([%w_]+)"') do
    captures[name] = true
  end
  req.captures = vim.tbl_keys(captures)
  req.revision = vim.fn.sha256(text)
  local result = vim.json.encode(req)
  assert(#result <= 16000, "Request too large for chat")
  return result
end

-- Replace only known HTTP fields. Preserve custom auth, sequencing, docs,
-- captures and guard scripts byte for byte.
local function repair(args, patch)
  assert(
    args.path:match("^PR Tour/[A-Z][A-Z0-9]*%-%d+/")
      or args.path:match("^PR Tour/[A-Z][A-Z0-9]*%-%d+%-%d+/"),
    "Only PR Tour ticket requests can be updated"
  )
  local req, old, file = load_request(args.path)
  assert(
    (req.status or req.origin) and not vim.tbl_isempty(patch),
    "Expected a generated request and at least one change"
  )
  assert(req.baseVariable == "baseUrl" or req.origin, "Unsupported base variable")
  -- Leave existing headers untouched unless the reviewer requested a replacement.
  req.headers = nil
  assert(
    not (req.method == "DELETE" and old:find("script:", 1, true)),
    "Regenerate managed teardown instead"
  )
  assert(args.revision == vim.fn.sha256(old), "Request changed. Read it again first.")
  assert(not old:find("bru.runner.skipRequest", 1, true), "Regenerate managed teardown instead")
  check_body(req.body)
  for key, value in pairs(patch) do
    assert(
      key == "method" or key == "path" or key == "body" or key == "status" or key == "headers",
      "Unsupported update field"
    )
    if key ~= "body" and old:find("\nscript:", 1, true) then
      assert(value == req[key], "Scripted routes and statuses require regeneration")
    end
    req[key] = value
  end
  local ticket = assert(args.path:match("^PR Tour/([A-Z][A-Z0-9]*%-%d+)"))
  check_body(req.body)
  local spec = { baseUrl = "http://localhost", requests = { req } }
  local files = bruno.render(ticket, spec, nil, true)
  local rendered = table.concat(vim.tbl_values(files)[1], "\n")
  local block = assert(rendered:match("\n%l+ {\n  url: .-\n}"))
  local new = old:gsub("\n%l+ {\n  url: .-\n}", function()
    return block
  end, 1)
  if patch.headers ~= nil then
    local prior = old:match("\nheaders {\n(.-)\n}")
    if prior then
      for line in prior:gmatch("[^\n]+") do
        local name, value = line:match("^  ([%w_%-]+): (.*)$")
        assert(name and bruno.valid_header(name, value), "Replace literal headers in Bruno")
      end
      new = new:gsub("\n\n?headers {\n.-\n}", "", 1)
    end
    local headers = rendered:match("\n\nheaders {\n.-\n}")
    if headers then
      new = new:gsub("\n%l+ {\n  url: .-\n}", function(http)
        return http .. headers
      end, 1)
    end
  end
  if patch.body ~= nil then
    local body = assert(rendered:match("\nbody:json {\n.-\n}"))
    local count
    new, count = new:gsub("\nbody:json {\n.-\n}", function()
      return body
    end, 1)
    if count == 0 then
      if new:find("\nassert {", 1, true) then
        new = new:gsub("\nassert {", function()
          return body .. "\n\nassert {"
        end, 1)
      else
        new = new .. "\n" .. body .. "\n"
      end
    end
  end
  if patch.status then
    local assertion = "\nassert {\n  res.status: eq " .. req.status .. "\n}"
    local count
    new, count = new:gsub("\nassert {\n  res.status: eq %d+\n}", assertion, 1)
    if count == 0 then
      new = new .. assertion .. "\n"
    end
  end
  assert(new ~= old, "No change to save")
  assert(#new <= 65536, "Updated request too large")
  local _, current, target = load_request(args.path)
  assert(target == file and current == old, "Request changed before saving")
  local tmp, name = vim.uv.fs_mkstemp(file .. ".XXXXXX")
  assert(tmp, name)
  local written = vim.uv.fs_write(tmp, new)
  vim.uv.fs_close(tmp)
  if written ~= #new or not vim.uv.fs_rename(name, file) then
    vim.uv.fs_unlink(name)
    error("Could not save Bruno request")
  end
  return "Updated " .. args.path
end

local function save(args)
  assert(type(args.json) == "string" and #args.json <= 65536, "Expected JSON under 64 KiB")
  local ok, spec = pcall(vim.json.decode, args.json)
  assert(ok and type(spec) == "table", "Invalid Bruno JSON")
  if args.action == "update" then
    return repair(args, spec)
  end
  for _, req in ipairs(spec.requests or {}) do
    check_body(req.body)
  end
  if args.action == "append" then
    local path = args.path:gsub("/$", "")
    if not path:find("/") then path = "PR Tour/" .. path end
    local folder = path:match("^PR Tour/([^/]+)") or ""
    local id = folder:match("^([A-Z][A-Z0-9]*%-%d+)$") or folder:match("^([A-Z][A-Z0-9]*%-%d+)%-%d+$")
    assert(id, "Append requires an existing PR Tour ticket folder")
    local dir, stat = resolve(path)
    assert(stat.type == "directory", "Expected a ticket folder")
    local files, vars = bruno.append(dir, id, spec)
    local result = "Added to " .. path .. ": " .. table.concat(files, ", ")
    if #vars > 0 then result = result .. ". Check variables: " .. table.concat(vars, ", ") end
    return result
  end
  assert(
    args.action == "create" and args.path:match("^[A-Z][A-Z0-9]*%-%d+$"),
    "Expected a ticket ID"
  )
  local dir = bruno.save(args.path, spec, true)
  return "Created " .. dir
end

function M.register(tools, success, failure)
  local function register(name, description, properties, required, write)
    local opts = {}
    local tool = {
      name = name,
      kind = write and "edit" or "read",
      opts = opts,
      schema = {
        type = "function",
        ["function"] = {
          name = name,
          description = description,
          parameters = { type = "object", properties = properties, required = required },
        },
      },
      output = {
        success = success,
        error = failure,
        cmd_string = function(self)
          return name .. " " .. vim.json.encode(self.args)
        end,
      },
      cmds = {
        function(_, args)
          local ok, result = pcall(write and save or read, args)
          if not ok then
            return { status = "error", data = tostring(result) }
          end
          return { status = "success", data = { for_llm = result } }
        end,
      },
    }
    tools[name] = {
      description = description,
      opts = opts,
      callback = function()
        return vim.deepcopy(tool)
      end,
    }
  end
  register(
    "pr_bruno_read",
    "List one folder or inspect an HTTP request without executing it. Start at PR Tour. Read @guide for creation instructions.",
    {
      path = {
        type = "string",
        description = "Collection-relative path including collection name, or @guide",
      },
    },
    { "path" },
    false
  )
  register(
    "pr_bruno_write",
    "Append requests to an existing PR Tour folder, create a new folder or update one request. Supports external HTTPS via per-request origin and custom headers using Bruno variables. Read @guide first. Never executes HTTP.",
    {
      action = { type = "string", enum = { "create", "append", "update" } },
      path = {
        type = "string",
        description = "Create: ticket ID. Append: existing folder e.g. PR Tour/DEMO-1297. Update: exact PR Tour/...bru path.",
      },
      json = {
        type = "string",
        description = "Create or append: JSON from @guide with baseUrl and requests array. Update: JSON with changed method, path, status, complete headers map or complete replacement JSON body. Scripted requests allow body only.",
      },
      revision = { type = "string", description = "For update, revision from pr_bruno_read" },
    },
    { "action", "path", "json" },
    true
  )
end

return M
