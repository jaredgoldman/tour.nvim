-- The chat pane, powered by CodeCompanion (olimorris/codecompanion.nvim) when it's
-- enabled for a configured proxy.
local config = require("pr_tour.config")
local providers = require("pr_tour.providers")

local M = {}

M.TOOLS = { "read_file", "pr_file_search", "grep_search", "get_diagnostics", "pr_web_search" }

M.EDIT_TOOLS = { "edit_file", "create_file", "pr_file_change", "pr_run" }

---The chat's tools: repo reading tools; editing when the review is on real files, plus
---commit-and-push when there's a branch to push to; and the PR comment tools
---when the review is a GitHub PR.
function M.tools()
  local pr = require("pr_tour.pr_tools")
  local names = vim.deepcopy(M.TOOLS)
  if config.options.bruno_dir then vim.list_extend(names, {"pr_bruno_read", "pr_bruno_write"}) end
  pr.register()
  if pr.can_edit() then
    vim.list_extend(names, M.EDIT_TOOLS)
    table.insert(names, "pr_test")
    table.insert(names, "pr_git")
  end
  if pr.can_commit() then
    table.insert(names, "pr_commit")
    table.insert(names, "pr_git_change")
    table.insert(names, "pr_push")
  end
  if pr.available() then
    vim.list_extend(names, { "pr_comments", "pr_comment" })
  end
  return names
end

local CONTEXT_TAG = "pr_tour_context"
local FOCUS_TAG = "pr_tour_focus"
M.CONTEXT_TAG = CONTEXT_TAG

function M.available(choice)
  local p = choice and providers.get(choice.provider)
  if config.options.chat ~= "auto" or not p or not p.base_url then
    return false
  end
  return pcall(require, "codecompanion.interactions.chat")
end

-- CodeCompanion already reports malformed calls as tool errors. Its Anthropic
-- serializer decodes the same arguments again on the next request. Replace only
-- the broken input in outgoing history, never in the call sent to the executor.
local function guard_history(adapter)
  local form_messages = adapter.handlers.form_messages
  adapter.handlers.form_messages = function(self, messages, ...)
    for i, message in ipairs(messages) do
      local calls = message.tools and message.tools.calls
      for j, call in ipairs(calls or {}) do
        local args = call["function"].arguments
        if type(args) == "string" and args ~= "" and not pcall(vim.json.decode, args) then
          if messages[i] == message then
            messages[i] = vim.deepcopy(message)
          end
          messages[i].tools.calls[j]["function"].arguments = "{}"
        end
      end
    end
    return form_messages(self, messages, ...)
  end
  return adapter
end

---A CodeCompanion HTTP adapter for a pr-tour provider choice, aimed at its cli-proxy port.
---@param choice { provider: string, model: string, thinking?: string }
function M.adapter(choice)
  local a = M._adapter(choice)
  local url = a.url:gsub("%${url}", a.env and a.env.url or "")
  url = url:gsub("%${chat_url}", a.env and a.env.chat_url or "")
  providers.assert_proxied(providers.get(choice.provider), url)
  return a
end

function M._adapter(choice)
  local p = providers.get(choice.provider)
  if not p then
    error("unknown provider " .. tostring(choice.provider))
  end
  providers.assert_proxied(p)
  local adapters = require("codecompanion.adapters")
  local token = config.options.proxy_token
  local function key()
    return token
  end
  -- A fixed model list: the stock adapters would otherwise fetch theirs from the
  -- provider's public API, around cli-proxy.
  local reasons = p.kind == "claude" or p.kind == "codex"
  local model = {
    default = choice.model,
    choices = function()
      -- The Responses adapter drops every tool during setup unless the model opts in.
      return {
        [choice.model] = {
          formatted_name = choice.model,
          opts = { can_reason = reasons, can_use_tools = true, has_vision = true },
        },
      }
    end,
  }
  local base = p.base_url:gsub("/+$", "")
  if p.kind == "claude" then
    return guard_history(adapters.extend("anthropic", {
      name = "pr_tour_" .. p.name,
      formatted_name = p.label,
      url = base .. "/v1/messages",
      env = { api_key = key },
      schema = { model = model, max_tokens = { default = 16384 } },
    }))
  elseif p.kind == "codex" then
    return adapters.extend("openai", {
      name = "pr_tour_" .. p.name,
      formatted_name = p.label,
      url = base .. "/responses",
      env = { api_key = key },
      schema = { model = model },
    })
  elseif p.kind == "gemini" then
    return adapters.extend("gemini_legacy", {
      name = "pr_tour_" .. p.name,
      formatted_name = p.label,
      url = base .. "/v1beta/models/${model}${stream}key=${api_key}",
      env = { api_key = key },
      schema = { model = model },
    })
  else -- OpenAI chat-completions routes (compatible)
    return adapters.extend("openai_compatible", {
      name = "pr_tour_" .. p.name,
      formatted_name = p.label,
      env = { url = base:gsub("/v1$", ""), api_key = key, chat_url = "/v1/chat/completions" },
      schema = { model = model },
    })
  end
