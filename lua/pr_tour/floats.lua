-- Movable review panes. Only their borders and winbars capture mouse gestures.
local config = require("pr_tour.config")
local M = {}

local ns = vim.api.nvim_create_namespace("pr_tour_floats")
local function minimized(s, win)
  return not win
    or not vim.api.nvim_win_is_valid(win)
    or (s.floating and s.zoom and (not s.zoom.width or s.zoom.float_width) and s.zoom.win ~= win)
end

local function buttons(s)
  local items = {}
  local function add(id, label, group)
    table.insert(
      items,
      ("%%%d@v:lua.require'pr_tour.session'.pane_click@%%#%s# %s %%*%%T"):format(id, group, label)
    )
  end
  if minimized(s, s.chat_win) then
    add(1, "Chat", "PrTourLabelFiles")
  end
  if minimized(s, s.win) then
    add(2, "Tour", "PrTourLabelTour")
  end
  return table.concat(items, " ")
end

-- Lualine regenerates the status line on every refresh. Decorate its output
-- only while a review pane is minimized, preserving the user's configuration.
local function with_lualine(s, line)
  local original = line.statusline
  local function statusline(...)
    local text = original(...)
    if vim.api.nvim_get_current_tabpage() == s.tab and s.restore_buttons then
      return s.restore_buttons .. " " .. (text or "")
    end
    return text
  end
  line.statusline = statusline
  return function()
    if line.statusline == statusline then
      line.statusline = original
    end
    line.refresh({ place = { "statusline" } })
  end
end

---@param s table
function M.clear_toolbar(s)
  s.restore_buttons = nil
  if s.reset_line then
    s.reset_line()
    s.reset_line = nil
  end
  for win, saved in pairs(s.saved_lines or {}) do
    if vim.api.nvim_win_is_valid(win) and vim.wo[win].statusline == saved.applied then
      vim.wo[win].statusline = saved.original
    end
  end
  s.saved_lines = nil
end

---@param s table
function M.toolbar(s)
  local items = buttons(s)
  if items == "" then
    return M.clear_toolbar(s)
  end
  local line = package.loaded.lualine
  if line and line.statusline then
    if items == s.restore_buttons then
      return
    end
    if not s.reset_line then
      M.clear_toolbar(s)
      s.reset_line = with_lualine(s, line)
    end
    s.restore_buttons = items
    line.refresh({ place = { "statusline" } })
    return
  end
  -- Without a status-line plugin, use local options on review windows only.
  M.clear_toolbar(s)
  s.saved_lines = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(s.tab)) do
    if vim.api.nvim_win_get_config(win).relative == "" or win == s.win or win == s.chat_win then
      local original = vim.api.nvim_get_option_value("statusline", { win = win, scope = "local" })
      local text = vim.wo[win].statusline
      local applied = items .. " " .. (text ~= "" and text or "%<%f %m%=%l:%c")
      s.saved_lines[win] = { original = original, applied = applied }
      vim.wo[win].statusline = applied
    end
  end
end

local press, drag, release =
  vim.keycode("<LeftMouse>"), vim.keycode("<LeftDrag>"), vim.keycode("<LeftRelease>")

local function clamp(n, min, max)
  return math.min(max, math.max(min, n))
end

local function geometry(s, pane)
  -- Allow for the two border cells, the status line and command line.
  local cols = math.max(1, vim.o.columns - 2)
  local rows = math.max(2, vim.o.lines - vim.o.cmdheight - 3)
  if s.zoom and not s.zoom.width then
    if s[pane] == s.zoom.win then
      return {
        relative = "editor",
        width = cols,
        height = rows,
        row = 0,
        col = 0,
        hide = false,
        focusable = true,
      }
    end
    return { hide = true, focusable = false }
  end
  local box = s.boxes[pane] or {}
  if s.zoom and s.zoom.float_width then
    if s[pane] ~= s.zoom.win then return { hide = true, focusable = false } end
    box = vim.tbl_extend("force", box, { col = 0, width = cols })
  end
  local width = clamp(box.width or math.floor((cols - 5) / 2), 16, cols)
  local height =
    clamp(box.height or math.floor(vim.o.lines * config.options.bottom_height) - 2, 5, rows)
  return {
    relative = "editor",
    hide = false,
    focusable = true,
    width = width,
    height = height,
    col = clamp(box.col or (pane == "win" and cols - width - 1 or 1), 0, cols - width),
    row = clamp(box.row or rows - height, 0, rows - height),
  }
end

