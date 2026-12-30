-- Language servers in a review start the first time you use one, not when a file opens.
-- A C# solution, for example, costs Roslyn several GB of memory and slows every step
-- jump while it loads, which most reviews never need.
local M = {}

-- Keys that start the servers (LazyVim's LSP keys). After the servers attach, the key
-- runs again with whatever mapping the attach set up.
M.TRIGGERS = { "K", "gd", "gD", "gr", "gI", "gy" }

-- Some servers attach long before their project has loaded; for those, wait for this.
local READY = "workspace/projectInitializationComplete"

local st ---@type table?

local function inside(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  return name ~= "" and vim.startswith(vim.fs.normalize(name), st.root .. "/")
end

local function unmap_triggers()
  for buf in pairs(st.mapped) do
    if vim.api.nvim_buf_is_valid(buf) then
      for _, lhs in ipairs(M.TRIGGERS) do
        pcall(vim.keymap.del, "n", lhs, { buffer = buf })
      end
    end
  end
  st.mapped = {}
end

local function map_triggers(buf)
  if st.mapped[buf] then
    return
  end
  st.mapped[buf] = true
  for _, lhs in ipairs(M.TRIGGERS) do
    vim.keymap.set("n", lhs, function()
      M.start(lhs)
    end, { buffer = buf, silent = true, desc = "pr-tour: start the language server" })
  end
end

-- Keep cross-project navigation, but avoid analyzing every closed C# file
-- while the review is running. Never change the user's shared LSP config.
local function review_config(config)
  if config.name ~= "roslyn_ls" then
    return config
  end
  local section = "csharp|background_analysis"
  local scope = (config.settings or {})[section] or {}
  local overrides = {}
  for _, key in ipairs({ "dotnet_analyzer_diagnostics_scope", "dotnet_compiler_diagnostics_scope" }) do
    if scope[key] == "fullSolution" then
      overrides[key] = "openFiles"
    end
  end
  return vim.tbl_deep_extend("force", config, { settings = { [section] = overrides } })
end

---Hold back language servers for files under `root` until M.start().
---@param root string
---@param notify fun(msg: string, level?: integer)
function M.defer(root, notify)
  M.release()
  local orig = vim.lsp.start
  st = { root = vim.fs.normalize(root), orig = orig, pending = {}, mapped = {}, notify = notify }
  -- Older nvim-lspconfig names the binary that Mason no longer puts on PATH.
  -- Neovim validates it before our start wrapper sees the buffer.
  if vim.lsp.is_enabled("roslyn_ls") and vim.fn.executable("Microsoft.CodeAnalysis.LanguageServer") == 0
    and vim.fn.executable("roslyn-language-server") == 1
  then
    local roslyn = vim.lsp.config.roslyn_ls
    local cmd = roslyn and roslyn.cmd
    if type(cmd) == "table" and cmd[1] == "Microsoft.CodeAnalysis.LanguageServer" then
      local fallback = vim.list_extend({ "roslyn-language-server" }, vim.list_slice(cmd, 2))
      roslyn.cmd = fallback
      st.restore_roslyn = function()
        if roslyn.cmd == fallback then
          roslyn.cmd = cmd
        end
      end
    end
  end
  local me = st
  local function wrapper(config, opts)
    opts = opts or {}
    local buf = (opts.bufnr == nil or opts.bufnr == 0) and vim.api.nvim_get_current_buf() or opts.bufnr
    if st ~= me or not inside(buf) then
      return orig(config, opts)
    end
    config = review_config(config)
    if not st.on then
      local list = st.pending[buf] or {}
      st.pending[buf] = list
      for _, p in ipairs(list) do
        if p.config.name == config.name then
          return nil
        end
      end
      table.insert(list, { config = config, opts = vim.tbl_extend("force", opts, { bufnr = buf }) })
      map_triggers(buf)
      return nil
    end
    return orig(config, opts)
  end
  st.wrapper = wrapper
  vim.lsp.start = wrapper
end

---@return boolean
function M.deferred()
  return st ~= nil and not st.on
end

---Start the held-back servers, then (if given) run `key` once they're ready.
---@param key? string
function M.start(key)
  if not st then
    return
  end
  local buf = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  local function run_key()
    if key and vim.api.nvim_get_current_win() == win and vim.api.nvim_win_get_buf(win) == buf then
      vim.api.nvim_feedkeys(vim.keycode(key), "m", false)
    end
  end
  if st.on then
    return run_key()
  end
  st.on = true
  unmap_triggers()

  local names, waiting = {}, {}
  local ready_buf = false
  local pending = st.pending
  st.pending = {}
  -- The first buffer starts the client. Later buffers reuse its handlers.
  local buffers = vim.tbl_keys(pending)
  table.sort(buffers, function(a, b) return a == buf and b ~= buf end)
  for _, b in ipairs(buffers) do
    local list = pending[b]
    if vim.api.nvim_buf_is_loaded(b) then
      for _, p in ipairs(list) do
        local config = p.config
        names[config.name] = true
        local h = config.handlers and config.handlers[READY]
        if h and b == buf then
          -- Hold the key until this server says its project has loaded.
          waiting[config.name] = true
          config.handlers = vim.tbl_extend("force", {}, config.handlers, {
            [READY] = function(...)
              local r = h(...)
              if waiting[config.name] then
                waiting[config.name] = nil
                if next(waiting) == nil then
                  vim.schedule(run_key)
                end
              end
              return r
            end,
          })
        end
        pcall(st.orig, config, p.opts)
        ready_buf = ready_buf or b == buf
      end
    end
  end

  local list = vim.tbl_keys(names)
  table.sort(list)
  if #list == 0 then
    return run_key()
  end
  local msg = "starting " .. table.concat(list, ", ")
  if next(waiting) then
    msg = msg .. "; it runs " .. (key or "the key") .. " once the project has loaded (can take a minute)"
  end
  st.notify(msg)

  if key and not ready_buf then
    return run_key()
  end
  if key and ready_buf and next(waiting) == nil then
    -- Mappings like K and gd are set on LspAttach, so wait for it.
    vim.api.nvim_create_autocmd("LspAttach", {
      buffer = buf,
      once = true,
      callback = function()
        vim.schedule(run_key)
      end,
    })
  end
end

---Language servers attached to files in the review, by name.
---@return string[]
function M.running()
  if not st then
    return {}
  end
  local names = {}
  for _, c in ipairs(vim.lsp.get_clients()) do
    for b in pairs(c.attached_buffers) do
      if vim.api.nvim_buf_is_valid(b) and inside(b) then
        names[c.name] = true
      end
    end
  end
  local list = vim.tbl_keys(names)
  table.sort(list)
  return list
end

---Stop the review's language servers (with `:lsp stop`) and go back to starting them
---on first use.
function M.stop()
  if not st then
    return
  end
  local names = M.running()
  for _, name in ipairs(names) do
    pcall(vim.cmd, "lsp stop " .. name)
  end
  st.on = false
  -- Hold each open file's servers back again (and map the keys that start them).
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and inside(b) and vim.bo[b].filetype ~= "" then
      pcall(vim.api.nvim_exec_autocmds, "FileType", { group = "nvim.lsp.enable", buffer = b })
    end
  end
  if #names > 0 then
    st.notify("stopped " .. table.concat(names, ", ") .. "; K, gd or gr starts it again")
  end
end

---Stop the language servers if any are running, else start them.
function M.toggle()
  if not st then
    return
  end
  if #M.running() > 0 then
    M.stop()
  else
    M.start()
  end
end

---Inlay hints shift code horizontally on the working side of a diff.
---They are buffer-local, so restore them when the file or tab changes.
---@param group integer
---@param view fun(): table|nil
---@return fun() restore
function M.hide_diff_hints(group, view)
  local hints = vim.lsp.inlay_hint
  local active = true
  local hidden = {}
  local function restore(keep)
    for buf in pairs(hidden) do
      if not (keep and keep[buf]) then
        hidden[buf] = nil
        if vim.api.nvim_buf_is_loaded(buf) then
          hints.enable(true, { bufnr = buf })
        end
      end
    end
  end

  local function update()
    if not active then
      return
    end
    local v = view()
    local layout = v and v.tabpage == vim.api.nvim_get_current_tabpage() and v.cur_layout
    local visible = {}
    if layout and layout.a and layout.b then
      for _, w in ipairs({ layout.a, layout.b }) do
        if w.id and vim.api.nvim_win_is_valid(w.id) and vim.wo[w.id].diff then
          local buf = vim.api.nvim_win_get_buf(w.id)
          visible[buf] = true
          if hints.is_enabled({ bufnr = buf }) then
            hidden[buf] = true
            hints.enable(false, { bufnr = buf })
          end
        end
      end
    end
    restore(visible)
  end

  local pending = false
  local function refresh()
    if not pending then
      pending = true
      vim.schedule(function()
        pending = false
        update()
      end)
    end
  end
  vim.api.nvim_create_autocmd({ "TabEnter", "BufWinEnter", "LspAttach" }, {
    group = group,
    callback = refresh,
  })
  -- Roslyn can register inlay hints after LspAttach.
  vim.api.nvim_create_autocmd("LspRequest", {
    group = group,
    callback = function(ev)
      local request = ev.data.request
      if request.type == "pending" and request.method == "textDocument/inlayHint" then
        refresh()
      end
    end,
  })
  vim.api.nvim_create_autocmd("OptionSet", { group = group, pattern = "diff", callback = refresh })
  vim.api.nvim_create_autocmd(
    "User",
    { group = group, pattern = "DiffviewDiffBufWinEnter", callback = refresh }
  )
  update()
  return function()
    active = false
    restore()
  end
end

---Stop holding servers back (the review closed).
function M.release()
  if not st then
    return
  end
  unmap_triggers()
  if st.restore_roslyn then
    st.restore_roslyn()
  end
  if vim.lsp.start == st.wrapper then
    vim.lsp.start = st.orig
  end
  st = nil
end

return M