end

-- Read the binary selection directly. Neovim's + register is text only.
local function paste(chat, mode)
  local function visual_block()
    if vim.fn.mode() == "n" then vim.cmd.normal({ vim.keycode("<C-v>"), bang = true }) end
  end
  local function warn(msg)
    vim.notify("pr-tour: " .. msg, vim.log.levels.WARN)
  end
  if chat._prt_pasting or chat.current_request or chat.tool_orchestrator then
    return warn("Wait for the current operation to finish.")
  end
  if vim.fn.executable("wl-paste") == 0 then
    if mode == "n" then return visual_block() end
    return warn("Clipboard images require wl-paste. Use /file to attach an image.")
  end
  local function active()
    return vim.api.nvim_get_current_buf() == chat.bufnr and vim.bo[chat.bufnr].modifiable
  end
  chat._prt_pasting = true
  vim.system({ "wl-paste", "--list-types" }, { timeout = 2000 }, vim.schedule_wrap(function(types)
    chat._prt_pasting = nil
    if not active() then return end
    local offered = vim.split(types.stdout or "", "\n")
    local mime
    for _, format in ipairs({ "image/png", "image/jpeg", "image/webp", "image/gif" }) do
      if vim.tbl_contains(offered, format) then
        mime = format
        break
      end
    end
    if not mime then
      if mode == "n" then return visual_block() end
      if mode ~= "i" or not vim.iter(offered):any(function(t) return t:match("^text/plain") end) then
        return warn("Copy a PNG, JPEG, WebP or GIF first.")
      end
      mime = "text"
    end
    chat._prt_pasting = true
    local cmd = { "wl-paste", "--no-newline", "--type", mime }
    vim.system(cmd, { timeout = 5000 }, vim.schedule_wrap(function(result)
      chat._prt_pasting = nil
      if not active() then return end
      local bytes = result.stdout or ""
      if result.code ~= 0 or bytes == "" then return warn("Couldn't read the clipboard.") end
      if mime == "text" then
        if vim.fn.mode() == "i" then vim.api.nvim_paste(bytes, true, -1) end
        return
      end
      if #bytes > 5 * 1024 * 1024 then return warn("Use an image under 5 MiB.") end
      chat._prt_images = (chat._prt_images or 0) + 1
      local name = "clipboard-" .. chat._prt_images .. "." .. mime:sub(7)
      chat:add_image_message({ id = name, mimetype = mime, base64 = vim.base64.encode(bytes) })
      vim.notify("pr-tour: attached " .. name)
    end))
  end))
end