---@param s table
function M.refresh(s)
  if not s.floating then
    return
  end
  for _, pane in ipairs({ "win", "chat_win" }) do
    local win = s[pane]
    if win and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_set_config(win, geometry(s, pane))
    end
  end
end

---@param s table
---@param pane "win"|"chat_win"
---@param buf integer
---@return integer
function M.open(s, pane, buf)
  local opts = geometry(s, pane)
  opts.border = "rounded"
  opts.style = "minimal"
  opts.title = " × "
  opts.title_pos = "right"
  opts.footer = " ↘ "
  opts.footer_pos = "right"
  return vim.api.nvim_open_win(buf, false, opts)
end

local function raise(s, active)
  for _, win in pairs({ s.win, s.chat_win }) do
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_set_config(win, { zindex = win == active and 52 or 51 })
    end
  end
end

local function begin(s, pos, hide)
  local pane = pos.winid == s.win and "win" or pos.winid == s.chat_win and "chat_win"
  if not pane then
    return
  end
  local box = vim.api.nvim_win_get_config(pos.winid)
  if pos.winrow == 1 and pos.wincol >= box.width - 1 and pos.wincol <= box.width + 1 then
    vim.schedule(function()
      if s[pane] == pos.winid and vim.api.nvim_win_is_valid(pos.winid) then
        hide(pane)
      end
    end)
    return function() end -- consume the rest of the gesture
  end
  local bottom = pos.winrow == box.height + 2
  local left = pos.wincol == 1
  -- Include the ↘ grip in the bottom-right corner's hit area.
  local right = pos.wincol == box.width + 2 or (bottom and pos.wincol >= box.width - 1)
  if s.zoom or (pos.winrow > 2 and not (left or right or bottom)) then
    return
  end
  -- A drag consumes the click, so Neovim won't focus the raised pane for us.
  vim.schedule(function()
    if s[pane] == pos.winid and vim.api.nvim_win_is_valid(pos.winid) then
      vim.api.nvim_set_current_win(pos.winid)
    end
  end)
  return function(p)
    if s[pane] ~= pos.winid or not vim.api.nvim_win_is_valid(pos.winid) then
      return
    end
    local dx, dy = p.screencol - pos.screencol, p.screenrow - pos.screenrow
    local w, h, x, y = box.width, box.height, box.col, box.row
    if left then
      dx = clamp(dx, -x, w - 16)
      x, w = x + dx, w - dx
    elseif right then
      w = math.min(w + dx, vim.o.columns - x - 2)
    elseif not bottom then
      x, y = x + dx, y + dy
    end
    if bottom then
      h = math.min(h + dy, vim.o.lines - vim.o.cmdheight - y - 3)
    end
    s.boxes[pane] = { width = w, height = h, col = x, row = y }
    vim.api.nvim_win_set_config(pos.winid, geometry(s, pane))
  end
end

---@param s table
---@param render fun()
---@param hide fun(pane: string)
---@param unzoom? fun()
---@param select_step? fun(step: integer)
function M.attach(s, render, hide, unzoom, select_step)
  vim.api.nvim_create_autocmd("WinEnter", {
    group = s.augroup,
    callback = function()
      local win = vim.api.nvim_get_current_win()
      if s.floating and (win == s.win or win == s.chat_win) then
        -- API calls can still enter a hidden, non-focusable float.
        if s.zoom and s.zoom.win ~= win and unzoom then
          unzoom()
        end
        s.last_pane = win == s.win and "win" or "chat_win"
        raise(s, win)
      end
    end,
  })
  local move, pressed_step
  vim.on_key(function(key)
    if key ~= press and key ~= drag and key ~= release then
      return
    end
    if vim.api.nvim_get_current_tabpage() ~= s.tab then
      move, pressed_step = nil, nil
      return
    end
    local pos = vim.fn.getmousepos()
    if select_step then
      local step = pos.winid == s.win and s.step_lines[pos.line]
      if key == release and step and pressed_step == step then
        vim.schedule(function() select_step(step) end)
      end
      pressed_step = key == press and step or nil
    end
    if not s.floating then return end
    if key == press then
      move = begin(s, pos, hide)
    end
    if move then
      if key ~= press then
        move(pos)
      end
      if key == release then
        move = nil
        vim.schedule(render)
      end
      return ""
    end
  end, ns)
  vim.api.nvim_create_autocmd("VimResized", {
    group = s.augroup,
    callback = function()
      if s.floating then
        M.refresh(s)
        render()
      end
    end,
  })
end

function M.detach()
  vim.on_key(nil, ns)
end

return M
