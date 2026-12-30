-- Provider adapters. Each one turns (model, thinking, prompt) into a headless run of an
-- agent CLI using its login or a configured proxy, and turns its output into
-- progress lines plus one final answer.
local config = require("pr_tour.config")

local M = {}

---@class PrTourChoice
---@field provider string
---@field model string
---@field thinking? string

---@return table[]
function M.list()
  return config.options.providers
end

---@return table|nil
function M.get(name)
  for _, p in ipairs(M.list()) do
    if p.name == name then
      return p
    end
  end
end

-- Never let an HTTP adapter redirect chat to a different origin.
---@param p table
---@param url? string
function M.assert_proxied(p, url)
  if not p.base_url and not url then
    return
  end
  local base = assert(p.base_url, "tour: chat requires a proxy URL")
  local expected = p.proxy_host or config.options.proxy_host
  if
    (expected and base:match("^https?://([^/:]+)") ~= expected)
    or (url and not vim.startswith(url, base .. "/"))
  then
    error("tour: unexpected proxy for " .. p.name .. ", refusing to run")
  end
end

-- Root of the proxy route, without a trailing /v1, for the /v1/models listing.
local function route_root(p)
  return (p.base_url:gsub("/v1/?$", ""))
end

local THINKING = {
  claude = { "low", "medium", "high", "xhigh", "max" },
  codex = { "minimal", "low", "medium", "high", "xhigh" },
  pi = { "off", "minimal", "low", "medium", "high" },
}

---@return string[]|nil levels, or nil when the CLI has no thinking setting
function M.thinking_levels(p)
  if p.thinking == false then
    return nil
  end
  return p.thinking or THINKING[p.kind]
end