-- The Markdown tree can miss a visible prompt. Only trust standalone role
-- headings outside fenced examples, and never cross an assistant reply.
local function last_prompt(chat)
  local ui = chat.ui
  local user = ui:format_header(ui.roles.user)
  local role = ui.roles.llm
  local assistant = ui:format_header(type(role) == "function" and role(ui.adapter) or role)
  local lines = vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false)
  local fence, row, reply
  for i, line in ipairs(lines) do
    local marker = line:match("^%s*(```+)") or line:match("^%s*(~~~+)")
    if fence then
      if marker and marker:sub(1, #fence) == fence and vim.trim(line) == marker then
        fence = nil
      end
    elseif marker then
      fence = marker
    elseif vim.trim(line) == user or vim.trim(line) == "## " .. ui.roles.user then
      row = i - 1
    elseif line == assistant or line:match("^## CodeCompanion%f[%W]") then
      row, reply = nil, true
    end
  end
  return row, reply
end

-- An interrupted stream can unlock the buffer without starting a new turn.
-- Repair it before typing starts, while the end of the reply is unambiguous.
local function ensure_prompt(chat)
  if chat._turn_in_progress or chat.current_request or chat.tool_orchestrator
    or not vim.api.nvim_buf_is_valid(chat.bufnr) or not vim.bo[chat.bufnr].modifiable then
    return
  end
  -- The builder knows where it wrote the prompt even if the reply left
  -- a Markdown fence open. Avoid rescanning a long transcript on normal turns.
  local row = chat.builder.state.current_header_line
  local user = require("codecompanion.config").constants.USER_ROLE
  if row and chat.builder.state.last_role == user
    and vim.api.nvim_buf_get_lines(chat.bufnr, row, row + 1, false)[1] == chat.ui:format_header(chat.ui.roles.user)
  then
    return
  end
  local prompt, reply = last_prompt(chat)
  if not prompt and reply then
    chat:add_buf_message({ role = user, content = "" }, { force_role = true })
    chat.header_line = chat.builder.state.current_header_line + 1
  end
end

local function recover_draft(chat)
  local row, reply = last_prompt(chat)
  if row or reply then return row end
  local lines = vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false)
  local user = chat.ui:format_header(chat.ui.roles.user)

  -- Typing over the initial heading is safe to repair only in a fresh chat.
  for _, message in ipairs(chat.messages) do
    if message.role ~= "system" and (not message.opts or message.opts.visible ~= false) then return end
  end
  if vim.bo[chat.bufnr].modifiable and vim.trim(table.concat(lines, "\n")) ~= "" then
    vim.api.nvim_buf_set_lines(chat.bufnr, 0, 0, false, { user, "" })
    return 0
  end
end

-- Streaming edits can leave header_line inside a draft. Locate the real user
-- heading before CodeCompanion parses the turn, never an earlier reply.
local function submit_draft(chat, submit, args)
  local parser = require("codecompanion.interactions.chat.parser")
  local row = parser.headers(chat) or recover_draft(chat)
  if not row then
    local header = chat.ui:format_header(chat.ui.roles.user)
    return vim.notify("pr-tour: put " .. header .. " on its own line above your draft. Nothing sent.", vim.log.levels.WARN)
  end
  local lines = vim.api.nvim_buf_get_lines(chat.bufnr, row + 1, -1, false)
  for _, line in ipairs(lines) do
    if line:match("^## CodeCompanion%f[%W]") then
      -- A stale parse can return the previous turn even with a visible prompt.
      local latest = last_prompt(chat)
      if not latest or latest <= row then
        local header = chat.ui:format_header(chat.ui.roles.user)
        return vim.notify("pr-tour: put " .. header .. " above your new text. Nothing sent.", vim.log.levels.WARN)
      end
      row = latest
      lines = vim.api.nvim_buf_get_lines(chat.bufnr, row + 1, -1, false)
      break
    end
  end
  chat.header_line = row + 1
  local start = 1
  while lines[start] and not lines[start]:match("%S") do
    start = start + 1
  end
  local image = false
  if lines[start] == "> Context:" then
    start = start + 1
    while lines[start] and lines[start]:match("^> %- ") do
      image = image or lines[start]:find("<image>", 1, true) ~= nil
      start = start + 1
    end
  end
  local draft = vim.trim(table.concat(lines, "\n", start))
  if draft == "" and not image then
    return vim.notify("pr-tour: empty draft. Nothing sent.", vim.log.levels.WARN)
  end

  -- The Markdown parser can mistake quoted text for context. Fall back at
  -- the parser boundary so normal tool, attachment and size checks still run.
  local messages = parser.messages
  parser.messages = function(current, first)
    if current ~= chat then return messages(current, first) end
    parser.messages = messages
    local parsed = messages(current, first)
    if draft ~= "" and not (parsed and parsed.content:match("%S")) then
      return { content = draft }
    end
    return parsed
  end
  local ok, result = pcall(submit, chat, args)
  parser.messages = messages
  if not ok then error(result, 0) end
  return result
end

