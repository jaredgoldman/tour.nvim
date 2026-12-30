-- Web links and plain references to lines under review.
local M = {}

---Keep the full path for navigation but show only the filename in the narrow tour pane.
---@param text string
---@param step table
---@return string label, table? target
function M.caller(text, step)
  if text:find("← here", 1, true) then
    return text, step
  end
  local label, path, line = text:match("^(.-)%s*`([^`]+):(%d+)`$")
  if not path then
    label, path, line = text:match("^(.-)%s*%(([^()]+):(%d+)%)$")
  end
  if not path then
    label, path, line = text:match("^(.-)%s*([^%s:]+):(%d+)$")
  end
  if not path or tonumber(line) < 1 or path:find("%c") then
    return text
  end
  path = path:gsub("^%./", "")
  if path == "" or path:sub(1, 1) == "/" or ("/" .. path .. "/"):find("/../", 1, true) then
    return text
  end
  local ref = vim.fs.basename(path) .. ":" .. line
  return (label == "" and ref or label .. "  " .. ref),
    { file = path, line = tonumber(line), side = step.side }
end

---Parse a git remote URL into host and owner/repo.
---Handles https://host/o/r(.git), ssh://user@host:port/o/r(.git) and user@host:o/r(.git).
---@return {host: string, repo: string, github: boolean}|nil
function M.parse_remote(url)
  url = vim.trim(url or ""):gsub("%.git$", ""):gsub("/$", "")
  local host, path
  local rest = url:match("^%a[%w+.-]*://(.+)$")
  if rest then
    rest = rest:gsub("^[^@/]+@", "") -- drop user@
    host, path = rest:match("^([^/:]+):?%d*/(.+)$")
  else
    host, path = url:match("^[^@/]+@([^:/]+):(.+)$")
  end
  if not host then
    return nil
  end
  return { host = host, repo = path, github = host == "github.com" }
end

local function range(prefix, first, last)
  if last and last > first then
    return ("%s%d-%s%d"):format(prefix, first, prefix, last)
  end
  return prefix .. first
end

local function encode_path(p)
  return (p:gsub("[^%w%-%._~/]", function(c)
    return ("%%%02X"):format(c:byte())
  end))
end

---@param ctx PrTourContext
---@param remote {host: string, repo: string, github: boolean}
---@param t {path: string, side: "old"|"new", first: integer, last?: integer}
function M.web(ctx, remote, t)
  if remote.github and ctx.number then
    -- The PR's "Files changed" view, where comments are made.
    return ("https://github.com/%s/pull/%d/files#diff-%s%s"):format(
      remote.repo,
      ctx.number,
      vim.fn.sha256(t.path),
      range(t.side == "old" and "L" or "R", t.first, t.last)
    )
  end
  local sha = t.side == "old" and ctx.merge_base or ctx.head_sha
  local kind = remote.github and "blob" or "src/commit" -- Forgejo/Gitea use /src/commit/
  return ("https://%s/%s/%s/%s/%s#%s"):format(
    remote.host,
    remote.repo,
    kind,
    sha,
    encode_path(t.path),
    range("L", t.first, t.last)
  )
end

---`path:12` or `path:12-20`, marked when it refers to the version before the change.
function M.ref(t)
  local lines = (t.last and t.last > t.first) and ("%d-%d"):format(t.first, t.last) or tostring(t.first)
  return ("%s:%s%s"):format(t.path, lines, t.side == "old" and " (before the change)" or "")
end

-- Columns from the cursor and Lua patterns are both byte offsets.
local function under_cursor()
  local text = vim.api.nvim_get_current_line()
  local col = vim.api.nvim_win_get_cursor(0)[2] + 1
  for _, pattern in ipairs({ "()%b[]%((.-)%)()", "()`([^`]+)`()", "()([^%s`%[%]%(%)]+)()" }) do
    for first, target, last in text:gmatch(pattern) do
      if first <= col and col < last then
        return target:gsub("[.,;]+$", "")
      end
    end
  end
end

---Follow a local file reference in the chat without replacing any review panes.
---@param root string
---@param limit integer
---@param group integer
---@return boolean handled
function M.open_chat_file(root, limit, group)
  local target = under_cursor()
  if not target then
    return false
  end
  local path, line = target:match("^(.-)[:#]L?(%d+)[%-:L%d]*$")
  path = vim.uri_decode(path or target):gsub("^file://", "")
  local file = vim.uv.fs_realpath(vim.startswith(path, "/") and path or vim.fs.joinpath(root, path))
  local stat = file and vim.uv.fs_stat(file)
  if not stat or stat.type ~= "file" or not vim.fs.relpath(vim.uv.fs_realpath(root), file) then
    return false
  end
  if stat.size > limit then
    vim.notify("pr-tour: skipped large file " .. path, vim.log.levels.WARN)
    return true
  end

  local chat = vim.api.nvim_get_current_win()
  local width, height = math.floor(vim.o.columns * 0.88), math.floor(vim.o.lines * 0.8)
  -- Give this window its own return point. Native Ctrl-O still unwinds any
  -- further definition jumps first, even if the file is also open in the diff.
  local back = vim.api.nvim_create_buf(false, true)
  vim.bo[back].bufhidden = "hide"
  local win = vim.api.nvim_open_win(back, true, {
    relative = "editor", border = "rounded", width = width, height = height,
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2) - 1,
    footer = " Ctrl-O · back to chat ", footer_pos = "center",
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group, pattern = tostring(win), once = true,
    callback = function()
      vim.schedule(function()
        if vim.api.nvim_buf_is_valid(back) then
          vim.api.nvim_buf_delete(back, { force = true })
        end
      end)
    end,
  })
  vim.wo[win].cursorbind = false
  vim.wo[win].scrollbind = false
  vim.cmd("normal! m'")
  local buf = vim.fn.bufadd(file)
  vim.api.nvim_win_set_buf(win, buf)
  vim.bo[buf].buflisted = true
  vim.api.nvim_win_set_cursor(win, { math.max(1, math.min(tonumber(line) or 1, vim.api.nvim_buf_line_count(buf))), 0 })
  vim.cmd("normal! zz")
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group, buffer = back, once = true,
    callback = vim.schedule_wrap(function()
      if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == back then
        vim.api.nvim_win_close(win, true)
        if vim.api.nvim_win_is_valid(chat) then
          vim.api.nvim_set_current_win(chat)
        end
      end
    end),
  })
  return true
end

return M