---List the models a route offers (live, from the router's /v1/models).
---@param cb fun(err: string|nil, models: string[]|nil)
function M.models(p, cb)
  local ok, err = pcall(M.assert_proxied, p)
  if not ok then
    return cb(err)
  end
  if p.models then
    return cb(nil, vim.deepcopy(p.models))
  end
  if vim.fn.executable("curl") == 0 then
    return cb("Install curl for model discovery or set providers[].models")
  end
  vim.system(
    { "curl", "-q", "-fsS", "-m", "10", route_root(p) .. "/v1/models" },
    { text = true },
    vim.schedule_wrap(function(res)
      if res.code ~= 0 then
        return cb("could not reach " .. p.base_url .. ": " .. (res.stderr or ""))
      end
      local okj, data = pcall(vim.json.decode, res.stdout or "")
      if not okj or type(data) ~= "table" or type(data.data) ~= "table" then
        return cb("unexpected /v1/models reply from " .. p.base_url)
      end
      local ids, seen = {}, {}
      for _, m in ipairs(data.data) do
        local id = type(m) == "table" and m.id
        if
          type(id) == "string"
          and id:match("%S")
          and not seen[id]
          and not id:find("image")
          and not id:find("embed")
        then
          seen[id] = true
          table.insert(ids, id)
        end
      end
      table.sort(ids, function(a, b)
        return a > b
      end)
      cb(nil, ids)
    end)
  )
end

-- Environment for a child: the current one, minus anything that could send model
-- traffic around the proxy, plus the provider's own pinned settings.
local DROP = {
  "LINEAR_API_KEY", -- ticket lookup happens in the plugin, never in a model process
  "ANTHROPIC_API_KEY",
  "ANTHROPIC_BASE_URL",
  "ANTHROPIC_AUTH_TOKEN",
  "OPENAI_API_KEY",
  "OPENAI_BASE_URL",
  "GEMINI_API_KEY",
  "GOOGLE_API_KEY",
  "GOOGLE_GEMINI_BASE_URL",
  "GOOGLE_GENAI_USE_VERTEXAI",
  "CLAUDE_CODE_USE_BEDROCK",
  "CLAUDE_CODE_USE_VERTEX",
}

local function child_env(p, extra)
  local env = vim.fn.environ()
  for _, k in ipairs(DROP) do
    if p.base_url or k == "LINEAR_API_KEY" then
      env[k] = nil
    end
  end
  for k, v in pairs(p.base_url and extra or {}) do
    env[k] = v
  end
  return env
end

local function data_dir()
  local d = vim.fn.stdpath("data") .. "/pr-tour"
  vim.fn.mkdir(d, "p")
  return d
end

local function tmpfile(suffix)
  return vim.fn.tempname() .. (suffix or "")
end

local function short(s, n)
  s = (s or ""):gsub("%s+", " ")
  n = n or 90
  return #s > n and (s:sub(1, n - 1) .. "…") or s
end

local function tool_line(name, input)
  input = type(input) == "table" and input or {}
  local arg = input.file_path
    or input.path
    or input.absolute_path
    or input.pattern
    or input.command
    or input.query
  return short(name .. (arg and (" " .. tostring(arg)) or ""))
end

---Each adapter returns: argv, env, stdin, a line parser, and a finisher.
---parse(line, state, progress) handles one stdout line; finish(state) -> err, text.
local adapters = {}

local function add_model(argv, p, choice, flag)
  if p.base_url or choice.model ~= "default" then
    vim.list_extend(argv, { flag, choice.model })
  end
end

adapters.claude = function(p, choice, prompt)
  local argv = {
    "claude",
    "-p",
    "--output-format",
    "stream-json",
    "--verbose",
    "--tools",
    "Read,Grep,Glob",
    "--allowedTools",
    "Read,Grep,Glob",
    "--strict-mcp-config",
    "--no-session-persistence",
  }
  add_model(argv, p, choice, "--model")
  if choice.thinking then
    vim.list_extend(argv, { "--effort", choice.thinking })
  end
  local env = child_env(p, {
    ANTHROPIC_BASE_URL = p.base_url,
    ANTHROPIC_AUTH_TOKEN = config.options.proxy_token,
  })
  local function parse(line, st, progress)
    local ok, ev = pcall(vim.json.decode, line)
    if not ok or type(ev) ~= "table" then
      return
    end
    if ev.type == "assistant" and ev.message and type(ev.message.content) == "table" then
      for _, c in ipairs(ev.message.content) do
        if c.type == "tool_use" then
          progress(tool_line(c.name, c.input))
        elseif c.type == "thinking" then
          progress("thinking…")
        elseif c.type == "text" and c.text then
          st.text = (st.text or "") .. c.text
          progress(short(c.text))
        end
      end
    elseif ev.type == "result" then
      st.result = ev.result
      st.is_error = ev.is_error
    end
  end
  local function finish(st)
    if st.is_error then
      return st.result or "claude reported an error"
    end
    return nil, st.result or st.text
  end
  return argv, env, prompt, parse, finish
end

adapters.codex = function(p, choice, prompt)
  local out = tmpfile(".txt")
  local prov = "model_providers.prtour_proxy."
  local argv = {
    "codex",
    "exec",
    "--json",
    "--sandbox",
    "read-only",
    "--skip-git-repo-check",
    "--ephemeral",
    "-c",
    "mcp_servers={}",
    "-o",
    out,
  }
  add_model(argv, p, choice, "-m")
  if p.base_url then
    vim.list_extend(argv, {
      "-c",
      'model_provider="prtour_proxy"',
      "-c",
      prov .. 'name="cli-proxy"',
      "-c",
      prov .. ('base_url="%s"'):format(p.base_url),
      "-c",
      prov .. 'wire_api="responses"',
      "-c",
      prov .. "requires_openai_auth=false",
    })
  end
  if choice.thinking then
    vim.list_extend(argv, { "-c", "model_reasoning_effort=" .. choice.thinking })
  end
  table.insert(argv, "-")
  local function parse(line, st, progress)
    local ok, ev = pcall(vim.json.decode, line)
    if not ok or type(ev) ~= "table" then
      return
    end
    local item = ev.item or {}
    if ev.type == "item.started" and item.type == "command_execution" then
      progress(short("$ " .. tostring(item.command)))
    elseif ev.type == "item.completed" and item.type == "reasoning" then
      progress("thinking…")
    elseif ev.type == "item.completed" and item.type == "agent_message" then
      st.text = item.text
    elseif ev.type == "turn.failed" or ev.type == "error" then
      st.err = (ev.error and ev.error.message) or ev.message or "codex failed"
    end
  end
  local function finish(st)
    local f = io.open(out, "r")
    local text = f and f:read("*a") or nil
    if f then
      f:close()
      os.remove(out)
    end
    if st.err and not (text and #text > 0) then
      return st.err
    end
    return nil, (text and #text > 0) and text or st.text
  end
  return argv, child_env(p), prompt, parse, finish
end

adapters.gemini = function(p, choice, prompt)
  local argv = {
    "gemini",
    "-o",
    "stream-json",
    "--approval-mode",
    "plan",
    "-p",
    "Follow the instructions given on standard input.",
  }
  add_model(argv, p, choice, "-m")
  local env = child_env(p, {
    GOOGLE_GEMINI_BASE_URL = p.base_url,
    GEMINI_API_KEY = config.options.proxy_token,
  })
  local function parse(line, st, progress)
    local ok, ev = pcall(vim.json.decode, line)
    if not ok or type(ev) ~= "table" then
      return
    end
    if ev.type == "tool_use" then
      progress(tool_line(ev.tool_name or "tool", ev.parameters))
    elseif ev.type == "message" and ev.role == "assistant" and ev.content then
      st.text = (st.text or "") .. ev.content
      progress(short(st.text:sub(-90)))
    elseif ev.type == "result" and ev.status == "error" then
      st.err = (ev.error and ev.error.message) or "gemini failed"
    elseif ev.type == "error" then
      st.err = ev.message or "gemini failed"
    end
  end
  local function finish(st)
    if st.err and not st.text then
      return st.err
    end
    return nil, st.text
  end
  return argv, env, prompt, parse, finish
end

adapters.pi = function(p, choice, prompt)
  -- pi reads providers from <agent dir>/models.json; write one that only knows the proxy route.
  local dir = data_dir() .. "/pi-agent"
  vim.fn.mkdir(dir, "p")
  local models = {
    providers = {
      prtour = {
        name = "cli-proxy",
        baseUrl = p.base_url,
        api = "openai-completions",
        apiKey = config.options.proxy_token,
        models = {
          {
            id = choice.model,
            name = choice.model,
            reasoning = choice.thinking ~= nil and choice.thinking ~= "off",
            input = { "text" },
            contextWindow = 200000,
            maxTokens = 16384,
            cost = { input = 0, output = 0, cacheRead = 0, cacheWrite = 0 },
            compat = {
              supportsStore = false,
              supportsDeveloperRole = false,
              maxTokensField = "max_tokens",
            },
          },
        },
      },
    },
  }
  local mf = io.open(dir .. "/models.json", "w")
  assert(mf, "pr-tour: cannot write pi models.json")
  mf:write(vim.json.encode(models))
  mf:close()

  local pf = tmpfile(".md")
  local f = assert(io.open(pf, "w"))
  f:write(prompt)
  f:close()

  local argv = {
    "pi",
    "-p",
    "--agent-dir",
    dir,
    "--no-session",
    "--tools",
    "read,grep,find,ls",
    "--model",
    "prtour/" .. choice.model,
  }
  if choice.thinking then
    vim.list_extend(argv, { "--thinking", choice.thinking })
  end
  vim.list_extend(argv, { "@" .. pf, "Follow the instructions in the attached file." })
  local function parse(line, st, progress)
    st.lines = st.lines or {}
    table.insert(st.lines, line)
    if line:match("%S") then
      progress(short(line))
    end
  end
  local function finish(st)
    os.remove(pf)
    return nil, table.concat(st.lines or {}, "\n")
  end
  return argv, child_env(p), nil, parse, finish
end

-- Test hook: a provider of kind "command" runs `p.cmd` with the prompt on stdin and
-- treats stdout as the answer. It is still subject to assert_proxied.
adapters.command = function(p, _, prompt)
  local function parse(line, st, progress)
    st.lines = st.lines or {}
    table.insert(st.lines, line)
    progress(short(line))
  end
  local function finish(st)
    return nil, table.concat(st.lines or {}, "\n")
  end
  return vim.deepcopy(p.cmd), child_env(p), prompt, parse, finish
end

---Run one prompt. Returns a handle with :kill().
---@param choice PrTourChoice
---@param opts {prompt: string, cwd: string, on_progress?: fun(line: string), on_done: fun(err: string|nil, text: string|nil)}
function M.run(choice, opts)
  local p = M.get(choice.provider)
  local done = vim.schedule_wrap(opts.on_done)
  if not p then
    done("unknown provider " .. tostring(choice.provider))
    return { kill = function() end }
  end
  local ok, err = pcall(M.assert_proxied, p)
  if not ok then
    done(err)
    return { kill = function() end }
  end
  local adapter = adapters[p.kind]
  if not adapter then
    done("no adapter for provider kind " .. tostring(p.kind))
    return { kill = function() end }
  end

  local argv, env, stdin, parse, finish = adapter(p, choice, opts.prompt)
  if vim.fn.executable(argv[1]) ~= 1 then
    done(argv[1] .. " is not installed")
    return { kill = function() end }
  end

  local st, buf, stderr = {}, "", {}
  local progress = vim.schedule_wrap(function(line)
    if opts.on_progress then
      opts.on_progress(line)
    end
  end)

  local ok_spawn, job = pcall(vim.system, argv, {
    cwd = opts.cwd,
    env = env,
    clear_env = true,
    stdin = stdin,
    text = true,
    timeout = config.options.timeout * 1000,
    stdout = function(_, data)
      if not data then
        return
      end
      buf = buf .. data
      while true do
        local nl = buf:find("\n", 1, true)
        if not nl then
          break
        end
        local line = buf:sub(1, nl - 1)
        buf = buf:sub(nl + 1)
        parse(line, st, progress)
      end
    end,
    stderr = function(_, data)
      if data then
        table.insert(stderr, data)
      end
    end,
  }, function(res)
    if #buf > 0 then
      parse(buf, st, progress)
      buf = ""
    end
    local ferr, text = finish(st)
    if ferr then
      return done(ferr)
    end
    if res.code ~= 0 and not (text and text:match("%S")) then
      local msg = table.concat(stderr):gsub("%s+$", "")
      if res.signal == 15 or res.signal == 9 then
        msg = "stopped (timeout or cancelled)"
      end
      return done(
        ("%s exited %d: %s"):format(
          argv[1],
          res.code,
          short(msg ~= "" and msg or (ferr or ""), 400)
        )
      )
    end
    if ferr then
      return done(ferr)
    end
    done(nil, text)
  end)
  if not ok_spawn then
    done("failed to start " .. argv[1] .. ": " .. tostring(job))
    return { kill = function() end }
  end
  return {
    kill = function()
      pcall(function()
        job:kill(15)
      end)
    end,
  }
end

-- Exposed for tests.
M._adapters = adapters

return M