---Open a CodeCompanion chat about the review in `win`.
---@param opts { win: integer, choice: table, context: string, focus: fun(): string, intro: string }
---@return table chat
function M.open(opts)
  local Chat = require("codecompanion.interactions.chat")
  local context_utils = require("codecompanion.utils.context")
  -- Keep the chat to questions and answers: context (its tools, attached code) still goes
  -- to the model but isn't listed in the buffer. Chat.new adds the tools, so hide during it.
  local Context = require("codecompanion.interactions.chat.context")
  local add = Context.add
  local function hidden_add(self, item)
    if item then
      item.opts = item.opts or {}
      item.opts.visible = false
    end
    return add(self, item)
  end
  local adapter = M.adapter(opts.choice)
  local tools = M.tools()
  Context.add = hidden_add
  local made, chat = pcall(Chat.new, {
    adapter = adapter,
    buffer_context = context_utils.get(vim.api.nvim_get_current_buf()),
    hidden = true,
    title = "pr-tour",
    intro_message = opts.intro,
    ignore_system_prompt = true, -- ours describes the review instead
    stop_context_insertion = true,
    -- Push tools enforce their own approval in auto mode.
    tools = tools,
    approval_mode = "auto",
    callbacks = {
      -- Each question carries what the reviewer is looking at right now.
      on_before_submit = {
        function(c)
          M.set_tagged(c, FOCUS_TAG, opts.focus())
          M.scroll_question(c)
        end,
      },
    },
  })
  Context.add = add
  if not made then
    error(chat)
  end
  if not chat then
    error("CodeCompanion could not create a chat")
  end
  local reset = chat.reset
  function chat:reset()
    reset(self)
    ensure_prompt(self)
  end

  -- Submitting again makes CodeCompanion mark the pending tool as orphaned.
  -- Leave the approval keys active until the reviewer makes a choice.
  local submit = chat.submit
  function chat:submit(args)
    if self._prt_pasting then
      return vim.notify("pr-tour: wait for the image to attach before sending.", vim.log.levels.WARN)
    end
    if self.tool_orchestrator then
      local msg = self._prt_approval and "Approval pending. Use the listed keys in normal mode."
        or "A review tool is still running."
      vim.notify("pr-tour: " .. msg, vim.log.levels.WARN)
      return
    end
    if self.current_request or (args and (args.auto_submit or args.regenerate)) then
      return submit(self, args)
    end
    return submit_draft(self, submit, args)
  end
  -- The stream builder checks cursor position and folds on every write.
  -- Its last window may now hold Tour, or have been closed by Ctrl-K.
  local ui = chat.ui
  local is_following = ui.is_following
  if is_following then
    function ui:is_following()
      return self:is_visible() and is_following(self)
    end
  end
  -- Keep removable image labels visible. CodeCompanion counts the hidden tools
  -- when deciding whether to insert the first context header, so render it here.
  function chat.context:add(item)
    local image = item and item.id and item.id:match("^<image>")
    if image then
      item.opts = item.opts or {}
      item.opts.sync_diff = false
    end
    hidden_add(self, item)
    if image then
      item.opts.visible = true
      if chat.header_line == 1 then chat.prompt:set_header_line({ messages = chat.messages }) end
      self:clear_rendered()
      self:render()
    end
  end
  vim.keymap.set("i", "<C-v>", function() paste(chat, "i") end,
    { buffer = chat.bufnr, desc = "pr-tour: paste an image or text" })
  vim.keymap.set("n", "<C-v>", function() paste(chat, "n") end,
    { buffer = chat.bufnr, desc = "pr-tour: attach clipboard image or start Visual Block" })
  vim.keymap.set("n", "<leader>ri", function() paste(chat) end,
    { buffer = chat.bufnr, desc = "pr-tour: attach clipboard image" })
  -- CodeCompanion treats missing context rows as deletions on submit. Keep the
  -- hidden review tools in this chat’s context without rendering them in the prompt.
  local get_from_chat = chat.context.get_from_chat
  function chat.context:get_from_chat()
    local ids = get_from_chat(self)
    for _, item in ipairs(chat.context_items) do
      if item.opts and item.opts.visible == false and chat.tool_registry.schemas[item.id] then
        table.insert(ids, item.id)
      end
    end
    return ids
  end
  M.set_tagged(chat, CONTEXT_TAG, opts.context)
  chat.ui:show_in_win({ winnr = opts.win })
  chat._prt_group = vim.api.nvim_create_augroup("pr_tour_cc_" .. chat.bufnr, { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = chat._prt_group,
    pattern = { "CodeCompanionToolApprovalRequested", "CodeCompanionToolApprovalFinished", "CodeCompanionToolsFinished" },
    callback = function(ev)
      if ev.data and ev.data.bufnr == chat.bufnr then
        chat._prt_approval = ev.match == "CodeCompanionToolApprovalRequested"
      end
    end,
  })
  return chat
