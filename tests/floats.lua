-- Mouse events need Neovim's input loop, which doesn't run under -l.
vim.opt.rtp:prepend(vim.env.PR_TOUR_PLUGIN)
vim.opt.mouse = "a"
local floats = require("pr_tour.floats")
local s = {
  tab = vim.api.nvim_get_current_tabpage(),
  augroup = vim.api.nvim_create_augroup("float_test", {}),
  floating = true,
  boxes = {},
}
for _, pane in ipairs({ "win", "chat_win" }) do
  s[pane] = floats.open(s, pane, vim.api.nvim_create_buf(false, true))
  vim.wo[s[pane]].winbar = pane
end
local clicked = {}
package.loaded["pr_tour.session"] = {
  pane_click = function(id, _, button)
    if button == "l" then
      table.insert(clicked, id)
    end
  end,
}
vim.o.laststatus = 3
local hidden_panes = { tab = s.tab }
floats.toolbar(hidden_panes)
local renders = 0
local hidden, selected
s.step_lines = { [1] = 2 }
vim.api.nvim_buf_set_lines(vim.api.nvim_win_get_buf(s.win), 0, -1, false, { "  2. A tour step" })
floats.attach(s, function()
  renders = renders + 1
end, function(pane)
  hidden = pane
end, nil, function(step)
  selected = step
end)

local config = vim.api.nvim_win_get_config
local tour, chat = config(s.win), config(s.chat_win)
local events = {}
local function gesture(x, y, dx, dy)
  table.insert(events, { "press", y, x })
  table.insert(events, { "drag", y + dy, x + dx })
  table.insert(events, { "release", y + dy, x + dx })
end
gesture(2, vim.o.lines - 2, 0, 0)
gesture(9, vim.o.lines - 2, 0, 0)
table.insert(events, { "press", tour.row + 2, tour.col + 6 })
table.insert(events, { "release", tour.row + 2, tour.col + 6 })
gesture(tour.col + 5, tour.row + 1, -2, -4)
gesture(tour.col - 2 + tour.width - 1, tour.row - 4 + tour.height + 1, -3, 2)
gesture(chat.col, chat.row + 3, 3, 0)
gesture(chat.col + 6, chat.row + 3, 0, 0)
gesture(chat.col + chat.width - 1, chat.row, 0, 0)

local function check()
  assert(selected == 2, "click selects the step in the review pane")
  assert(vim.deep_equal(clicked, { 1, 2 }), "native Chat and Tour status line buttons")
  local moved, resized = config(s.win), config(s.chat_win)
  assert(moved.row == tour.row - 4 and moved.col == tour.col - 2, "dragging the winbar")
  assert(moved.width == tour.width - 3 and moved.height == tour.height + 2, "corner resize")
  assert(resized.col == chat.col + 3 and resized.width == chat.width - 3, "left edge resize")
  assert(renders == 4 and vim.api.nvim_get_current_win() == s.chat_win, "normal text click")
  assert(hidden == "chat_win", "clicking × hides the chat")
  assert(s.last_pane == "chat_win" and resized.zindex > moved.zindex, "focus raises chat")
  vim.api.nvim_win_close(s.win, true)
  s.win = floats.open(s, "win", vim.api.nvim_create_buf(false, true))
  assert(config(s.win).width == moved.width and config(s.win).row == moved.row, "reopen position")
  floats.clear_toolbar(hidden_panes)
  floats.detach()
end

local function next_event()
  local event = table.remove(events, 1)
  if event then
    vim.cmd.redraw()
    vim.api.nvim_input_mouse("left", event[1], "", 0, event[2], event[3])
    return vim.defer_fn(next_event, 30)
  end
  local ok, err = pcall(check)
  io.stdout:write(
    (ok and "ok   floating pane mouse gestures and position" or "FAIL " .. err) .. "\n"
  )
  vim.cmd(ok and "qa!" or "cq!")
end
vim.defer_fn(next_event, 30)
