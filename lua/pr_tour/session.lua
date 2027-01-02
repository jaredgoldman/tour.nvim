-- One review session in a diffview tab: before | after diffs on top, a chat | the tour
-- below, your file explorer on the far left. Questions never modify the tour.
local config = require("pr_tour.config")
local git = require("pr_tour.git")
local tour_mod = require("pr_tour.tour")
local providers = require("pr_tour.providers")
local picker = require("pr_tour.picker")
local cc = require("pr_tour.cc")
local lsp = require("pr_tour.lsp")
local floats = require("pr_tour.floats")

local M = {}

local ns = vim.api.nvim_create_namespace("pr_tour")
local link_ns = vim.api.nvim_create_namespace("pr_tour_links")
local SPIN = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

---@type table|nil
local S = nil

local valid_win, show_bottom, align_panes, ensure_cc, restore_zoom, map_buffer -- defined below
local with_choice -- defined with the AI jobs below

-- Pane labels are solid badges in the theme's own red/green/accent colors.
local function setup_highlights()
  local function fg(name, fallback)
    local hl = vim.api.nvim_get_hl(0, { name = name, link = false })
    return hl.fg or fallback
  end
  local function badge(name, color)
    vim.api.nvim_set_hl(0, name, { default = true, fg = color, reverse = true, bold = true })
  end
  badge("PrTourLabelBefore", fg("DiagnosticError", 0xe06c75))
  badge("PrTourLabelAfter", fg("DiagnosticOk", fg("String", 0x98c379)))
  badge("PrTourLabelTour", fg("Function", 0x61afef))
  badge("PrTourLabelFiles", fg("Comment", 0x7f848e))
  -- The step's lines are marked in the gutter, never with a background: a background
  -- reads as a diff change on top of diff mode's own colors.
  vim.api.nvim_set_hl(0, "PrTourStepSign", { default = true, fg = fg("Function", 0x61afef), bold = true })
  badge("PrTourHighlight", fg("DiagnosticWarn", 0xe5c07b))
  vim.api.nvim_set_hl(0, "PrTourStepMark", { default = true, link = "PrTourLabelTour" })
  vim.api.nvim_set_hl(0, "PrTourChatBusy", { default = true, fg = fg("DiagnosticInfo", 0x61afef), bold = true })

  -- Saturated tints keep additions visible even on green terminal backgrounds.
  local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
  local bg = normal.bg or (vim.o.background == "light" and 0xffffff or 0x101418)
  local function blend(color, amount)
    local out = 0
    for shift = 16, 0, -8 do
      local c = math.floor(color / 2 ^ shift) % 256
      local b = math.floor(bg / 2 ^ shift) % 256
      out = out + math.floor(b + (c - b) * amount + 0.5) * 2 ^ shift
    end
    return out
  end
  local red = fg("DiagnosticError", 0xe06c75)
  local green = fg("DiagnosticOk", fg("String", 0x98c379))
  -- Keep syntax foregrounds readable even with pastel accents on transparent themes.
  local function diff_tint(name, color, tint)
    vim.api.nvim_set_hl(0, name, { bg = blend(tint, 0.18) })
    vim.api.nvim_set_hl(0, name .. "Text", {
      bg = blend(tint, 0.28),
      underline = true,
      sp = blend(color, 0.65),
    })
  end
  diff_tint("PrTourDiffDel", red, 0xef4444)
  diff_tint("PrTourDiffAdd", green, 0x00d060)
  vim.api.nvim_set_hl(0, "PrTourDiffFiller", { fg = blend(fg("Comment", 0x7f848e), 0.35) })
end

local GITHUB_WINHL = {
  a = {
    "DiffAdd:PrTourDiffDel", -- lines only on the before side were removed
    "DiffChange:PrTourDiffDel",
    "DiffText:PrTourDiffDelText",
    "DiffTextAdd:PrTourDiffDelText",
    "DiffDelete:PrTourDiffFiller",
  },
  b = {
    "DiffAdd:PrTourDiffAdd",
    "DiffChange:PrTourDiffAdd",
    "DiffText:PrTourDiffAddText",
    "DiffTextAdd:PrTourDiffAddText",
    "DiffDelete:PrTourDiffFiller",
  },
}

---Keep each source line on one row, even when only one side has inlay hints.
local function style_diff(v)
  local opts = v and v.winopts and v.winopts.diff2
  if not opts then
    return
  end
  local layout = v.cur_layout
  for _, side in ipairs({ "a", "b" }) do
    opts[side].wrap = false
    if config.options.github_colors then
      opts[side].winhl = GITHUB_WINHL[side]
    end
    local w = layout and layout.a and layout[side]
    if w and w.id and vim.api.nvim_win_is_valid(w.id) then
      vim.wo[w.id].wrap = false
      if config.options.github_colors then
        vim.wo[w.id].winhighlight = table.concat(GITHUB_WINHL[side], ",")
      end
    end
  end
end
setup_highlights()
vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("pr_tour_highlights", { clear = true }),
  callback = setup_highlights,
})

local function notify(msg, level)
  vim.notify("pr-tour: " .. msg, level or vim.log.levels.INFO)
end

local function lib()
  return require("diffview.lib")
end

local function view()
  if not S or S.ctx.codebase then
    return nil
  end
  local v = lib().tabpage_to_view(S.tab)
  return v
end

local function choice_label(c)
  if not c then
    return "?"
  end
  local p = providers.get(c.provider)
  return ("%s · %s%s"):format(p and p.label or c.provider, c.model, c.thinking and (" · " .. c.thinking) or "")
end

local function elapsed(since)
  return math.floor((vim.uv.hrtime() - since) / 1e9)
end

-- A definition jump can replace the working file without changing Diffview's entry.
local function browsed_path(layout)
  local w = layout and layout.b
  if not (w and valid_win(w.id) and w.file) then
    return
  end
  local buf = vim.api.nvim_win_get_buf(w.id)
  if buf ~= w.file.bufnr and vim.bo[buf].buftype == "" then
    local name = vim.api.nvim_buf_get_name(buf)
    if name ~= "" then
      return vim.fs.relpath(S.ctx.root, name)
    end
  end
end

---Path of the file currently shown in the diff, and which side/line the cursor is on.
local function cursor_target()
  if S and S.ctx.codebase and valid_win(S.editor) then
    local buf = vim.api.nvim_win_get_buf(S.editor)
    local path = vim.fs.relpath(S.ctx.root, vim.api.nvim_buf_get_name(buf))
    if path then
      local focused = S.editor == vim.api.nvim_get_current_win()
      return { path = path, side = "new", line = focused and vim.api.nvim_win_get_cursor(S.editor)[1] or nil }
    end
    return
  end
  local v = view()
  local entry = v and v.cur_entry
  if not entry then
    return nil
  end
  local win = vim.api.nvim_get_current_win()
  local layout = v.cur_layout
  local path = layout.b and layout.b.id == win and browsed_path(layout)
  if path then
    return { path = path, side = "new", line = vim.api.nvim_win_get_cursor(win)[1] }
  end
  local side = (layout.a and layout.a.id == win) and "old" or "new"
  if layout.a == nil and S.showing_before then
    side = "old" -- single pane showing the original file
  end
  local in_diff = (layout.a and layout.a.id == win) or (layout.b and layout.b.id == win)
  local line = in_diff and vim.api.nvim_win_get_cursor(win)[1] or nil
  return { path = entry.path, oldpath = entry.oldpath, side = side, line = line }
end

local function is_single(layout)
  return layout and layout.a == nil
end

local function badge(group, text)
  return ("%%#%s# %s %%*"):format(group, text)
end

local function esc(s)
  return (tostring(s or ""):gsub("%%", "%%%%"))
end

local function set_winbar(win, text)
  if win and vim.api.nvim_win_is_valid(win) and vim.wo[win].winbar ~= text then
    vim.wo[win].winbar = text
  end
end

-- Keep the previous tour for merging and recovery, but don't present
-- outdated file notes or links as current during generation.
local function updating(path)
  if S.job and not S.job.incremental then
    return true
  end
  return (S.refresh_pending or S.job) and S.refresh_files and S.refresh_files[path]
end

-- Zoomed and plain-view states are shown on the panes they affect, with the way back.
local function suffix(win)
  local s = ""
  if not S.floating and win and (win == S.win or win == S.chat_win) then
    s = "%= Tab switch  Ctrl-K collapse "
  end
  if S.zoom and S.zoom.win == win then
    local key = S.zoom.width and config.options.keys.zoom_width or config.options.keys.zoom
    s = ("  %%#PrTourLabelFiles# %s %%* %s to restore"):format(S.zoom.width and "WIDE" or "FULLSCREEN", esc(key))
  end
  return s
end

local BUSY_NS = vim.api.nvim_create_namespace("pr_tour_chat_busy")

-- The winbar is easy to miss, so the same status also sits under the
-- chat's last line, where the answer will appear.
local function mark_chat_busy(text)
  local buf = S.cc and S.cc.bufnr
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  if not text then
    vim.api.nvim_buf_clear_namespace(buf, BUSY_NS, 0, -1)
    return
  end
  local last = vim.api.nvim_buf_line_count(buf) - 1
  pcall(vim.api.nvim_buf_set_extmark, buf, BUSY_NS, last, 0, {
    id = 1,
    virt_lines = { { { "" } }, { { "  " .. text, "PrTourChatBusy" } } },
  })
end

local function pane_visible(win)
  return valid_win(win) and vim.api.nvim_get_current_tabpage() == S.tab
    and (not S.floating or not vim.api.nvim_win_get_config(win).hide)
end