end

---Replace a hidden system message identified by `tag`.
function M.set_tagged(chat, tag, content)
  chat:remove_tagged_message(tag)
  chat:add_message({ role = "system", content = content }, { visible = false, _meta = { tag = tag } })
end

---Show an existing chat in `win` (after the pane was hidden).
function M.show(chat, win)
  chat.ui:show_in_win({ winnr = win })
end

---Put text on the prompt line at the end of the chat buffer.
function M.prefill(chat, text)
  local buf = chat.bufnr
  local last = vim.api.nvim_buf_line_count(buf)
  local cur = vim.api.nvim_buf_get_lines(buf, last - 1, last, false)[1] or ""
  if cur:match("%S") then
    vim.api.nvim_buf_set_lines(buf, last, last, false, { text })
  else
    vim.api.nvim_buf_set_lines(buf, last - 1, last, false, { text })
  end
end

---Add text to the end of the prompt line, after anything already typed.
function M.append(chat, text)
  local buf = chat.bufnr
  local last = vim.api.nvim_buf_line_count(buf)
  local cur = vim.api.nvim_buf_get_lines(buf, last - 1, last, false)[1] or ""
  local new = cur:match("%S") and (cur:gsub("%s+$", "") .. " " .. text) or text
  vim.api.nvim_buf_set_lines(buf, last - 1, last, false, { new })
end

---Attach code the reviewer pointed at, shown as a context item in the chat.
function M.add_code(chat, ref, code, ft)
  chat:add_context({
    role = "user",
    content = ("Code at %s:\n```%s\n%s\n```"):format(ref, ft or "", code),
  }, { source = "pr-tour", id = "<ref>" .. ref .. "</ref>", visible = false })
end

-- Leave the transcript unfolded. CodeCompanion follows streaming output and
-- stops following when the reviewer scrolls back.
local function questions(chat)
  local header = "## " .. (require("codecompanion.config").interactions.chat.roles.user or "Me")
  local rows, answered = {}, false
  for i, line in ipairs(vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false)) do
    if line == header then
      table.insert(rows, i)
      answered = false
    elseif line:match("^## ") then
      answered = true
    end
  end
  return rows, answered
end

local function scroll_to(chat, row, jump)
  local win = chat.ui.winnr
  if not row or not win or not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= chat.bufnr then
    return
  end
  vim.api.nvim_win_call(win, function()
    if jump then
      vim.api.nvim_win_set_cursor(win, { row, 0 })
    end
    vim.fn.winrestview({ topline = row })
  end)
end

---Scroll once after CodeCompanion positions the cursor for a new question.
---@param chat table
function M.scroll_question(chat)
  local rows = questions(chat)
  local row = rows[#rows]
  vim.schedule(function()
    scroll_to(chat, row, false)
  end)
end

---Jump between questions without hiding any messages.
---@param chat table
---@param delta integer
---@return integer, integer
function M.step_exchange(chat, delta)
  local rows, answered = questions(chat)
  if not answered and not chat._turn_in_progress then
    table.remove(rows)
  end
  local win = chat.ui.winnr
  if #rows == 0 or not win or not vim.api.nvim_win_is_valid(win) then
    return 0, 0
  end
  local cursor = vim.api.nvim_win_get_cursor(win)[1]
  local current = 1
  for i, row in ipairs(rows) do
    if row <= cursor then
      current = i
    end
  end
  local k = math.max(1, math.min(current + delta, #rows))
  scroll_to(chat, rows[k], true)
  return k, #rows
end

function M.close(chat)
  if chat._prt_group then
    pcall(vim.api.nvim_del_augroup_by_id, chat._prt_group)
  end
  pcall(function()
    chat:close()
  end)
end

return M