local function label_chat()
  if not pane_visible(S.chat_win) then
    return
  end
  local status = S.ctx.codebase and " questions about the codebase" or " questions about the change"
  local busy_text
  if S.cc_started then
    if S.cc._prt_approval then
      status = " Waiting for approval"
      busy_text = "⏸ Waiting for your approval"
    else
      local action = S.cc.tool_orchestrator and "Running tools" or "Thinking"
      busy_text = ("%s %s… %ds"):format(SPIN[(S.tick % #SPIN) + 1], action, elapsed(S.cc_started))
      status = " " .. busy_text
    end
  end
  mark_chat_busy(busy_text)
  set_winbar(
    S.chat_win,
    badge("PrTourLabelFiles", "CHAT")
      .. status
      .. (S.choice and (" · %s/%s"):format(esc(S.choice.provider), esc(S.choice.model)) or "")
      .. suffix(S.chat_win)
  )
end

-- Label every pane: what it shows and which version. Diffview recreates windows when
-- files or layouts change, so this runs again after each of those.
local function label_panes()
  if not S then
    return
  end
  local ctx = S.ctx
  local t = S.tour
  local keys = config.options.keys
  floats.toolbar(S)
  set_winbar(
    S.win,
    badge("PrTourLabelTour", ctx.codebase and "CODEBASE TOUR" or "REVIEW TOUR")
      .. (t and t.steps[S.step] and not updating(t.steps[S.step].file) and (" step %d of %d"):format(S.step, #t.steps) or "")
      .. suffix(S.win)
  )
  label_chat()
  local v = view()
  if not v then
    return
  end
  if v.panel and v.panel.winid then
    set_winbar(v.panel.winid, badge("PrTourLabelFiles", "CHANGED FILES") .. suffix(v.panel.winid))
  end
  local entry, layout = v.cur_entry, v.cur_layout
  if not (entry and layout) then
    return
  end
  local head = ctx.head_ref ~= "" and ctx.head_ref or ctx.head_sha:sub(1, 8)
  local plain = S.plain and (" · plain view (%s for diff)"):format(esc(keys.toggle_diff)) or ""
  local before = badge("PrTourLabelBefore", "BEFORE")
    .. (" %s · %s"):format(esc(ctx.base_ref), esc(entry.oldpath or entry.path))
    .. plain
  local after = badge("PrTourLabelAfter", "AFTER") .. (" %s · %s"):format(esc(head), esc(entry.path)) .. plain
  if layout.a then
    set_winbar(layout.a.id, before .. suffix(layout.a.id))
  end
  if layout.b then
    local path = browsed_path(layout)
    local label = (is_single(layout) and S.showing_before) and before or after
    if path then
      label = badge("PrTourLabelAfter", "FILE") .. " " .. esc(path)
        .. " · " .. esc(keys.reset_panes or ":TourBack") .. " back to diff"
    end
    set_winbar(layout.b.id, label .. suffix(layout.b.id))
  end
end

------------------------------------------------------------------------------
-- Rendering
------------------------------------------------------------------------------

local function wrap(text, width, indent)
  indent = indent or ""
  local out = {}
  for para in ((text or "") .. "\n"):gmatch("(.-)\n") do
    if para == "" then
      table.insert(out, "")
    else
      local line = indent
      for word in para:gmatch("%S+") do
        if #line + #word + 1 > width and #vim.trim(line) > 0 then
          table.insert(out, line)
          line = indent .. word
        else
          line = (vim.trim(line) == "" and indent or (line .. " ")) .. word
        end
      end
      table.insert(out, line)
    end
  end
  return out
end

-- The chat pane: the conversation above a marker line, your question below it.
-- Re-rendering replaces only the part above the marker, so typing isn't disturbed.
local CHAT_MARK = "── ask below"

local function chat_mark_row(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  for i = #lines, 1, -1 do
    if lines[i]:sub(1, #CHAT_MARK) == CHAT_MARK then
      return i - 1
    end
  end
end

local function render_chat()
  if not (S and not S.cc and S.chat_buf and vim.api.nvim_buf_is_valid(S.chat_buf)) then
    return
  end
  local L = {}
  local function add(s)
    table.insert(L, s)
  end
  local function add_text(s)
    vim.list_extend(L, vim.split(s, "\n", { plain = true }))
  end
  if #S.chat == 0 then
    add_text("Ask anything about this change. Questions never change the tour.")
    add_text(("From a diff pane, %s asks about the line under the cursor."):format(config.options.keys.ask))
    add("")
  end
  for _, h in ipairs(S.chat) do
    add_text("**You:** " .. h.q)
    if h.where then
      add("_about " .. h.where .. "_")
    end
    add("")
    if h.a then
      add_text(h.a)
    elseif h.err then
      add_text("⚠ " .. h.err)
    else
      add(("%s thinking… %ds"):format(SPIN[(S.tick % #SPIN) + 1], elapsed(h.started)))
    end
    add("")
  end
  local about = S.ask_target and S.ask_target.path
      and (" about %s%s"):format(S.ask_target.path, S.ask_target.line and (":" .. S.ask_target.line) or "")
    or ""
  add(("%s%s · Enter sends (Ctrl-s in insert mode) ──"):format(CHAT_MARK, about))
  local text = table.concat(L, "\n")
  if text == S.chat_rendered then
    return
  end
  S.chat_rendered = text
  local buf = S.chat_buf
  local row = chat_mark_row(buf)
  if row then
    vim.api.nvim_buf_set_lines(buf, 0, row + 1, false, L)
  else
    table.insert(L, "")
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, L)
  end
  vim.bo[buf].modified = false
  -- Keep the newest message in view unless you're in the chat yourself.
  local w = S.chat_win
  if w and vim.api.nvim_win_is_valid(w) and vim.api.nvim_get_current_win() ~= w then
    vim.api.nvim_win_set_cursor(w, { vim.api.nvim_buf_line_count(buf), 0 })
  end
end

---Replace only the lines that differ. Rewriting the whole buffer on every spinner tick
---re-highlights it each time, which makes headers flicker.
local function set_changed_lines(buf, L)
  local old = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local first = 1
  while first <= #old and first <= #L and old[first] == L[first] do
    first = first + 1
  end
  if first > #old and first > #L then
    return
  end
  local eo, en = #old, #L
  while eo >= first and en >= first and old[eo] == L[en] do
    eo, en = eo - 1, en - 1
  end
  vim.api.nvim_buf_set_lines(buf, first - 1, eo, false, vim.list_slice(L, first, en))
end

local function render()
  if not S or not (S.buf and vim.api.nvim_buf_is_valid(S.buf)) then
    return
  end
  local width = (S.win and vim.api.nvim_win_is_valid(S.win)) and vim.api.nvim_win_get_width(S.win) - 2
    or config.options.sidebar_width - 2
  if S.zoom and S.zoom.peer and S.zoom.peer == S.win then
    -- Keep wrapping at the original width while the tour is squeezed shut.
    width = S.zoom.peer_width - 2
  end
  local L, step_lines, caller_lines = {}, {}, {}
  local function add(s)
    table.insert(L, s)
  end
  local function addw(s, indent)
    vim.list_extend(L, wrap(s, width, indent))
  end

  local ctx = S.ctx
  add(ctx.number and ("# PR #%d · %s"):format(ctx.number, ctx.title) or ("# %s"):format(ctx.title))
  add(ctx.codebase and ("Branch `%s`"):format(ctx.head_ref) or ("`%s` ← `%s`"):format(ctx.base_ref, ctx.head_ref ~= "" and ctx.head_ref or ctx.head_sha:sub(1, 8)))
  if ctx.review_dir then
    add(("Checked out in `%s`"):format(vim.fn.fnamemodify(ctx.review_dir, ":~")))
  elseif not ctx.worktree then
    add("Read-only: this PR isn't checked out here, so there's no LSP.")
  end
  add("")

  if next(ctx.skipped) then
    local paths = vim.tbl_keys(ctx.skipped)
    table.sort(paths)
    local extra = #paths > 3 and (" and %d more"):format(#paths - 3) or ""
    addw(("**Large files skipped:** %s%s"):format(table.concat(paths, ", ", 1, math.min(3, #paths)), extra))
    add("")
  end
  if S.bruno_job and not S.bruno_job.notified then
    local job = S.bruno_job
    addw(("%s API export · %s · %s · %ds"):format(SPIN[(S.tick % #SPIN) + 1], job.id, job.stage, elapsed(job.started)))
    add("")
  elseif not S.bruno_job and S.openapi_path then
    addw("**OpenAPI:** `" .. S.openapi_path .. "`")
    if S.bruno_path then
      addw("**Bruno collection:** `" .. vim.fs.dirname(S.bruno_path) .. "`")
      addw("**Folder:** `" .. vim.fs.basename(S.bruno_path) .. "`")
    end
    add("")
  end
  if ctx.edited then
    local count = vim.tbl_count(ctx.edited)
    addw(("**Agent edited %d file%s.** `%s` reviews changes since %s."):format(
      count, count == 1 and "" or "s", config.options.keys.review_local, S.original_head:sub(1, 8)))
    add("")
  end

  local t = S.tour
  if S.job then
    local spin = SPIN[(S.tick % #SPIN) + 1]
    add(("%s **Composing the tour** with %s · %ds"):format(spin, choice_label(S.choice), elapsed(S.job.started)))
    add("")
    add(ctx.codebase and "Reading the repository…" or "The diff is ready to browse while this runs.")
    for _, p in ipairs(S.job.progress) do
      add("  ↳ " .. p)
    end
    add("")
  elseif S.error then
    add("> [!WARNING]")
    addw(S.error, "> ")
    add(("> Press `%s` to retry, possibly with another model."):format(config.options.keys.regenerate))
    add("")
  end
  if not t and not S.job and not S.error and not S.choice then
    add("Loading tour… Waiting for model selection.")
  end
  if S.stale then
    add("> [!NOTE]")
    addw(
      ("This tour was written for %s; the PR has changed since. Press `%s` for a fresh one."):format(
        S.stale:sub(1, 8),
        config.options.keys.regenerate
      ),
      "> "
    )
    add("")
  end

  if S.job and not S.job.incremental then
    t = nil
  end
  local overview_ready = t and not S.job and not S.refresh_pending
  if overview_ready and type(t.gist) == "string" and t.gist ~= "" then
    -- The simplest explanation of the whole PR, before any detail.
    add("## In short")
    addw(t.gist)
    add("")
  end

  -- Notes on one file: what it's for, what changed, its terms. `before` is called just
  -- before "What changed" so a step can put why it changed there.
  local function file_notes(path, before)
    local f = t and t.files[path]
    if f and f.purpose then
      addw("**The file:** " .. f.purpose)
    end
    if before then
      before()
    end
    if f and f.summary and f.summary ~= "" then
      addw((ctx.codebase and "**How it works:** " or "**What changed:** ") .. f.summary)
    end
    if f and type(f.terms) == "table" and #f.terms > 0 then
      add("**Terms:**")
      for _, term in ipairs(f.terms) do
        if type(term) == "table" and term.term then
          addw(("- `%s`: %s"):format(term.term, term.meaning or ""), "  ")
        end
      end
    end
    if S.explaining[path] then
      add(("%s explaining… %ds"):format(SPIN[(S.tick % #SPIN) + 1], elapsed(S.explaining[path])))
    elseif not (f and f.summary) then
      add(("No notes for this file yet. `%s` explains it."):format(config.options.keys.explain_file))
    end
  end

  -- A file you opened yourself, away from the current step.
  local function file_section()
    local cur = S.cur_file
    if not cur or updating(cur) then
      return
    end
    local f = t and t.files[cur]
    add("## This file")
    add(("`%s`%s"):format(cur, f and f.role and (" · " .. f.role) or ""))
    file_notes(cur)
    add("")
  end

  local s = t and t.steps[S.step]
  if s and updating(s.file) then
    s = nil
    add("Updating this step…")
    add("")
  end
  S.step_row = s and (#L + 1) or nil
  if s then
    -- The step and its file in one place: where the code is called from, what it is,
    -- what the file is for, why it matters, what changed, and the terms to know.
    local f = t.files[s.file]
    add(("## Step %d of %d · %s"):format(S.step, #t.steps, s.title))
    local range = s.end_line and s.end_line > s.line and ("%d–%d"):format(s.line, s.end_line) or tostring(s.line)
    add(("`%s:%s`%s%s"):format(s.file, range, s.side == "old" and " (before the change)" or "",
      f and f.role and (" · " .. f.role) or ""))
    caller_lines[#L] = s
    for _, point in ipairs(s.highlights or {}) do
      add(("◆ L%d  %s"):format(point.line, point.label))
      caller_lines[#L] = { file = s.file, line = point.line, side = s.side }
    end
    if s.callers then
      add("")
      for _, l in ipairs(s.callers) do
        local label, target = require("pr_tour.links").caller(l, s)
        add("    " .. label) -- an indented code block
        caller_lines[#L] = target or false -- older diagrams may have only names
      end
    elseif S.flowing[S.step] then
      add(("%s finding what calls this… %ds"):format(SPIN[(S.tick % #SPIN) + 1], elapsed(S.flowing[S.step])))
    end
    add("")
    if s.explanation then
      addw("**What it is:** " .. s.explanation)
    end
    file_notes(s.file, function()
      if s.why then
        addw((ctx.codebase and "**Why it matters:** " or "**Why it changed:** ") .. s.why)
      end
      if type(s.check) == "string" and s.check ~= "" then
        addw("**Check:** " .. s.check)
      end
    end)
    add("")
  end
  if S.cur_file and not (s and S.cur_file == s.file) then
    file_section()
  end

  -- Descriptions and caller notes above the list can change height.
  -- Anchor the list to the step under the cursor, including on later redraws.
  local saved, selected
  if not S.jump_to_description and vim.api.nvim_get_current_win() == S.win then
    selected = S.step_lines[vim.fn.line(".")]
  end
  if t then
    add("## All steps")
    for i, st in ipairs(t.steps) do
      local mark = (i == S.step) and "▶" or (S.visited[i] and "✓" or " ")
      if updating(st.file) then
        add(("%s %d. Updating…"):format(mark, i))
      else
        add(("%s %d. %s"):format(mark, i, st.title))
        step_lines[#L] = i
        if i == selected then
          saved = vim.fn.winsaveview()
          saved.topline = math.max(1, saved.topline + #L - saved.lnum)
          saved.lnum = #L
          -- The step marker can change from a space to a multibyte glyph.
          saved.col = math.max(0, vim.fn.byteidx(L[#L], vim.fn.charcol(".") - 1))
        end
      end
    end
    add("")
  end
  if overview_ready then
    add(ctx.codebase and "## How it fits together" or "## What this change does")
    addw(t.summary)
    if #t.review_hints > 0 then
      add("")
      add("**Worth checking:**")
      for _, h in ipairs(t.review_hints) do
        addw("- " .. h, "  ")
      end
    end
    add("")
  end

  vim.bo[S.buf].modifiable = true
  set_changed_lines(S.buf, L)
  vim.bo[S.buf].modifiable = false
  S.step_lines = step_lines
  S.caller_lines = caller_lines
  vim.api.nvim_buf_clear_namespace(S.buf, link_ns, 0, -1)
  for row, target in pairs(caller_lines) do
    if target then
      vim.api.nvim_buf_set_extmark(S.buf, link_ns, row - 1, L[row]:find("%S") - 1, {
        end_col = #L[row], hl_group = "Underlined",
      })
    end
  end
  if saved then
    vim.fn.winrestview(saved)
  elseif S.jump_to_description and S.step_row and valid_win(S.win) then
    S.jump_to_description = nil
    vim.api.nvim_win_call(S.win, function()
      vim.wo.scrolloff = 0
      vim.api.nvim_win_set_cursor(S.win, { S.step_row, 0 })
      vim.fn.winrestview({ topline = S.step_row })
    end)
  end
  render_chat()
  label_panes()
end

M._render = render

-- Only animate work that has a visible status. The underlying jobs keep
-- running and show_bottom resumes their indicators when the pane returns.
local function tour_busy()
  return pane_visible(S.win) and (S.job or (S.bruno_job and not S.bruno_job.notified)
    or next(S.explaining) or next(S.flowing))
end

local function chat_busy()
  return (S.cc_started or S.asking) and pane_visible(S.chat_win)
end

local function ensure_ticker()
  if S.timer or not (tour_busy() or chat_busy()) then
    return
  end
  local session = S
  local pending = false
  S.timer = vim.uv.new_timer()
  S.timer:start(
    0,
    120,
    function()
      if pending then
        return
      end
      pending = true
      vim.schedule(function()
        pending = false
        if S ~= session then
          return
        end
        if tour_busy() then
          S.tick = S.tick + 1
          render()
        elseif chat_busy() then
          S.tick = S.tick + 1
          if S.cc then
            label_chat()
          else
            render_chat()
          end
        else
          S.timer:stop()
          S.timer:close()
          S.timer = nil
        end
      end)
    end
  )
end

------------------------------------------------------------------------------
-- Navigation
------------------------------------------------------------------------------

local function clear_highlight()
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) then
      vim.api.nvim_buf_clear_namespace(b, ns, 0, -1)
    end
  end
end

local function files_visible(layout)
  return layout.b and layout.b:is_file_open() and (is_single(layout) or layout.a:is_file_open())
end

-- Diffview can retain the current entry after :close, :only or a buffer jump.
-- Give it a normal split when only the dock or an unrelated window survived.
local function restore_editor()
  if S.ctx.codebase then
    if not valid_win(S.editor) then
      vim.cmd("topleft new")
      S.editor = vim.api.nvim_get_current_win()
    end
    return
  end
  local v = view()
  local layout = v and v.cur_layout
  if not (layout and v.cur_entry) or layout:is_valid() then return end
  restore_zoom()
  if valid_win(layout.b.id) or (layout.a and valid_win(layout.a.id)) then
    v:ensure_layout()
  else
    vim.cmd("topleft new")
    layout:recover(vim.api.nvim_get_current_win())
  end
  return true
end

-- Wait for the requested file, or any first file when opening a review.
local function when_file_shown(path, fn, tries, on_timeout)
  if S and S.ctx.codebase then return fn() end
  tries = tries or 60
  local v = view()
  if not v then
    return
  end
  local session = S
  local e = v.cur_entry
  local layout = v.cur_layout
  if e and (not path or e.path == path) and layout and layout:is_files_loaded()
    and files_visible(layout)
  then
    return fn(e, v.cur_layout)
  end
  if tries <= 0 then
    if on_timeout then
      return on_timeout()
    end
    return notify("timed out opening " .. (path or "diff"), vim.log.levels.WARN)
  end
  local session = S
  vim.defer_fn(function()
    if S == session then
      when_file_shown(path, fn, tries - 1, on_timeout)
    end
  end, 50)
end

local function show_before(layout, entry)
  -- Single-pane mode: put the original file in the pane instead of the changed one.
  local win = layout.b and layout.b.id
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return
  end
  local name = "pr-tour://before/" .. (entry.oldpath or entry.path)
  local buf = vim.fn.bufnr(name)
  if buf == -1 then
    buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(buf, name)
    local lines = git.show_base(S.ctx, entry.oldpath or entry.path) or { "(file did not exist before this change)" }
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.bo[buf].bufhidden = "wipe"
    local ft = vim.filetype.match({ filename = entry.path }) or ""
    vim.bo[buf].filetype = ft
    map_buffer(buf)
  end
  local line = vim.api.nvim_win_get_cursor(win)[1]
  vim.api.nvim_win_set_buf(win, buf)
  pcall(vim.api.nvim_win_set_cursor, win, { math.min(line, vim.api.nvim_buf_line_count(buf)), 0 })
  S.showing_before = true
  label_panes()
end

local function show_after(layout)
  local win = layout.b and layout.b.id
  local file = layout.b and layout.b.file
  if not (win and file and file.bufnr and vim.api.nvim_buf_is_valid(file.bufnr)) then
    return
  end
  local line = vim.api.nvim_win_get_cursor(win)[1]
  vim.api.nvim_win_set_buf(win, file.bufnr)
  pcall(vim.api.nvim_win_set_cursor, win, { math.min(line, vim.api.nvim_buf_line_count(file.bufnr)), 0 })
  S.showing_before = false
  label_panes()
end

-- Rebinding alone leaves the old vertical offset intact. As in Diffview's
-- sync_scroll, trigger a real scroll so Neovim accounts for diff filler rows.
local function align_diff(layout, anchor)
  if not (layout.a and layout.b and layout.a:is_file_open() and layout.b:is_file_open()) then
    return
  end
  for _, w in ipairs({ layout.a, layout.b }) do
    vim.api.nvim_win_call(w.id, function()
      if not vim.wo.diff then
        vim.cmd("diffthis")
      end
      vim.wo.wrap = false
      vim.wo.scrollbind = true
      vim.wo.cursorbind = true
    end)
  end
  local win = anchor == layout.a.id and layout.a.id or layout.b.id
  vim.api.nvim_win_call(win, function()
    local saved = vim.fn.winsaveview()
    local keys = saved.topline > 1 and "<C-Y><C-E>" or "<C-E><C-Y>"
    vim.cmd("normal! " .. vim.keycode(keys))
    vim.fn.winrestview(saved)
  end)
end

local function apply_plain()
  local v = view()
  if not (S and v and v.cur_layout) then
    return
  end
  if S.plain then
    for _, w in ipairs({ v.cur_layout.a, v.cur_layout.b }) do
      if valid_win(w.id) then
        vim.api.nvim_win_call(w.id, function()
          vim.cmd("diffoff")
          vim.wo.foldenable = false
          vim.wo.scrollbind = false
          vim.wo.cursorbind = false
        end)
      end
    end
  else
    align_diff(v.cur_layout, vim.api.nvim_get_current_win())
  end
  style_diff(v)
  label_panes()
end

local function mark_step(buf, win, i, s, first)
  local last = math.min(s.end_line or first, vim.api.nvim_buf_line_count(buf))
  local labels = {}
  for _, point in ipairs(s.highlights or {}) do
    labels[point.line] = point.label
  end
  clear_highlight()
  if vim.wo[win].signcolumn == "no" then
    vim.wo[win].signcolumn = "yes:1"
  end
  for line = first, last do
    local sign, text = "│", {}
    if line == first then
      sign = first == last and "●" or "╭"
      local range = first == last and ("L%d"):format(first) or ("L%d–%d"):format(first, last)
      table.insert(text, { (" Step %d · %s · %s "):format(i, range, s.title), "PrTourStepMark" })
    elseif line == last then
      sign = "╰"
    end
    if labels[line] then
      if sign == "│" then sign = "◆" end
      table.insert(text, { " ◆ " .. labels[line] .. " ", "PrTourHighlight" })
    end
    if line == last and last > first then
      table.insert(text, { (" End step %d "):format(i), "PrTourStepMark" })
    end
    vim.api.nvim_buf_set_extmark(buf, ns, line - 1, 0, {
      sign_text = sign,
      sign_hl_group = labels[line] and "PrTourHighlight" or "PrTourStepSign",
      number_hl_group = "PrTourStepSign",
      priority = 20,
      virt_text = #text > 0 and text or nil,
      virt_text_pos = "eol",
    })
  end
end

local function clear_preview()
  local preview = S.preview
  S.preview = nil
  if not preview then return end
  if valid_win(preview.float) then
    vim.api.nvim_win_close(preview.float, true)
  elseif preview.match and valid_win(preview.win) then
    pcall(vim.fn.matchdelete, preview.match, preview.win)
  end
end

-- Keep the tour accessible when the caller isn't part of the diff.
local function open_unchanged(path)
  local source, err = git.caller_source(S.ctx, path, config.options.max_file_bytes)
  if not source then
    return notify(err, vim.log.levels.WARN)
  end
  local buf
  if type(source) == "string" then
    buf = vim.fn.bufadd(source)
    vim.fn.bufload(buf)
  else
    buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "wipe"
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, source)
    vim.bo[buf].modifiable = false
    vim.bo[buf].filetype = vim.filetype.match({ filename = path }) or ""
  end
  local top = vim.api.nvim_win_get_position(S.win)[1]
  local width = math.max(1, math.min(120, vim.o.columns - 4))
  local win = vim.api.nvim_open_win(buf, false, {
    relative = "editor", style = "minimal", border = "rounded", focusable = false,
    row = 0, col = math.floor((vim.o.columns - width - 2) / 2),
    width = width, height = math.max(1, top - 2), title = " " .. path .. " ",
  })
  vim.wo[win].number = true
  vim.wo[win].wrap = false
  return win
end

-- A newer link or step supersedes pending Diffview callbacks.
local function goto_location(s, i, tries, retries, preview, keep_focus)
  local function show_line(win)
    local buf = vim.api.nvim_win_get_buf(win)
    local first = math.min(s.line or 1, vim.api.nvim_buf_line_count(buf))
    if i then
      mark_step(buf, win, i, s, first)
    end
    if not preview and not keep_focus then
      vim.api.nvim_set_current_win(win)
    end
    vim.api.nvim_win_call(win, function()
      vim.api.nvim_win_set_cursor(win, { first, 0 })
      vim.cmd("normal! zvzz")
      if preview then
        preview.win = win
        preview.match = vim.fn.matchaddpos("Visual", { first })
      end
    end)
  end
  if vim.api.nvim_get_current_tabpage() ~= S.tab then return end
  local recovering = restore_editor()
  if S.ctx.codebase then
    local file, err = git.caller_source(S.ctx, s.file, config.options.max_file_bytes)
    if not file then return notify(err, vim.log.levels.WARN) end
    local buf = vim.fn.bufadd(file)
    vim.fn.bufload(buf)
    vim.bo[buf].buflisted = true
    vim.api.nvim_win_set_buf(S.editor, buf)
    S.cur_file, S.focus_target = s.file, nil
    M._map_buffer(buf)
    show_line(S.editor)
    return render()
  end
  local v = view()
  if not v then
    return
  end
  local session, step = S, S.step
  local function active()
    return S == session and S.step == step and S.preview == preview
      and vim.api.nvim_get_current_tabpage() == S.tab
  end
  -- Wait for Diffview's initial selection, which would override the jump.
  if
    v.files:len() == 0 or not (v.cur_entry and v.cur_layout and v.cur_layout:is_files_loaded())
  then
    if tries >= 200 then
      return notify("diffview didn't finish loading the changed files", vim.log.levels.WARN)
    end
    return vim.defer_fn(function()
      if active() then
        goto_location(s, i, tries + 1, retries, preview, keep_focus)
      end
    end, 50)
  end
  local file
  for _, f in v.files:iter() do
    if f.path == s.file or f.oldpath == s.file then
      file = f
      break
    end
  end
  if not file then
    if i then
      return notify(
        ("step %d points at %s, which isn't part of this diff"):format(i, s.file),
        vim.log.levels.WARN
      )
    end
    local win = open_unchanged(s.file)
    if win then
      preview.float = win
      show_line(win)
    end
    return
  end
  if v.cur_entry ~= file or (not recovering and not files_visible(v.cur_layout)) then
    v:set_file(file, false, true)
  end
  when_file_shown(
    file.path,
    function(entry, layout)
      if not active() then
        return
      end
      if is_single(layout) then
        if s.side == "old" then
          show_before(layout, entry)
        elseif S.showing_before then
          show_after(layout)
        end
      end
      label_panes()
      local win = (s.side == "old" and layout.a or layout.b).id
      S.plain = false
      show_line(win)
      align_diff(layout, win)
    end,
    nil,
    function()
      -- A background Diffview refresh can drop a file while it's loading.
      if active() then
        if retries < 3 then
          return goto_location(s, i, 0, retries + 1, preview, keep_focus)
        end
        notify("diffview couldn't open " .. s.file, vim.log.levels.WARN)
      end
    end
  )
end

---@param i integer
---@param keep_focus? boolean Keep the review pane active when selecting from All steps.
function M.goto_step(i, keep_focus)
  if not (S and S.tour) then
    return
  end
  local steps = S.tour.steps
  if i < 1 or i > #steps then
    return
  end
  if updating(steps[i].file) then
    return notify("This step is updating…")
  end
  clear_preview()
  S.jump_to_description = not keep_focus
  S.step = i
  S.visited[i] = true
  render()
  local s = steps[i]
  if S.ctx.skipped[s.file] then
    return notify("Skipped large file: " .. s.file)
  end
  M.explain_callers(i)
  goto_location(s, i, 0, 0, nil, keep_focus)
end

local function follow_tour_link()
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local i, target = S.step_lines[row], S.caller_lines[row]
  if target == false then
    return notify(
      "No location saved for this caller. Regenerate the tour with "
        .. config.options.keys.regenerate
    )
  end
  if not i and not target then
    return
  end
  if i then
    if S.zoom then restore_zoom() end
    return M.goto_step(i, true)
  end
  if S.zoom and S.zoom.win == S.win then restore_zoom() end
  if S.ctx.skipped[target.file] then
    return notify("Skipped large file: " .. target.file)
  end
  clear_preview()
  S.preview = {}
  goto_location(target, nil, 0, 0, S.preview)
end

function M.next_step()
  if S and S.tour then
    M.goto_step(math.min(S.step + 1, #S.tour.steps))
  end
end

function M.prev_step()
  if S and S.tour then
    M.goto_step(math.max(S.step - 1, 1))
  end
end

function M.toggle_layout()
  local v = view()
  if not v or not v.cur_entry then
    return
  end
  restore_zoom()
  local Diff1 = require("diffview.scene.layouts.diff_1").Diff1
  local Diff2Hor = require("diffview.scene.layouts.diff_2_hor").Diff2Hor
  local target = is_single(v.cur_layout) and Diff2Hor or Diff1
  for _, f in v.files:iter() do
    if f.kind ~= "conflicting" then
      f:convert_layout(target)
    end
  end
  S.showing_before = false
  v:set_file(v.cur_entry, false)
  local path = v.cur_entry.path
  when_file_shown(path, function(_, layout)
    label_panes()
    if layout.b and vim.api.nvim_win_is_valid(layout.b.id) then
      vim.api.nvim_set_current_win(layout.b.id)
    end
  end)
end

function M.toggle_side()
  local v = view()
  if not v or not v.cur_entry then
    return
  end
  local layout = v.cur_layout
  if not layout:is_valid() then return M.reset_panes() end
  if is_single(layout) then
    if S.showing_before then
      show_after(layout)
    else
      show_before(layout, v.cur_entry)
    end
  else
    local cur = vim.api.nvim_get_current_win()
    local target = (cur == layout.b.id) and layout.a.id or layout.b.id
    vim.api.nvim_set_current_win(target)
  end
end

function M.toggle_diff()
  if not S then
    return
  end
  S.plain = not S.plain
  apply_plain()
end

restore_zoom = function()
  local z = S.zoom
  if not z then
    return
  end
  S.zoom = nil
  floats.refresh(S)
  ensure_ticker()
  if z.float_width or (not z.width and not z.restore) then return render() end
  if z.width then
    if valid_win(z.win) and valid_win(z.peer) then
      vim.api.nvim_win_set_width(z.win, z.width)
    end
  else
    pcall(vim.cmd, z.restore)
    for w, fix in pairs(z.fix) do
      if valid_win(w) then
        vim.wo[w].winfixwidth = fix[1]
        vim.wo[w].winfixheight = fix[2]
      end
    end
    pcall(vim.cmd, z.restore)
  end
  if z.width and z.win == S.win then
    return render()
  end
  label_panes()
end

local function docked_diff_zoom()
  local z = S.zoom
  if not S.floating and z and valid_win(z.win) and z.win ~= S.win and z.win ~= S.chat_win then
    return z
  end
end

local function hidden_by_zoom(win)
  local z = docked_diff_zoom()
  return z and z.panel_height and valid_win(win) and vim.api.nvim_win_get_height(win) < z.panel_height
end

---Expand the current pane within its row, leaving the other row and explorer alone.
function M.toggle_width()
  if not S then
    return
  end
  local cur = vim.api.nvim_get_current_win()
  local restore = S.zoom and S.zoom.width and S.zoom.win == cur
  restore_zoom()
  if restore then
    return
  end
  local v = view()
  local layout = v and v.cur_layout
  local left, right = S.chat_win, S.win
  if cur ~= left and cur ~= right then
    left = layout and layout.a and layout.a.id
    right = layout and layout.b and layout.b.id
  end
  if not (valid_win(left) and valid_win(right) and (cur == left or cur == right)) then
    return
  end
  local peer = cur == left and right or left
  local width = vim.api.nvim_win_get_width(cur)
  local peer_width = vim.api.nvim_win_get_width(peer)
  S.zoom = { win = cur, peer = peer, width = width, peer_width = peer_width }
  if S.floating and (cur == S.win or cur == S.chat_win) then
    S.zoom.float_width = true
    floats.refresh(S)
    return render()
  end
  vim.api.nvim_win_set_width(cur, width + peer_width - math.max(1, vim.o.winminwidth))
  if cur == S.win then
    return render()
  end
  label_panes()
end

---Fullscreen the current pane or restore the original split sizes.
function M.toggle_zoom()
  if not S then
    return
  end
  local fullscreen = S.zoom and not S.zoom.width
  restore_zoom()
  local cur = vim.api.nvim_get_current_win()
  if fullscreen then return end
  if S.floating and (cur == S.win or cur == S.chat_win) then
    S.zoom = { win = cur }
    floats.refresh(S)
    return render()
  end
  if vim.api.nvim_win_get_config(cur).relative ~= "" then
    return
  end
  local fix = {}
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_config(w).relative == "" then
      fix[w] = { vim.wo[w].winfixwidth, vim.wo[w].winfixheight }
      vim.wo[w].winfixwidth = false
      vim.wo[w].winfixheight = false
    end
  end
  local panel = S.win or S.chat_win
  S.zoom = {
    win = cur,
    restore = vim.fn.winrestcmd(),
    fix = fix,
    panel_height = valid_win(panel) and vim.api.nvim_win_get_height(panel) or nil,
  }
  floats.refresh(S)
  vim.cmd("wincmd |")
  vim.cmd("wincmd _")
  label_panes()
end

local run_explorer_mapping

local function raw(lhs)
  lhs = lhs:gsub("<[lL]eader>", function()
    return vim.g.mapleader or "\\"
  end)
  return vim.api.nvim_replace_termcodes(lhs, true, true, true)
end

---Diffview maps <leader>e in its buffers to "focus the file panel". Run the user's own
---global mapping for the key instead (LazyVim: the snacks / neo-tree explorer).
local EXPLORER_FT = { snacks_picker_list = true, ["neo-tree"] = true, NvimTree = true, oil = true }

local function explorer_visible()
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if EXPLORER_FT[vim.bo[vim.api.nvim_win_get_buf(w)].filetype] then
      return true
    end
  end
  return false
end

-- Closed directly rather than through the mapping, which may run asynchronously.
local function close_explorer()
  local ok, snacks = pcall(require, "snacks")
  if ok and snacks.picker and snacks.picker.get then
    for _, p in ipairs(snacks.picker.get({ source = "explorer" }) or {}) do
      pcall(function()
        p:close()
      end)
    end
  end
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_is_valid(w) and EXPLORER_FT[vim.bo[vim.api.nvim_win_get_buf(w)].filetype] then
      pcall(vim.api.nvim_win_close, w, true)
    end
  end
end

---Select the file under review in the explorer. Diff buffers have diffview:// names,
---so the explorer can't follow them by itself.
local function reveal_in_explorer()
  if not (S and S.cur_file and explorer_visible()) then
    return
  end
  local file = S.ctx.root .. "/" .. S.cur_file
  if vim.fn.filereadable(file) == 0 then
    return -- not in this checkout (e.g. added by a PR that isn't checked out)
  end
  local snacks = package.loaded.snacks
  if snacks and snacks.picker and snacks.picker.get and #(snacks.picker.get({ source = "explorer" }) or {}) > 0 then
    pcall(snacks.explorer.reveal, { file = file })
    return
  end
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "neo-tree" then
      local cur = vim.api.nvim_get_current_win()
      pcall(vim.cmd, "Neotree reveal_file=" .. vim.fn.fnameescape(file))
      if vim.api.nvim_win_is_valid(cur) then
        vim.api.nvim_set_current_win(cur)
      end
      return
    end
  end
end
M._reveal_in_explorer = reveal_in_explorer

---Your normal explorer, full height on the far left.
function M.toggle_explorer()
  if explorer_visible() then
    close_explorer()
  else
    run_explorer_mapping()
  end
  -- The mapping may open the explorer asynchronously.
  vim.defer_fn(function()
    align_panes()
    reveal_in_explorer()
  end, 100)
end

local function explorer_mapping()
  local want = raw(config.options.keys.explorer or "<leader>e")
  for _, m in ipairs(vim.api.nvim_get_keymap("n")) do
    if raw(m.lhs) == want then
      return m
    end
  end
end

---Once diffview has shown its first file, open the explorer on the far left.
local function explorer_on_start(tries)
  tries = tries or 0
  local session = S
  local v = view()
  if not (S and v) or tries > 200 or not config.options.explorer_on_start then
    return
  end
  if not (explorer_mapping() or package.loaded.snacks) then
    return
  end
  if v.files:len() == 0 or not (v.cur_layout and v.cur_layout:is_files_loaded()) then
    return vim.defer_fn(function()
      if S == session then
        explorer_on_start(tries + 1)
      end
    end, 50)
  end
  if explorer_visible() or valid_win(S.overview) then
    return
  end
  M.toggle_explorer()
  -- The explorer takes focus; give it back to the diff.
  vim.defer_fn(function()
    if S ~= session then
      return
    end
    align_panes()
    local cv = view()
    local w = cv and cv.cur_layout and cv.cur_layout.b and cv.cur_layout.b.id
    if w and vim.api.nvim_win_is_valid(w) and not valid_win(S.overview) then
      vim.api.nvim_set_current_win(w)
    end
  end, 150)
end
M._explorer_on_start = explorer_on_start

run_explorer_mapping = function()
  local m = explorer_mapping()
  if m then
    if m.callback then
      return m.callback()
    end
    return vim.api.nvim_feedkeys(raw(m.rhs or ""), m.noremap == 1 and "n" or "m", false)
  end
  local ok, snacks = pcall(require, "snacks")
  if ok and snacks.explorer then
    return snacks.explorer()
  end
  notify("no file explorer mapping found", vim.log.levels.WARN)
end

-- Diffview normally ignores untracked files when comparing against a commit.
-- Limit its untracked list to files created by this chat, without staging them.
local function include_new_files(dv, ctx)
  local async = require("diffview.async")
  local adapter = dv.adapter
  adapter.show_untracked = function()
    return ctx.edited ~= nil
  end
  adapter.untracked_files = async.wrap(function(self, left, right, opts, cb)
    local args = { "git", "ls-files", "--others", "--exclude-standard", "-z", "--" }
    for path in pairs(ctx.edited or {}) do
      if not ctx.skipped[path] then
        table.insert(args, ":(literal)" .. path)
      end
    end
    if args[#args] == "--" then
      return cb(nil, {})
    end
    vim.system(args, { cwd = ctx.root }, vim.schedule_wrap(function(result)
      if result.code ~= 0 then
        return cb({ result.stderr })
      end
      local FileEntry = require("diffview.scene.file_entry").FileEntry
      local files = {}
      for path in result.stdout:gmatch("[^%z]+") do
        table.insert(files, FileEntry.with_layout(opts.default_layout, {
          adapter = self, path = path, status = "?", kind = "working", revs = { a = left, b = right },
        }))
      end
      cb(nil, files)
    end))
  end)
end

---Compare the review checkout with the PR as it was when the tour opened.
function M.review_local()
  if not S or not S.ctx.worktree then
    return notify("Local review needs a checked-out PR.", vim.log.levels.WARN)
  end
  local args = { S.original_head, "--" }
  for _, file in ipairs(vim.tbl_keys(S.touched)) do
    table.insert(args, S.ctx.root .. "/" .. file)
  end
  local dv = lib().diffview_open(args)
  if dv then
    git.exclude_large(S.ctx, dv.path_args)
    if S.ctx.edited then
      include_new_files(dv, S.ctx)
    end
    dv:open()
    style_diff(dv)
  end
end

function M.toggle_files()
  local v = view()
  if not v then
    return
  end
  local cur = vim.api.nvim_get_current_win()
  if v.panel:is_open() then
    v.panel:close()
  else
    v.panel:open()
    pcall(M._map_buffer, v.panel.bufid)
  end
  if vim.api.nvim_win_is_valid(cur) then
    vim.api.nvim_set_current_win(cur)
  end
  label_panes()
end

-- The file, side and line range a link or reference should point at: the selection or
-- cursor in a diff pane, or the current step when in the sidebar.
local function link_target(visual)
  local t = cursor_target()
  local first, last
  if visual then
    first, last = vim.fn.line("v"), vim.fn.line(".")
    if first > last then
      first, last = last, first
    end
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
  end
  if t and t.line then
    return {
      path = t.side == "old" and (t.oldpath or t.path) or t.path,
      side = t.side,
      first = first or t.line,
      last = last,
    }
  end
  local s = S.tour and S.tour.steps[S.step]
  if s then
    return { path = s.file, side = s.side, first = s.line, last = s.end_line }
  end
end

---Add a reference to the line or selection under the cursor to the chat prompt, and
---the code itself as context. The cursor stays where it is, to collect several.
function M.ref_to_chat(visual)
  if not S then
    return
  end
  local here = cursor_target()
  if not (here and here.line) then
    return notify("put the cursor on a line in a diff pane first", vim.log.levels.WARN)
  end
  local buf = vim.api.nvim_get_current_buf()
  local t = link_target(visual)
  local ref = require("pr_tour.links").ref(t)
  local code = table.concat(vim.api.nvim_buf_get_lines(buf, t.first - 1, t.last or t.first, false), "\n")
  local ft = vim.bo[buf].filetype
  local cur = vim.api.nvim_get_current_win()
  with_choice(function()
    if not valid_win(S.chat_win) or hidden_by_zoom(S.chat_win) then
      show_bottom(false, true)
    end
    local chat = cc.available(S.choice) and not S.cc_failed and ensure_cc() or nil
    if chat then
      cc.append(chat, "`" .. ref .. "`")
      cc.add_code(chat, ref, code, ft)
    else
      local row = chat_mark_row(S.chat_buf)
      local last = vim.api.nvim_buf_line_count(S.chat_buf)
      local line = (row and last - 1 > row) and vim.api.nvim_buf_get_lines(S.chat_buf, last - 1, last, false)[1] or ""
      local new = line:match("%S") and (line:gsub("%s+$", "") .. " `" .. ref .. "`") or ("`" .. ref .. "`")
      if row and last - 1 > row then
        vim.api.nvim_buf_set_lines(S.chat_buf, last - 1, last, false, { new })
      else
        vim.api.nvim_buf_set_lines(S.chat_buf, last, last, false, { new })
      end
      S.ref_code = S.ref_code or {}
      table.insert(S.ref_code, { ref = ref, code = code })
    end
    vim.schedule(function()
      if valid_win(cur) then
        vim.api.nvim_set_current_win(cur)
      end
    end)
    notify("added " .. ref .. " to the chat")
  end)
end

local function copy(text, what)
  pcall(vim.fn.setreg, "+", text)
  vim.fn.setreg('"', text)
  notify(("copied %s: %s"):format(what, text))
end

function M.copy_link(visual)
  if not S then
    return
  end
  local t = link_target(visual)
  if not t then
    return notify("put the cursor on a line in the diff first", vim.log.levels.WARN)
  end
  local ok, url = pcall(function()
    return vim.trim(vim.system({ "git", "remote", "get-url", "origin" }, { cwd = S.ctx.root, text = true }):wait().stdout)
  end)
  local remote = ok and require("pr_tour.links").parse_remote(url)
  if not remote then
    return notify("no usable `origin` remote for a web link; use " .. config.options.keys.copy_ref, vim.log.levels.WARN)
  end
  copy(require("pr_tour.links").web(S.ctx, remote, t), "link")
end

function M.copy_ref(visual)
  if not S then
    return
  end
  local t = link_target(visual)
  if not t then
    return notify("put the cursor on a line in the diff first", vim.log.levels.WARN)
  end
  copy(require("pr_tour.links").ref(t), "reference")
end

---Browse past reviews without resolving a PR, changing the active diff or calling a model.
function M.history()
  local ok, entries = pcall(tour_mod.history, S and S.ctx.root or vim.fn.getcwd())
  if not ok then
    return notify(tostring(entries), vim.log.levels.ERROR)
  end
  if #entries == 0 then
    return notify("No saved tours in this repository.")
  end
  vim.ui.select(entries, {
    prompt = "Saved tours",
    format_item = function(entry) return entry.label end,
  }, function(entry)
    if not entry then
      return
    end
    local t = entry.tour
    local lines = { "# Saved tour · " .. entry.title, "" }
    local function paragraph(text)
      if type(text) == "string" and text ~= "" then
        vim.list_extend(lines, vim.split(text, "\n", { plain = true }))
        table.insert(lines, "")
      end
    end
    paragraph(t.gist)
    paragraph(t.summary)
    for _, hint in ipairs(t.review_hints) do
      paragraph(hint)
    end
    for i, step in ipairs(t.steps) do
      paragraph(("## %d. %s"):format(i, step.title))
      paragraph(("`%s:%d` (%s)"):format(step.file, step.line, step.side))
      if step.callers then
        paragraph("    " .. table.concat(step.callers, "\n    "))
      end
      paragraph(step.explanation)
      paragraph(step.why)
      paragraph(step.check)
    end
    for _, path in ipairs(vim.fn.sort(vim.tbl_keys(t.files))) do
      local file = t.files[path]
      paragraph("## " .. path)
      paragraph(file.purpose)
      paragraph(file.summary)
      for _, term in ipairs(file.terms or {}) do
        if type(term) == "table" and term.term then
          paragraph(("- %s — %s"):format(term.term, term.meaning or ""))
        end
      end
    end
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(buf, "pr-tour://history/" .. buf)
    vim.bo[buf].bufhidden = "wipe"
    vim.bo[buf].filetype = "markdown"
    vim.bo[buf].modifiable = false
    vim.api.nvim_create_autocmd("BufWinEnter", {
      group = vim.api.nvim_create_augroup("pr_tour_history", { clear = false }),
      buffer = buf,
      callback = function()
        if vim.api.nvim_buf_line_count(buf) == 1 then
          vim.bo[buf].modifiable = true
          vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
          vim.bo[buf].modifiable = false
        end
      end,
    })
    vim.cmd.tabnew()
    vim.api.nvim_win_set_buf(0, buf)
    vim.wo.wrap = true
    vim.wo.linebreak = true
    vim.keymap.set("n", "q", function()
      vim.cmd.tabclose()
    end, { buffer = buf, desc = "pr-tour: close saved tour" })
  end)
end

local function overview_backdrop(win)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  local backdrop = vim.api.nvim_open_win(buf, false, {
    relative = "editor", row = 0, col = 0, width = vim.o.columns, height = vim.o.lines,
    style = "minimal", border = "none", focusable = false, zindex = 89, noautocmd = true,
  })
  vim.wo[backdrop].winblend = 0
  vim.wo[backdrop].winhighlight = "Normal:Normal,NormalNC:Normal,NormalFloat:Normal"
  vim.wo[backdrop].fillchars = "eob: "
  local resize = vim.api.nvim_create_autocmd("VimResized", {
    callback = function()
      if valid_win(backdrop) then
        vim.api.nvim_win_set_config(backdrop, { width = vim.o.columns, height = vim.o.lines })
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win), once = true,
    callback = function()
      vim.api.nvim_del_autocmd(resize)
      if valid_win(backdrop) then
        vim.api.nvim_win_close(backdrop, true)
      end
    end,
  })
end

---Read the general explanation without losing the current step.
function M.overview()
  if S and (S.job or S.refresh_pending) then
    return notify("The overview is updating…")
  end
  if not (S and S.tour) then
    return notify("The tour is not ready yet.")
  end
  if valid_win(S.overview) then
    return vim.api.nvim_set_current_win(S.overview)
  end
  local t = S.tour
  local width = math.max(1, math.min(80, vim.o.columns - 8))
  local lines = {}
  local function paragraph(text, highlight)
    if type(text) ~= "string" or vim.trim(text) == "" then
      return
    end
    if #lines > 0 then
      table.insert(lines, "")
    end
    vim.list_extend(lines, wrap((highlight and "**" .. text .. "**" or text), width - 4, "  "))
  end
  paragraph(S.ctx.title, true)
  paragraph(t.gist)
  if t.summary ~= t.gist then
    paragraph(t.summary)
  end
  if #t.review_hints > 0 then
    paragraph("Worth checking", true)
    for _, hint in ipairs(t.review_hints) do
      vim.list_extend(lines, wrap("- " .. hint, width - 4, "  "))
    end
  end
  local height = math.max(1, math.min(#lines, math.floor(vim.o.lines * 0.65)))
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].modifiable = false
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor", style = "minimal", border = "rounded", zindex = 90,
    row = math.floor((vim.o.lines - height - 2) / 2),
    col = math.floor((vim.o.columns - width - 2) / 2),
    width = width, height = height,
    title = S.ctx.codebase and " Codebase overview " or " Review overview ", title_pos = "center",
    footer = " Enter · continue   Esc · close ", footer_pos = "center",
  })
  S.overview = win
  overview_backdrop(win)
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].foldenable = false
  vim.wo[win].conceallevel = 2
  vim.wo[win].concealcursor = "n"
  for _, key in ipairs({ "<CR>", "<Esc>", "q" }) do
    vim.keymap.set("n", key, function()
      vim.api.nvim_win_close(win, true)
    end, { buffer = buf, desc = "pr-tour: close overview" })
  end
end

-- Wait for Diffview's first file before taking focus. Defer the explorer
-- until the overview closes so it can't dismiss the popup on startup.
local function start_steps()
  local session = S
  local function enter()
    if S ~= session or S.step ~= 0 then
      return
    end
    if S.diff_only then
      M.toggle_diff_only()
    end
    show_bottom(true, S.floating)
    M.goto_step(1)
    explorer_on_start()
  end
  if not config.options.overview_on_start then
    return enter()
  end
  local function open()
    if S ~= session or S.step ~= 0 then
      return
    end
    if vim.api.nvim_get_current_tabpage() ~= S.tab then
      vim.api.nvim_create_autocmd("TabEnter", {
        group = S.augroup, once = true, callback = vim.schedule_wrap(open),
      })
      return
    end
    M.overview()
    if valid_win(S.overview) then
      vim.api.nvim_create_autocmd("WinClosed", {
        group = S.augroup, pattern = tostring(S.overview), once = true,
        callback = vim.schedule_wrap(enter),
      })
    end
  end
  when_file_shown(nil, open, 60, open)
end

---Every action with its key and help text. Keymaps and the sidebar's key list both
---come from here, so they can't drift apart.
function M.actions()
  local actions = {
    { key = "next_step", fn = M.next_step, help = "next tour step" },
    { key = "prev_step", fn = M.prev_step, help = "previous tour step" },
    { lhs = "<CR>", sidebar_only = true, help = "jump to a caller or step (tour pane)" },
    { key = "toggle_diff", fn = M.toggle_diff, help = "plain view ↔ diff (read files normally)" },
    { key = "toggle_layout", fn = M.toggle_layout, help = "side by side ↔ single pane" },
    { key = "toggle_side", fn = M.toggle_side, help = "before ↔ after (single pane), or other side" },
    { key = "zoom", fn = M.toggle_zoom, help = "fullscreen this pane ↔ restore" },
    { key = "zoom_width", fn = M.toggle_width, help = "expand this pane across its row ↔ restore" },
    { key = "bruno", fn = function() M.bruno() end, help = "export OpenAPI for this ticket" },
    { key = "review_local", fn = M.review_local, help = "review local edits against the original PR" },
    { key = "toggle_files", fn = M.toggle_files, help = "hide ↔ show the changed-files list" },
    { key = "diff_only", fn = M.toggle_diff_only, help = "just the two diffs ↔ everything back" },
    { key = "explorer", fn = M.toggle_explorer, help = "hide ↔ show your file explorer" },
    { key = "copy_link", fn = M.copy_link, visual = true, help = "copy web link to the line, for PR comments" },
    { key = "copy_ref", fn = M.copy_ref, visual = true, help = "copy path:line, for T3" },
    { key = "ref_to_chat", fn = M.ref_to_chat, visual = true, help = "add path:line and its code to the chat" },
    {
      key = "ask",
      fn = function()
        M.ask()
      end,
      help = "ask about the code under the cursor (chat pane)",
    },
    { key = "explain_file", fn = M.explain_file, help = "explain the current file" },
    { key = "overview", fn = M.overview, help = "show the review overview" },
    { key = "toggle_tour", fn = M.toggle_tour, help = "hide ↔ show the review tour pane" },
    { key = "reset_panes", fn = M.reset_panes, help = "return to the current step and reset panes" },
    { key = "toggle_floating", fn = M.toggle_floating, help = "dock ↔ float the tour and chat" },
    { key = "toggle_chat", fn = M.toggle_chat, help = "hide ↔ show the chat pane" },
    { key = "toggle_lsp", fn = function() lsp.toggle() end, help = "language server on ↔ off (stops it to free memory)" },
    { key = "chat_older", fn = function() M.chat_exchange(-1) end, help = "chat: show the previous question and answer" },
    { key = "chat_newer", fn = function() M.chat_exchange(1) end, help = "chat: show the next question and answer" },
    { key = "regenerate", fn = M.regenerate, help = "compose a new tour (choose a model)" },
    { lhs = "<CR>", help = "send the question (chat pane; Ctrl-s in insert mode)" },
    { lhs = "?", help = "all of the chat's own keys (CodeCompanion chat pane)" },
    { lhs = "K / gd / gr", help = "hover, definition, references (starts the language server on first use)" },
    { lhs = "Ctrl-w h/j/k/l", help = "move between panes" },
    { lhs = "q", sidebar_only = true, help = "close the tour (tour pane)" },
  }
  if S and S.ctx.codebase then
    local diff_keys = { toggle_diff = true, toggle_layout = true, toggle_side = true, toggle_files = true, diff_only = true }
    return vim.tbl_filter(function(action) return not diff_keys[action.key] end, actions)
  end
  return actions
end

------------------------------------------------------------------------------
-- AI jobs (through the selected CLI)
------------------------------------------------------------------------------

with_choice = function(cb)
  if S.choice then
    return cb(S.choice)
  end
  picker.choose({ prompt = "Answer with" }, function(c, err)
    if err then return notify(err, vim.log.levels.ERROR) end
    if c and S then
      S.choice = c
      ensure_cc()
      cb(c)
    end
  end)
end

---Generate a separate collection using this review's model and checkout.
---@param override? string
function M.bruno(override)
  if not S then
    return notify("Open a review before exporting OpenAPI.", vim.log.levels.WARN)
  end
  if S.bruno_job then
    return notify("Already exporting requests for " .. S.bruno_job.id)
  end
  local session = S
  local bruno = require("pr_tour.bruno")
  local id = override and override:upper() or bruno.detect(S.ctx)
  if not id then
    return vim.ui.input({ prompt = "Linear ticket ID: " }, function(value)
      if S == session and value and value ~= "" then
        M.bruno(vim.trim(value))
      end
    end)
  end
  if not id:match("^[A-Z][A-Z0-9]*%-%d+$") then
    return notify("Expected a ticket ID such as DEMO-123.", vim.log.levels.WARN)
  end
  with_choice(function(choice)
    if S ~= session or S.bruno_job then
      return
    end
    local job = { id = id, stage = "Reading Linear", started = vim.uv.hrtime() }
    S.bruno_job = job
    local function active()
      return S == session and S.bruno_job == job
    end
    job.notified = bruno.progress(job, active)
    if not job.notified then
      ensure_ticker()
    end
    render()
    local function finish(err, dir)
      if not active() then return end
      S.bruno_job = nil
      render()
      if err or dir then bruno.result(job, err) end
    end
    local function generate(text)
      if not active() then return end
      if not text or not text:match("%S") then return finish("Ticket text was empty.") end
      job.stage = "Building requests"
      render()
      local ok, prompt = pcall(bruno.prompt, S.ctx, id, text)
      if not ok then return finish(prompt) end
      job.provider = providers.run(choice, {
        cwd = S.ctx.root, prompt = prompt,
        on_done = function(err, reply)
          if not active() then return end
          if err then return finish(err) end
          local saved, path, dir, warning = pcall(bruno.export, id, reply)
          if not saved then return finish(path) end
          S.openapi_path, S.bruno_path = path, dir
          finish(warning, path)
        end,
      })
    end
    local ok, handle = pcall(bruno.fetch, id, function(err, text)
      if not active() then return end
      if not err then return generate(text) end
      job.stage = "Waiting for ticket text"
      vim.ui.select({ "Use copied ticket text", "Use PR description and diff only" }, {
        prompt = err .. " Choose input for " .. id,
      }, function(_, index)
        if not active() then return end
        if index == 1 then
          generate(vim.fn.getreg("+"))
        elseif index == 2 then
          generate(S.ctx.title)
        else
          finish()
        end
      end)
    end)
    if ok then job.fetch = handle else finish(handle) end
  end)
end

local function save_tour(generated)
  local ok, err = pcall(tour_mod.save, S.ctx, S.tour, generated)
  if not ok then
    notify("Could not save tour: " .. tostring(err), vim.log.levels.ERROR)
  end
end

function M.generate(choice, refresh)
  if not S then
    return
  end
  if not vim.deep_equal(S.choice, choice) then
    if S.cc then
      if S.cc.current_request or S.cc.tool_orchestrator then
        return notify("Finish the current chat request before switching models.", vim.log.levels.WARN)
      end
      if valid_win(S.chat_win) then vim.api.nvim_win_set_buf(S.chat_win, S.chat_buf) end
      cc.close(S.cc)
      S.cc = nil
    end
    S.cc_failed = nil
  end
  if S.job then
    S.job.handle.kill()
    S.job = nil
  end
  S.choice = choice
  if not refresh then
    restore_zoom()
    if S.diff_only then
      M.toggle_diff_only()
    end
    show_bottom(true, true)
  end
  ensure_cc()
  S.error = nil
  local paths = refresh and not S.ctx.codebase and not S.stale and S.tour and #S.tour.steps > 0 and S.refresh_files or nil
  local ok, prompt = pcall(paths and tour_mod.refresh_prompt or tour_mod.tour_prompt, S.ctx, S.tour, paths)
  if not ok then
    S.error = tostring(prompt)
    return render()
  end
  local job = { started = vim.uv.hrtime(), progress = {}, refresh = refresh, incremental = paths ~= nil }
  S.job = job
  if not paths and S.tour then
    clear_highlight()
  end
  job.handle = providers.run(choice, {
    prompt = prompt,
    cwd = S.ctx.root,
    on_progress = function(line)
      if S and S.job == job then
        table.insert(job.progress, line)
        if #job.progress > 4 then
          table.remove(job.progress, 1)
        end
      end
    end,
    on_done = function(err, text)
      if not S or S.job ~= job then
        return
      end
      S.job = nil
      if err then
        S.error = "Tour failed: " .. err
        return render()
      end
      local t, perr = tour_mod.from_reply(S.ctx, text, choice, S.tour, paths)
      if not t then
        S.error = "The model's reply wasn't a usable tour (" .. perr .. ")."
        return render()
      end
      t.steps = vim.tbl_filter(function(step) return not S.ctx.skipped[step.file] end, t.steps)
      if #t.steps == 0 then
        S.error = "The tour only referenced files over the size limit."
        return render()
      end
      if not S.refresh_pending then
        S.refresh_files = nil
      end
      local previous = S.tour and S.tour.steps[S.step]
      local visited = {}
      if paths then
        local seen = {}
        for i in pairs(S.visited) do
          seen[S.tour.steps[i]] = true
        end
        for i, step in ipairs(t.steps) do
          visited[i] = seen[step]
        end
      end
      S.tour, S.stale, S.step, S.visited = t, nil, 0, visited
      S.flowing, S.flow_failed = {}, nil
      if refresh then
        -- Do not take focus from chat or move the diff while the reviewer is reading.
        for i, step in ipairs(t.steps) do
          if step.file == (previous and previous.file or S.cur_file) then
            S.step = i
            if previous and step.title == previous.title then
              break
            end
          end
        end
        S.step = math.max(1, S.step)
      end
      save_tour(true)
      if S.cc then
        pcall(cc.set_tagged, S.cc, cc.CONTEXT_TAG, tour_mod.chat_context(S.ctx, t))
      end
      render()
      if refresh then
        return
      end
      notify(("tour ready: %d steps (%ds)"):format(#t.steps, elapsed(job.started)))
      start_steps()
    end,
  })
  ensure_ticker()
  render()
end

function M.regenerate()
  if not S then
    return
  end
  picker.choose({ prompt = "New tour with" }, function(c, err)
    if c then
      M.generate(c)
    elseif S and err then
      S.error = err
      render()
    end
  end)
end

---Explain a file: what it is for and what changed. `auto` fills in only what's missing
---(used when a file without a purpose comes on screen) and never asks for a model.
function M.explain_file(path, auto)
  if not S then
    return
  end
  if type(path) ~= "string" then
    local target = cursor_target()
    path = (target and target.path) or S.cur_file
  end
  if not path or S.explaining[path] then
    return
  end
  if auto and not S.choice then
    return
  end
  with_choice(function(choice)
    local ok, prompt = pcall(tour_mod.file_prompt, S.ctx, S.tour, path)
    if not ok then
      return notify(tostring(prompt), vim.log.levels.ERROR)
    end
    S.explaining[path] = vim.uv.hrtime()
    ensure_ticker()
    providers.run(choice, {
      prompt = prompt,
      cwd = S.ctx.root,
      on_done = function(err, text)
        if not S then
          return
        end
        S.explaining[path] = nil
        if err then
          notify("explain failed: " .. err, vim.log.levels.ERROR)
          return render()
        end
        -- Adds a file note to the tour; steps are never touched.
        S.tour = S.tour or { summary = "", steps = {}, files = {}, review_hints = {} }
        local note = tour_mod.extract_json(text or "")
        if type(note) ~= "table" then
          note = { summary = vim.trim(text or "") }
        end
        local f = S.tour.files[path] or {}
        for _, k in ipairs({ "purpose", "summary" }) do
          if type(note[k]) == "string" and note[k] ~= "" and (not auto or not f[k] or f[k] == "") then
            f[k] = vim.trim(note[k])
          end
        end
        if type(note.terms) == "table" and (not auto or f.terms == nil) then
          f.terms = note.terms
        end
        f.generated_by = f.generated_by or (choice.provider .. "/" .. choice.model)
        S.tour.files[path] = f
        if #S.tour.steps > 0 then
          save_tour()
        end
        render()
      end,
    })
    render()
  end)
end

---Fill in a step's "Called from" diagram when the tour has none (older or hand-written
---tours). Runs in the background with the chosen model.
function M.explain_callers(i)
  if not (S and S.tour and S.choice and config.options.auto_explain) then
    return
  end
  local s = S.tour.steps[i]
  if not s or s.callers or S.flowing[i] or (S.flow_failed or {})[i] then
    return
  end
  local flowing = S.flowing
  flowing[i] = vim.uv.hrtime()
  ensure_ticker()
  providers.run(S.choice, {
    prompt = tour_mod.callers_prompt(S.ctx, s),
    cwd = S.ctx.root,
    on_done = function(err, text)
      if not S or S.flowing ~= flowing then
        return
      end
      flowing[i] = nil
      local note = not err and tour_mod.extract_json(text or "") or nil
      local lines = type(note) == "table" and tour_mod.callers_lines(note.callers) or nil
      if not lines then
        S.flow_failed = S.flow_failed or {}
        S.flow_failed[i] = true -- don't retry on every visit
        return render()
      end
      s.callers = lines
      save_tour()
      render()
    end,
  })
  render()
end

---CodeCompanion chat: put "About `file:line`:" on the prompt line and go there, or with a
---question, send it right away.
local function ask_cc(question)
  local in_chat = S.cc and vim.api.nvim_get_current_buf() == S.cc.bufnr
  local target = not in_chat and cursor_target() or nil
  if target and target.line then
    S.focus_target = target
  end
  with_choice(function()
    if not valid_win(S.chat_win) or hidden_by_zoom(S.chat_win) then
      show_bottom(false, true)
    end
    local chat = ensure_cc()
    if not chat then
      S.cc_failed = true -- fall back to the built-in chat
      return M.ask(question)
    end
    local prefix = (target and target.line) and ("About `%s:%d`: "):format(target.path, target.line) or ""
    if question then
      cc.prefill(chat, prefix .. question)
      return chat:submit()
    end
    if prefix ~= "" then
      cc.prefill(chat, prefix)
    end
    vim.schedule(function()
      if S and valid_win(S.chat_win) then
        vim.api.nvim_set_current_win(S.chat_win)
        vim.api.nvim_win_set_cursor(S.chat_win, { vim.api.nvim_buf_line_count(chat.bufnr), 0 })
        vim.cmd("startinsert!")
      end
    end)
  end)
end

---With a question, ask it now. Without one, go to the chat input, remembering the line
---under the cursor so the question is about it.
function M.ask(question)
  if not S then
    return
  end
  if cc.available(S.choice) and not S.cc_failed then
    return ask_cc(question)
  end
  local in_chat = vim.api.nvim_get_current_buf() == S.chat_buf
  local target = S.ask_target or (not in_chat and cursor_target()) or nil
  if not question then
    S.ask_target = target
    S.chat_rendered = nil
    if not valid_win(S.chat_win) or hidden_by_zoom(S.chat_win) then
      show_bottom(false, true)
    end
    render_chat()
    vim.schedule(function()
      if S and valid_win(S.chat_win) then
        vim.api.nvim_set_current_win(S.chat_win)
        vim.api.nvim_win_set_cursor(S.chat_win, { vim.api.nvim_buf_line_count(S.chat_buf), 0 })
        vim.cmd("startinsert!")
      end
    end)
    return
  end
  S.ask_target = nil
  local function go(q)
    if not q or not q:match("%S") then
      return
    end
    with_choice(function(choice)
      local step = S.tour and S.tour.steps[S.step] or nil
      local history = {}
      for _, h in ipairs(S.chat) do
        if h.a then
          table.insert(history, h)
        end
      end
      local file = target and target.path or S.cur_file
      local line = target and target.line
      local ok, prompt = pcall(tour_mod.ask_prompt, S.ctx, S.tour, {
        question = q,
        file = file,
        line = line,
        step = step,
        history = vim.list_slice(history, math.max(1, #history - 3)),
        refs = S.ref_code,
      })
      S.ref_code = nil
      if not ok then
        return notify(tostring(prompt), vim.log.levels.ERROR)
      end
      local entry = {
        q = q,
        where = file and (file .. (line and (":" .. line) or "")) or nil,
        started = vim.uv.hrtime(),
      }
      table.insert(S.chat, entry)
      S.asking = (S.asking or 0) + 1
      ensure_ticker()
      providers.run(choice, {
        prompt = prompt,
        cwd = S.ctx.root,
        on_done = function(err, text)
          if not S then
            return
          end
          S.asking = S.asking - 1
          if S.asking <= 0 then
            S.asking = nil
          end
          if err then
            entry.err = err
          else
            entry.a = vim.trim(text or "")
          end
          render()
        end,
      })
      render()
    end)
  end
  go(question)
end

------------------------------------------------------------------------------
-- Lifecycle
------------------------------------------------------------------------------

local function toggle_pane(pane)
  if pane == "win" then
    M.toggle_tour()
  else
    M.toggle_chat()
  end
end

local function collapse_panel()
  local target = S.return_win
  toggle_pane(S.win and "win" or "chat_win")
  if valid_win(target) then
    vim.api.nvim_set_current_win(target)
  end
end

local function select_panel(pane)
  S.diff_only = nil
  show_bottom(pane == "win", pane == "chat_win", pane)
end

-- LazyVim's Ctrl-h/j/k/l shortcuts bypass mappings for Ctrl-w h/j/k/l.
-- Handle both forms, falling back to native window movement when docked.
local function navigate(key)
  local cur = vim.api.nvim_get_current_win()
  local v = view()
  local layout = v and v.cur_layout
  if S and valid_win(S.editor) then
    layout = { b = { id = S.editor } }
  end
  if S and not S.floating and layout and vim.api.nvim_get_current_tabpage() == S.tab then
    if cur == S.win or cur == S.chat_win then
      if key == "k" then
        return collapse_panel()
      end
    elseif key == "j" or key == "<C-c>" then
      S.return_win = cur
      return select_panel(S.last_pane or "win")
    end
  end
  if S and S.floating and layout and vim.api.nvim_get_current_tabpage() == S.tab then
    local left, right = layout.a and layout.a.id, layout.b and layout.b.id
    local target
    if cur == left or cur == right then
      if key == "<C-c>" then
        target = S[S.last_pane or "win"]
      end
      if not valid_win(target) then
        target = cur == left and S.chat_win or S.win
      end
      if not valid_win(target) then
        target = S.chat_win
      end
    elseif cur == S.win or cur == S.chat_win then
      if key == "k" then
        target = cur == S.chat_win and left or right
      elseif key == "h" and cur == S.win then
        target = S.chat_win
      elseif key == "l" and cur == S.chat_win then
        target = S.win
      else
        return
      end
    end
    if valid_win(target) then
      if S.zoom then
        M.toggle_zoom()
      end
      return vim.api.nvim_set_current_win(target)
    end
  end
  local native = key == "<C-c>" and key or "<C-w>" .. key
  vim.api.nvim_feedkeys(vim.keycode(native), "ni", false)
end

local pane_keys =
  { toggle_lsp = true, ref_to_chat = true, bruno = true, toggle_tour = true, toggle_chat = true, toggle_floating = true, reset_panes = true, diff_only = true }

map_buffer = function(buf, force, panes_only)
  if not S or (S.mapped[buf] and not force) or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local maps = { panes_only = panes_only }
  local previous = S.mapped[buf]
  if previous then
    maps.animate = previous.animate
  else
    maps.animate = vim.b[buf].minianimate_disable
    vim.b[buf].minianimate_disable = true
  end
  S.mapped[buf] = maps
  local function bind(lhs, fn, desc, mode)
    mode = mode or "n"
    if panes_only and vim.fn.maparg(lhs, mode, false, true).buffer == 1 then
      return
    end
    vim.keymap.set(
      mode,
      lhs,
      fn,
      { buffer = buf, nowait = true, silent = true, desc = "pr-tour: " .. desc }
    )
    table.insert(maps, { mode, lhs })
  end
  local panel = buf == S.buf or buf == S.chat_buf or (S.cc and buf == S.cc.bufnr)
  if panel then
    bind("<Tab>", function()
      local pane = buf == S.buf and "chat_win" or "win"
      if S.floating then
        if S.zoom then
          M.toggle_zoom()
        end
        if valid_win(S[pane]) then
          return vim.api.nvim_set_current_win(S[pane])
        end
      end
      select_panel(pane)
    end, "switch between tour and chat")
    if buf ~= S.buf then
      bind("<C-k>", function()
        vim.cmd.stopinsert()
        navigate("k")
      end, "return to the diff", "i")
    end
    bind("<Esc>", function()
      if not S.floating then
        return collapse_panel()
      end
      toggle_pane(buf == S.buf and "win" or "chat_win")
    end, "hide this pane")
  else
    bind("<C-c>", function()
      navigate("<C-c>")
    end, "return to review panel")
  end
  for _, key in ipairs(panel and { "h", "j", "k", "l" } or { "j" }) do
    local function move()
      navigate(key)
    end
    bind("<C-w>" .. key, move, "move between panes")
    bind("<C-" .. key .. ">", move, "move between panes")
  end
  for _, a in ipairs(M.actions()) do
    local lhs = a.key and config.options.keys[a.key]
    if lhs and a.fn and (not panes_only or pane_keys[a.key]) then
      bind(lhs, function()
        a.fn(false)
      end, a.help)
      if a.visual then
        bind(lhs, function()
          a.fn(true)
        end, a.help, "x")
      end
    end
  end
end

M._map_buffer = map_buffer

local function unmap_buffer(buf)
  local maps = S.mapped[buf]
  S.mapped[buf] = nil
  if maps and vim.api.nvim_buf_is_valid(buf) then
    vim.b[buf].minianimate_disable = maps.animate
    for _, map in ipairs(maps) do
      pcall(vim.keymap.del, map[1], map[2], { buffer = buf })
    end
  end
end

local function unmap_all()
  if not S then
    return
  end
  for buf in pairs(S.mapped) do
    unmap_buffer(buf)
  end
end

valid_win = function(w)
  return w and vim.api.nvim_win_is_valid(w)
end

local function style_pane(win)
  vim.wo[win].winblend = S.floating and 20 or 0
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].foldenable = false
  vim.wo[win].conceallevel = 2
  vim.wo[win].winfixheight = true
end

-- A diff pane to split from: the after side, else whatever diffview shows.
local function diff_win()
  if S and valid_win(S.editor) then return S.editor end
  local v = view()
  local l = v and v.cur_layout
  for _, w in ipairs({ l and l.b, l and l.a }) do
    if w and valid_win(w.id) then
      return w.id
    end
  end
  return vim.api.nvim_get_current_win()
end

-- winrestcmd uses window numbers. Capture a new restore command whenever
-- the bottom split is added or removed, keeping the same diff maximized.
local function change_panel_split(change)
  local z = docked_diff_zoom()
  if z and z.width then
    local width = vim.api.nvim_win_get_width(z.win)
    change()
    vim.api.nvim_win_set_width(z.win, width)
    return
  end
  if z and z.restore then
    restore_zoom()
    change()
    vim.api.nvim_win_call(z.win, M.toggle_zoom)
  else
    change()
  end
end

---Show two floats or swap the visible buffer in a single bottom split.
---Keep sidebars open so asynchronous explorer startup cannot steal focus.
show_bottom = function(want_tour, want_chat, focus)
  local cur = vim.api.nvim_get_current_win()
  local tour_open, chat_open = valid_win(S.win), valid_win(S.chat_win)
  if not S.floating then
    if not (want_tour or want_chat) then
      return
    end
    if want_tour and want_chat then
      want_chat = (focus or S.last_pane) == "chat_win"
      want_tour = not want_chat
    end
    local z = docked_diff_zoom()
    if hidden_by_zoom(S.win or S.chat_win) then
      vim.api.nvim_win_set_height(S.win or S.chat_win, z.panel_height)
    end
    S.last_pane = want_chat and "chat_win" or "win"
    local target = cursor_target()
    if target and target.line then
      S.return_win = cur
      S.focus_target = target
    end
  end
  want_tour = want_tour and not tour_open
  want_chat = want_chat and not chat_open
  if not (want_tour or want_chat) then
    if focus and valid_win(S[focus]) then
      vim.api.nvim_set_current_win(S[focus])
    end
    return
  end
  if S.zoom and not docked_diff_zoom() then
    restore_zoom()
  end
  if S.floating then
    if want_tour then
      S.win = floats.open(S, "win", S.buf)
    end
    if want_chat then
      S.chat_win = floats.open(S, "chat_win", S.chat_buf)
    end
  else
    local w = tour_open and S.win or chat_open and S.chat_win
    if not w then
      local height = math.max(3, math.floor(vim.o.lines * config.options.bottom_height))
      change_panel_split(function()
        local z = docked_diff_zoom()
        vim.api.nvim_set_current_win(z and z.win or diff_win())
        vim.cmd("botright split")
        w = vim.api.nvim_get_current_win()
        vim.api.nvim_win_set_height(w, height)
      end)
      if S.zoom and S.zoom.restore then
        S.zoom.panel_height = height
        vim.api.nvim_win_set_height(w, height)
      end
    end
    vim.wo[w].winfixbuf = false
    S.win = want_tour and w or nil
    S.chat_win = want_chat and w or nil
  end
  if valid_win(S.win) then
    vim.api.nvim_win_set_buf(S.win, S.buf)
    style_pane(S.win)
    vim.wo[S.win].winfixbuf = true
  end
  if not chat_open and valid_win(S.chat_win) then
    if S.cc then
      cc.show(S.cc, S.chat_win)
    else
      vim.api.nvim_win_set_buf(S.chat_win, S.chat_buf)
    end
    style_pane(S.chat_win)
  end
  cur = focus and S[focus] or cur
  if valid_win(cur) then
    vim.api.nvim_set_current_win(cur)
  end
  render()
  ensure_cc()
  ensure_ticker()
end

-- What the reviewer is looking at, sent with every CodeCompanion question.
local function chat_focus_text()
  if not S then
    return ""
  end
  local t = S.focus_target
  return tour_mod.chat_focus(S.ctx, {
    file = t and t.path or S.cur_file,
    line = t and t.line,
    step = S.tour and S.tour.steps[S.step] or nil,
  })
end

local function open_chat_file()
  return S and require("pr_tour.links").open_chat_file(S.ctx.root, config.options.max_file_bytes, S.augroup)
end

---Start the CodeCompanion chat in the chat pane once a model is chosen.
ensure_cc = function()
  if not S or S.cc or S.cc_failed or not S.choice or not valid_win(S.chat_win) or not cc.available(S.choice) then
    return S and S.cc
  end
  local ok, chat = pcall(cc.open, {
    win = S.chat_win,
    choice = S.choice,
    context = tour_mod.chat_context(S.ctx, S.tour),
    focus = chat_focus_text,
    intro = ("Ask about %s (%s/%s). Enter sends, ? lists the chat's keys."):format(
      S.ctx.codebase and "this codebase" or "this change",
      S.choice.provider,
      S.choice.model
    ),
  })
  if not ok then
    S.cc_failed = true
    notify("CodeCompanion chat unavailable, using the built-in one: " .. tostring(chat), vim.log.levels.WARN)
    vim.api.nvim_win_set_buf(S.chat_win, S.chat_buf)
    return nil
  end
  S.cc = chat
  style_pane(S.chat_win)
  map_buffer(chat.bufnr)
  vim.keymap.set("n", "<CR>", function()
    if vim.fn.line(".") < chat.header_line and open_chat_file() then
      return
    end
    chat:submit()
  end, { buffer = chat.bufnr, desc = "pr-tour: follow a file link or send the question" })
  label_panes()
  return chat
end
M._ensure_cc = function()
  return ensure_cc()
end

---Balance the two diff columns after a sidebar changes width.
align_panes = function()
  if not S or S.zoom then
    return
  end
  local v = view()
  local l = v and v.cur_layout
  local a = l and l.a and valid_win(l.a.id) and l.a.id
  local b = l and l.b and valid_win(l.b.id) and l.b.id
  if a and b then
    vim.api.nvim_win_set_width(a, math.floor((vim.api.nvim_win_get_width(a) + vim.api.nvim_win_get_width(b)) / 2))
  end
end

local function create_panes()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, "pr-tour://tour")
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].bufhidden = "hide" -- kept while the pane is hidden
  vim.bo[buf].modifiable = false
  S.buf = buf
  map_buffer(buf)
  vim.keymap.set("n", "<CR>", follow_tour_link, { buffer = buf, desc = "pr-tour: jump to caller or step" })
  vim.keymap.set("n", "q", function()
    M.close()
  end, { buffer = buf, desc = "pr-tour: close review" })

  local chat = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(chat, "pr-tour://chat")
  vim.bo[chat].filetype = "markdown"
  vim.bo[chat].bufhidden = "hide"
  S.chat_buf = chat
  map_buffer(chat)
  local function send()
    M.send_chat()
  end
  vim.keymap.set("n", "<CR>", function()
    if vim.fn.line(".") <= (chat_mark_row(chat) or 0) and open_chat_file() then
      return
    end
    send()
  end, { buffer = chat, desc = "pr-tour: follow a file link or send the question" })
  vim.keymap.set("i", "<C-s>", send, { buffer = chat, desc = "pr-tour: send the question" })
end

---Send what's typed under the chat's marker line.
function M.send_chat()
  if not (S and S.chat_buf and vim.api.nvim_buf_is_valid(S.chat_buf)) then
    return
  end
  local row = chat_mark_row(S.chat_buf)
  if not row then
    return
  end
  local q = vim.trim(table.concat(vim.api.nvim_buf_get_lines(S.chat_buf, row + 1, -1, false), "\n"))
  if q == "" then
    return notify("type a question under the line first", vim.log.levels.WARN)
  end
  vim.api.nvim_buf_set_lines(S.chat_buf, row + 1, -1, false, { "" })
  M.ask(q)
  if valid_win(S.chat_win) and vim.api.nvim_get_current_win() == S.chat_win then
    vim.api.nvim_win_set_cursor(S.chat_win, { vim.api.nvim_buf_line_count(S.chat_buf), 0 })
  end
end

-- Keep the conversation and the tour buffers when changing layouts.
local function close_panes()
  for _, pane in ipairs({ "win", "chat_win" }) do
    if valid_win(S[pane]) then
      local buf = vim.api.nvim_win_get_buf(S[pane])
      if buf == S.buf or buf == S.chat_buf or (S.cc and buf == S.cc.bufnr) then
        vim.api.nvim_win_close(S[pane], true)
      end
    end
    S[pane] = nil
  end
end

local function layout_panes(reset)
  if not S or vim.api.nvim_get_current_tabpage() ~= S.tab then
    return
  end
  if S.zoom then
    M.toggle_zoom()
  end
  local views, focus = {}, nil
  for _, pane in ipairs({ "win", "chat_win" }) do
    local win = S[pane]
    if valid_win(win) then
      views[pane] = vim.api.nvim_win_call(win, vim.fn.winsaveview)
      if vim.api.nvim_get_current_win() == win then
        focus = pane
      end
    end
  end
  close_panes()
  if reset then
    S.boxes = {}
    S.diff_only = nil
    S.floating = config.options.floating
  else
    S.floating = not S.floating
  end
  local both = reset or S.floating or not next(views)
  show_bottom(both or views.win ~= nil, both or views.chat_win ~= nil, focus)
  for pane, saved in pairs(views) do
    if valid_win(S[pane]) then
      vim.api.nvim_win_call(S[pane], function() vim.fn.winrestview(saved) end)
    end
  end
end

function M.toggle_floating()
  layout_panes(false)
end

---Restore the configured layout without restarting the review.
function M.reset_panes()
  if not S or not vim.api.nvim_tabpage_is_valid(S.tab) then return end
  local cur = vim.api.nvim_get_current_win()
  local keep_focus = not S.preview and (cur == S.win or cur == S.chat_win)
  vim.api.nvim_set_current_tabpage(S.tab)
  restore_zoom()
  clear_preview()
  local v = view()
  local step = S.tour and S.tour.steps[S.step]
  local damaged = S.ctx.codebase and not valid_win(S.editor)
    or (v and v.cur_layout and not files_visible(v.cur_layout))
  if step and not updating(step.file) and not S.ctx.skipped[step.file] and (damaged or not keep_focus) then
    goto_location(step, S.step, 0, 0)
  elseif damaged then
    local recovering = restore_editor()
    if not recovering and v and v.cur_entry then
      v:set_file(v.cur_entry, false, true)
    end
  end
  layout_panes(true)
end

---Restore a minimized pane from the status line.
---@param id integer
---@param clicks integer
---@param button string
function M.pane_click(id, clicks, button)
  if S and button == "l" and clicks == 1 and vim.api.nvim_get_current_tabpage() == S.tab then
    local pane = id == 1 and "chat_win" or "win"
    if not valid_win(S[pane]) then
      S.diff_only = nil
      show_bottom(pane == "win", pane == "chat_win", pane)
    elseif S.floating and S.zoom and S.zoom.win ~= S[pane] then
      M.toggle_zoom()
      vim.api.nvim_set_current_win(S[pane])
    end
  end
end

local function close_panel(pane)
  if not docked_diff_zoom() then
    restore_zoom()
  end
  change_panel_split(function()
    vim.api.nvim_win_close(S[pane], true)
    S[pane] = nil
  end)
end

---Hide or show the review tour.
function M.toggle_tour()
  if not S then
    return
  end
  local cur = vim.api.nvim_get_current_win()
  if S.floating and S.zoom and valid_win(S.win) and S.zoom.win ~= S.win then
    return M.toggle_zoom()
  end
  if valid_win(S.win) and not hidden_by_zoom(S.win) then
    close_panel("win")
  else
    S.diff_only = nil
    show_bottom(true, false)
  end
  if valid_win(cur) then
    vim.api.nvim_set_current_win(cur)
  end
  label_panes()
end

---Jump between questions in the chat history.
function M.chat_exchange(delta)
  if not (S and S.cc) then
    return notify("no chat yet")
  end
  if not valid_win(S.chat_win) or hidden_by_zoom(S.chat_win) then
    show_bottom(false, true)
  end
  local k, n = cc.step_exchange(S.cc, delta)
  if n == 0 then
    notify("no questions yet")
  end
  return k, n
end

---Hide or show the chat.
function M.toggle_chat()
  if not S then
    return
  end
  local cur = vim.api.nvim_get_current_win()
  if S.floating and S.zoom and valid_win(S.chat_win) and S.zoom.win ~= S.chat_win then
    return M.toggle_zoom()
  end
  if valid_win(S.chat_win) and not hidden_by_zoom(S.chat_win) then
    if cur == S.chat_win then
      cur = nil
    end
    close_panel("chat_win")
  else
    S.diff_only = nil
    show_bottom(false, true)
  end
  if valid_win(cur) then
    vim.api.nvim_set_current_win(cur)
  else
    local z = docked_diff_zoom()
    pcall(vim.api.nvim_set_current_win, z and z.win or diff_win())
  end
  label_panes()
end

---Just the two diffs: hide the tour, the chat, the explorer and the file list, and back.
function M.toggle_diff_only()
  local v = view()
  if not (S and v) then
    return
  end
  local cur = vim.api.nvim_get_current_win()
  if S.diff_only then
    local was = S.diff_only
    S.diff_only = nil
    show_bottom(was.tour, was.chat)
    if was.panel and not v.panel:is_open() then
      v.panel:open()
      pcall(map_buffer, v.panel.bufid, true)
    end
    if was.explorer and not explorer_visible() then
      run_explorer_mapping()
    end
  else
    restore_zoom()
    S.diff_only = {
      panel = v.panel:is_open(),
      explorer = explorer_visible(),
      tour = valid_win(S.win),
      chat = valid_win(S.chat_win),
    }
    if S.diff_only.explorer then
      close_explorer()
    end
    if v.panel:is_open() then
      v.panel:close()
    end
    close_panes()
  end
  vim.schedule(function()
    if valid_win(cur) then
      vim.api.nvim_set_current_win(cur)
    elseif v.cur_layout and v.cur_layout.b then
      pcall(vim.api.nvim_set_current_win, v.cur_layout.b.id)
    end
    label_panes()
  end)
end

function M.close()
  if not S then
    return
  end
  local tab, codebase = S.tab, S.ctx.codebase
  M._teardown()
  if vim.api.nvim_tabpage_is_valid(tab) then
    pcall(vim.api.nvim_set_current_tabpage, tab)
    if codebase then pcall(vim.cmd.tabclose) else pcall(require("diffview").close) end
  end
end

function M._teardown()
  if not S then
    return
  end
  if S.job then
    S.job.handle.kill()
  end
  if S.bruno_job then
    local job = S.bruno_job
    S.bruno_job = nil
    if job.provider then job.provider.kill() elseif job.fetch then job.fetch:kill(15) end
  end
  if S.timer then
    S.timer:stop()
    S.timer:close()
  end
  if valid_win(S.overview) then
    vim.api.nvim_win_close(S.overview, true)
  end
  clear_preview()
  S.ctx.on_git_change = nil
  S.ctx.on_commit = nil
  require("pr_tour.pr_tools").ctx = nil
  unmap_all()
  floats.clear_toolbar(S)
  floats.detach()
  S.restore_hints()
  lsp.release()
  if S.restore_saves then
    S.restore_saves()
  end
  clear_highlight()
  pcall(vim.api.nvim_del_augroup_by_id, S.augroup)
  if S.cc then
    cc.close(S.cc)
  end
  for _, b in ipairs({ S.buf, S.chat_buf }) do
    if b and vim.api.nvim_buf_is_valid(b) then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
  S = nil
end

---@class PrTourStartOpts
---@field pr? string|integer
---@field codebase? boolean
---@field auto? boolean Prompt for a tour mode
---@field tour_file? string
---@field provider? string
---@field model? string
---@field thinking? string
---@field cwd? string

---@param opts PrTourStartOpts
---@param network? fun(cmd: string[], cwd: string): boolean, string, string
---@param progress? fun(message: string)
function M.start(opts, network, progress)
  opts = opts or {}
  progress = progress or function() end
  if S then
    M.close()
  end
  if not pcall(require, "diffview") then
    return notify("diffview.nvim is required (sindrets/diffview.nvim)", vim.log.levels.ERROR)
  end

  progress(opts.codebase and "Reading repository" or "Resolving branch")
  local ok, ctx
  if opts.codebase then
    ok, ctx = pcall(git.codebase, opts.cwd)
  else
    ok, ctx = pcall(git.resolve, opts.pr, opts.cwd, network)
  end
  if not ok then
    return notify(tostring(ctx), vim.log.levels.ERROR)
  end
  if not ctx.codebase and ctx.merge_base == ctx.head_sha then
    return notify(
      ("nothing to review: %s has no commits beyond %s. Check out the branch to review first."):format(
        ctx.head_ref ~= "" and ctx.head_ref or "HEAD",
        ctx.base_ref
      ),
      vim.log.levels.WARN
    )
  end
  if not ctx.worktree and config.options.review_worktree then
    progress("Preparing worktree")
    notify(("checking out %s for the review…"):format(ctx.number and ("PR #" .. ctx.number) or ctx.head_ref))
    vim.cmd("redraw")
    local wok, dir, created = pcall(git.review_worktree, ctx, config.options.worktree_root)
    if wok then
      ctx.root, ctx.worktree, ctx.review_dir = dir, true, dir
      if created then
        notify("reviewing in a new worktree: " .. dir)
      end
    else
      notify("reviewing read-only (no LSP): " .. tostring(dir), vim.log.levels.WARN)
    end
  end
  if ctx.root ~= vim.fn.getcwd() then
    vim.cmd.cd(vim.fn.fnameescape(ctx.root))
  end
  if not ctx.codebase then
    progress("Checking changed files")
    local scanned, reviewable = pcall(git.scan_sizes, ctx, config.options.max_file_bytes)
    if not scanned then
      return notify("could not check changed file sizes: " .. tostring(reviewable), vim.log.levels.ERROR)
    end
    if not reviewable then
      return notify("All changed files exceed max_file_bytes. No diff opened.", vim.log.levels.WARN)
    end
  end
  require("pr_tour.pr_tools").ctx = ctx
  if config.options.lsp_on_use and ctx.worktree then
    local running = false
    for _, c in ipairs(vim.lsp.get_clients()) do
      running = running or c.root_dir == ctx.root
    end
    if not running then
      lsp.defer(ctx.root, notify)
    end
  end

  -- Right side is the real working file when the PR is checked out here, so LSP works.
  -- 1) a tour handed over by an agent, 2) one already generated for this commit, 3) generate.
  local ready, ready_err, stale
  if opts.tour_file then
    ready, ready_err, stale = tour_mod.import(ctx, vim.fn.expand(opts.tour_file))
  end
  if not ready then
    ready = tour_mod.load(ctx)
  end

  if ready then
    ready.steps = vim.tbl_filter(function(step) return not ctx.skipped[step.file] end, ready.steps)
    if #ready.steps == 0 then
      ready = nil
    end
  end
  progress(ctx.codebase and "Opening repository" or "Opening diff")
  local v, original_paths, editor
  if ctx.codebase then
    vim.cmd.tabnew()
    editor = vim.api.nvim_get_current_win()
    vim.bo.bufhidden = "wipe"
    vim.bo.buftype = "nofile"
    vim.bo.buflisted = false
  else
    local rev = ctx.worktree and ctx.merge_base or (ctx.merge_base .. ".." .. ctx.head_sha)
    local args = { rev }
    -- With a ready tour, have diffview open on step 1's file itself. Selecting it
    -- afterwards races diffview's own first load on big PRs.
    local first = ready and ready.steps[1] and ready.steps[1].file
    if first and not first:find("[%%#<>~$\\%s]") then
      table.insert(args, "--selected-file=" .. ctx.root .. "/" .. first)
    end
    v = lib().diffview_open(args)
    if not v then
      return notify("diffview did not open", vim.log.levels.ERROR)
    end

    original_paths = vim.deepcopy(v.path_args)
    git.exclude_large(ctx, v.path_args)
    if ctx.worktree then
      include_new_files(v, ctx)
    end
    v:open()
    style_diff(v)
  end
  S = {
    ctx = ctx,
    original_head = ctx.head_sha,
    touched = {},
    tab = v and v.tabpage or vim.api.nvim_get_current_tabpage(),
    editor = editor,
    tour = nil,
    choice = nil,
    step = 0,
    visited = {},
    chat = {},
    explaining = {},
    flowing = {},
    floating = config.options.floating,
    boxes = {},
    mapped = {},
    step_lines = {},
    caller_lines = {},
    tick = 0,
    showing_before = false,
  }
  create_panes()
  if v then
    pcall(map_buffer, v.panel.bufid)
    if v.panel:is_open() then
      v.panel:close() -- the explorer takes the left; <leader>rf brings the list back
    end
  else
    map_buffer(vim.api.nvim_win_get_buf(editor))
  end
  show_bottom(true, S.floating)
  vim.api.nvim_set_current_win(diff_win())

  S.augroup = vim.api.nvim_create_augroup("pr_tour_session", { clear = true })
  vim.api.nvim_create_autocmd("TabEnter", {
    group = S.augroup,
    callback = function()
      if S and vim.api.nvim_get_current_tabpage() == S.tab then
        label_chat()
        ensure_ticker()
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "BufLeave", "WinLeave" }, {
    group = S.augroup, buffer = S.buf,
    callback = function()
      if S and S.preview then clear_preview() end
    end,
  })
  if ctx.worktree then
    S.restore_saves = require("pr_tour.save").protect(ctx.root, S.augroup)
    ctx.on_git_change = function()
      if not S or S.ctx ~= ctx then
        return
      end
      if S.job then
        S.job.handle.kill()
        S.job = nil
      end
      S.refresh_pending, S.refresh_files = nil, nil
      if S.tour then
        S.stale = S.tour.head_sha or S.original_head
      end
      if v then
        git.scan_sizes(ctx, config.options.max_file_bytes)
        v.path_args = vim.deepcopy(original_paths)
        git.exclude_large(ctx, v.path_args)
      end
      for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "" and not vim.bo[buf].modified
          and vim.fs.relpath(ctx.root, vim.api.nvim_buf_get_name(buf)) then
          local autoread = vim.bo[buf].autoread
          vim.bo[buf].autoread = true
          pcall(vim.cmd, "silent checktime " .. buf)
          if vim.api.nvim_buf_is_valid(buf) then
            vim.bo[buf].autoread = autoread
          end
        end
      end
      if v then v:update_files() end
      if S.cc then
        cc.set_tagged(S.cc, cc.CONTEXT_TAG, tour_mod.chat_context(ctx, nil))
      end
      render()
    end
  end
  -- Only reset on entry so scrolling through earlier answers still works.
  vim.api.nvim_create_autocmd("WinEnter", {
    group = S.augroup,
    callback = function(ev)
      if S and vim.api.nvim_get_current_win() == S.chat_win
        and ev.buf == (S.cc and S.cc.bufnr or S.chat_buf)
      then
        vim.api.nvim_win_set_cursor(0, { vim.api.nvim_buf_line_count(ev.buf), 0 })
      end
    end,
  })
  -- LSP jumps use nvim_win_set_buf and never emit DiffviewDiffBufWinEnter.
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = S.augroup,
    callback = function(ev)
      if not S or S.tab ~= vim.api.nvim_get_current_tabpage() then
        return
      end
      if ctx.codebase then
        if valid_win(S.editor) and vim.api.nvim_win_get_buf(S.editor) == ev.buf then
          S.cur_file = vim.fs.relpath(ctx.root, vim.api.nvim_buf_get_name(ev.buf))
          S.focus_target = nil
          map_buffer(ev.buf)
        end
        return
      end
      local layout = v.cur_layout
      local w = layout and layout.b
      if not (w and valid_win(w.id) and vim.api.nvim_win_get_buf(w.id) == ev.buf) then
        return
      end
      if browsed_path(layout) then
        S.browsing = true
        map_buffer(ev.buf)
      elseif S.browsing and w:is_file_open() then
        S.browsing = nil
        local session = S
        vim.schedule(function()
          if S == session and v.cur_layout == layout and not S.browsing then
            S.plain = false
            apply_plain()
          end
        end)
      end
      label_panes()
    end,
  })
  -- :edit unloads and clears a nofile buffer even with winfixbuf set.
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = S.augroup,
    buffer = S.buf,
    callback = function()
      if S and vim.api.nvim_buf_line_count(S.buf) == 1 then
        S.jump_to_description = S.step > 0
        render()
      end
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = S.augroup,
    pattern = {
      "CodeCompanionChatSubmitted", "CodeCompanionChatDone", "CodeCompanionChatStopped",
      "CodeCompanionChatCleared", "CodeCompanionChatClosed",
    },
    callback = function(ev)
      if not S or not S.cc or not ev.data or ev.data.bufnr ~= S.cc.bufnr then
        return
      end
      if ev.match == "CodeCompanionChatSubmitted" then
        -- Tool calls may resubmit within the same turn.
        S.cc_started = S.cc_started or vim.uv.hrtime()
        ensure_ticker()
      else
        S.cc_started = nil
      end
      label_chat()
    end,
  })
  S.restore_hints = lsp.hide_diff_hints(S.augroup, view)
  floats.attach(S, render, toggle_pane, M.toggle_zoom, function(step)
    if S and S.ctx == ctx and vim.api.nvim_get_current_win() == S.win
      and S.step_lines[vim.fn.line(".")] == step then
      follow_tour_link()
    end
  end)
  -- A definition jump can replace a diff buffer without a Diffview event.
  -- Keep pane controls available only while visiting that file in the review.
  vim.api.nvim_create_autocmd({ "BufEnter", "BufLeave" }, {
    group = S.augroup,
    callback = function(ev)
      local maps = S.mapped[ev.buf]
      if ev.event == "BufLeave" then
        if maps and maps.panes_only then
          unmap_buffer(ev.buf)
        end
        return
      end
      local layout, win = v and v.cur_layout, vim.api.nvim_get_current_win()
      if not maps and layout and ((layout.a and layout.a.id == win) or (layout.b and layout.b.id == win)) then
        map_buffer(ev.buf, false, true)
      end
    end,
  })
  local function refresh_review()
    render()
    if not S.update_scheduled then
      S.update_scheduled = true
      vim.schedule(function()
        if S and S.ctx == ctx then
          S.update_scheduled = nil
          local dv = view()
          if dv then
            dv:update_files()
          end
        end
      end)
    end
  end
  local function record_edit(file)
    ctx.edited = ctx.edited or {}
    ctx.edited[file] = true
    S.touched[file] = true
    local stat = vim.uv.fs_stat(ctx.root .. "/" .. file)
    if stat and stat.size > config.options.max_file_bytes and not ctx.skipped[file] then
      ctx.skipped[file] = true
      if v then table.insert(v.path_args, ":(exclude,literal)" .. file) end
    end
    -- A newer edit makes an in-flight refresh obsolete. Keep its paths
    -- until a replacement succeeds, without resending earlier turns.
    if S.job and S.job.refresh then
      S.job.handle.kill()
      S.job = nil
    end
    if not ctx.skipped[file] then
      S.refresh_files = S.refresh_files or {}
      if S.tour and S.tour.steps[S.step] and S.tour.steps[S.step].file == file then
        clear_highlight()
      end
      S.refresh_files[file] = true
      S.refresh_pending = true
    elseif S.refresh_files then
      S.refresh_files[file] = nil
      S.refresh_pending = next(S.refresh_files) ~= nil
    end
  end
  ctx.on_edit = function(files)
    if not S or S.ctx ~= ctx then return end
    git.stage(ctx, files)
    for _, file in ipairs(files) do record_edit(file) end
    refresh_review()
  end
  ctx.on_commit = function(files)
    S.refresh_pending = true
    for _, file in ipairs(files) do
      S.touched[file] = true
      S.refresh_files = S.refresh_files or {}
      S.refresh_files[file] = true
      if ctx.edited then
        ctx.edited[file] = nil
      end
    end
    if ctx.edited and not next(ctx.edited) then
      ctx.edited = nil
    end
    if S.job then
      S.job.handle.kill()
      S.job = nil
    end
    if S.cc then
      cc.set_tagged(S.cc, cc.CONTEXT_TAG, tour_mod.chat_context(ctx, S.tour))
    end
    refresh_review()
  end
  vim.api.nvim_create_autocmd("User", {
    group = S.augroup,
    pattern = {
      "CodeCompanionToolStarted", "CodeCompanionToolFinished",
      "CodeCompanionFileEdited", "CodeCompanionChatDone",
    },
    callback = function(ev)
      if not S or not S.cc or not ctx.worktree then
        return
      end
      local data = ev.data or {}
      if ev.match == "CodeCompanionFileEdited" then
        -- FileEdited identifies the target buffer, not the originating chat.
        if not data.path or vim.fs.abspath(data.path) ~= S.edit_target then
          return
        end
        local file = vim.fs.relpath(ctx.root, S.edit_target)
        S.edit_target = nil
        if not file then
          return
        end
        ctx.on_edit({ file })
      elseif data.bufnr == S.cc.bufnr then
        if ev.match == "CodeCompanionToolStarted" then
          if (data.tool == "edit_file" or data.tool == "create_file") and data.args and data.args.filepath then
            S.edit_target = vim.fs.abspath(data.args.filepath)
          end
        elseif ev.match == "CodeCompanionToolFinished" then
          S.edit_target = nil
        elseif S.refresh_pending and S.choice then
          S.refresh_pending = nil
          M.generate(S.choice, true)
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = S.augroup,
    pattern = "DiffviewDiffBufWinEnter",
    callback = function()
      local cv = view()
      if not cv or vim.api.nvim_get_current_tabpage() ~= S.tab then
        return
      end
      -- Diffview attaches its own maps (e.g. <leader>e) to both panes, sometimes after this
      -- event and again whenever a file is revisited, so map every pane once it has settled.
      vim.schedule(function()
        local lv = view()
        for _, w in ipairs(lv and lv.cur_layout and lv.cur_layout.windows or {}) do
          if w.file and w.file.bufnr then
            pcall(map_buffer, w.file.bufnr, true)
          end
        end
      end)
      local path = cv.cur_entry and cv.cur_entry.path
      if path and path ~= S.cur_file then
        S.cur_file = path
        S.focus_target = nil
        S.showing_before = false
        render()
        local f = S.tour and S.tour.files[path]
        if config.options.auto_explain and S.tour and not (f and f.purpose and f.terms) then
          M.explain_file(path, true)
        end
        reveal_in_explorer()
      end
      if S.zoom and not vim.api.nvim_win_is_valid(S.zoom.win) then
        S.zoom = nil -- diffview rebuilt the windows; the zoom went with them
        floats.refresh(S)
      end
      vim.schedule(function()
        style_diff(view())
      end)
      if S.plain then
        -- Diffview turns diff mode back on for each file it opens.
        local session = S
        vim.schedule(function()
          if S == session and S.plain then
            apply_plain()
          end
        end)
      end
      label_panes()
    end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = S.augroup,
    pattern = "DiffviewViewClosed",
    callback = function()
      if S and not vim.api.nvim_tabpage_is_valid(S.tab) then
        M._teardown()
      end
    end,
  })
  vim.api.nvim_create_autocmd("TabClosed", {
    group = S.augroup,
    callback = function()
      if S and not vim.api.nvim_tabpage_is_valid(S.tab) then
        M._teardown()
      end
    end,
  })

  -- Explicit choice from the launcher wins; it's also used for questions.
  if opts.provider and opts.model then
    S.choice = { provider = opts.provider, model = opts.model, thinking = opts.thinking }
    if not providers.get(opts.provider) then
      S.error = "unknown provider " .. opts.provider
      S.choice = nil
    end
  end

  S.tour = ready
  if ready and stale then
    S.stale = ready.head_sha
  end
  if opts.tour_file and ready_err then
    S.error = ready_err
  end

  render()
  if S.tour then
    if not config.options.overview_on_start then
      explorer_on_start()
    end
    S.choice = S.choice or picker.last()
    ensure_cc()
    local session = S
    vim.schedule(function()
      if S == session then
        start_steps()
      end
    end)
  elseif S.choice then
    M.generate(S.choice)
    explorer_on_start()
  else
    -- Both Diffview's initial layout and the explorer can dismiss a floating
    -- picker. Keep the entire provider/model/thinking sequence between them.
    local session = S
    local function choose()
      if S ~= session or S.choice then
        return
      end
      picker.choose({}, function(c, err)
        if S ~= session then
          return
        end
        if c then
          M.generate(c)
        else
          S.error = err or "No model chosen."
          render()
        end
        explorer_on_start()
      end)
    end
    when_file_shown(nil, choose, 60, choose)
  end
end

-- Exposed for tests.
function M._state()
  return S
end

return M
