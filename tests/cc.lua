-- Headless check of the CodeCompanion chat pane. Run via tests/run.sh.
-- Nothing is sent to a model: it checks the wiring, the context and the pane handling.
local plugin = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(vim.env.PR_TOUR_DIFFVIEW)
vim.opt.rtp:prepend(vim.env.PR_TOUR_PLENARY)
vim.opt.rtp:prepend(vim.env.PR_TOUR_CODECOMPANION)
vim.opt.rtp:prepend(plugin)
vim.cmd("runtime plugin/pr_tour.lua")
require("diffview").setup({})
require("codecompanion").setup({})

local failures = 0
local function check(cond, msg)
  if cond then
    io.stdout:write("ok   " .. msg .. "\n")
  else
    failures = failures + 1
    io.stdout:write("FAIL " .. msg .. "\n")
  end
end
local function wait(cond, ms)
  return vim.wait(ms or 5000, cond, 20)
end

vim.cmd.cd(vim.env.PR_TOUR_TEST_REPO)
local head = vim.trim(vim.fn.system({ "git", "rev-parse", "HEAD" }))
local tour_file = vim.fn.tempname() .. ".json"
vim.fn.writefile({
  vim.json.encode({
    head_sha = head,
    gist = "User lookups are now remembered for a while.",
    summary = "Adds a TTL cache in front of user lookups.",
    steps = {
      { title = "Start here: expiring entries", file = "src/cache.ts", line = 3 },
      { title = "Reads go through the cache", file = "src/api.ts", line = 4 },
    },
  }),
}, tour_file)

require("pr_tour").setup({ auto_explain = false, chat = "auto",
  bruno_dir = vim.fn.tempname(), bruno_read_collections = {"Example API"},
  providers = {
    {name="claude-work", label="Claude (Work)", kind="claude", base_url="http://work.test:8000"},
    {name="claude-pool", kind="claude", base_url="http://proxy.test:8001"},
    {name="claude-personal", kind="claude", base_url="http://proxy.test:8002"},
    {name="codex", kind="codex", base_url="http://work.test:8003/v1"},
    {name="gemini", kind="gemini", base_url="http://proxy.test:8004"},
    {name="compatible", kind="pi", base_url="http://proxy.test:8005/v1"},
  } })
local session = require("pr_tour.session")
do
  local start, select, system = session.start, vim.ui.select, vim.system
  local result, selected, items, pending
  local windows = #vim.api.nvim_list_wins()
  vim.ui.select = function(menu, _, cb) items, selected = menu, cb end
  vim.system = function() error("unexpected network or git lookup") end
  session.start = function(opts)
    result = opts
    check(#vim.api.nvim_list_wins() == windows + 1, "loading indicator visible during startup")
  end
  vim.cmd("Tour")
  check(not result and vim.deep_equal(items, {"PR tour", "Repository tour"}), "mode picker precedes lookup")
  selected(nil, nil)
  check(not result and #vim.api.nvim_list_wins() == windows, "cancel leaves editor untouched")
  vim.cmd("Tour")
  local stale = selected
  vim.cmd("Tour")
  stale(items[1], 1)
  check(not result, "late picker response ignored")
  selected(items[2], 2)
  check(result.codebase and #vim.api.nvim_list_wins() == windows, "repository mode closes loader")
  vim.cmd("Tour")
  selected(items[1], 1)
  check(not result.codebase, "PR mode selected")
  selected = nil
  vim.cmd("Tour codebase")
  check(result.codebase and not selected, "explicit repository mode skips picker")
  vim.cmd("Tour pr")
  check(not result.codebase and not selected, "explicit PR mode skips picker")
  vim.cmd("Tour 42")
  check(result.pr == "42" and not selected, "number skips picker")
  vim.system = function(_, _, cb) pending = cb; return { kill = function() end } end
  session.start = function(_, network)
    local ok, out = network({"gh"}, vim.fn.getcwd())
    result = ok and out
  end
  result = nil
  vim.cmd("Tour pr")
  check(not result and #vim.api.nvim_list_wins() == windows + 1, "network wait yields with loader visible")
  pending({code=0,stdout="done"})
  check(wait(function() return result == "done" end) and #vim.api.nvim_list_wins() == windows,
    "network completion resumes and removes loader")
  vim.cmd("Tour pr")
  local late = pending
  vim.cmd("Tour")
  late({code=0,stdout="stale"})
  vim.wait(20)
  check(result == "done" and #vim.api.nvim_list_wins() == windows, "superseded network request ignored")
  session.start, vim.ui.select, vim.system = start, select, system
end
session.start({ tour_file = tour_file, provider = "claude-pool", model = "claude-sonnet-5-5" })
local S = session._state()
local function key(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "x", false)
end
local review = require("diffview.lib").get_current_view()
check(wait(function() return S.overview and vim.api.nvim_get_current_win() == S.overview end),
  "imported tour opens on the overview")
key("<CR>")
assert(wait(function()
  return S.step_row and review.cur_entry and review.cur_layout:is_files_loaded()
    and vim.api.nvim_get_current_win() == review.cur_layout.b.id
end))
check(not S.floating and S.win and not S.chat_win, "bottom panel starts open on Tour")
local right = review.cur_layout.b.id
local normal_width = vim.api.nvim_win_get_width(right)
local panel_height = vim.api.nvim_win_get_height(S.win)
session.toggle_zoom()
local zoom_width = vim.api.nvim_win_get_width(right)
key("<C-j>")
check(S.zoom and vim.api.nvim_get_current_win() == S.win and vim.api.nvim_win_get_height(S.win) == panel_height
  and vim.api.nvim_win_get_width(right) == zoom_width, "Ctrl-J expands a zoomed-away panel")
local path_row = S.step_row + 1
vim.api.nvim_win_set_cursor(S.win, { path_row, 2 })
key("<CR>")
check(wait(function() return S.preview and S.preview.match end) and S.zoom
  and vim.api.nvim_get_current_win() == S.win and vim.api.nvim_win_get_cursor(S.win)[1] == path_row,
  "step path previews from the docked tour without losing zoom or focus")
key("<Tab>")
check(not S.preview, "switching to chat clears the code preview")
check(S.zoom and S.chat_win and vim.api.nvim_get_current_win() == S.chat_win
  and vim.api.nvim_win_get_width(right) == zoom_width, "Tab keeps the diff zoomed")
key("<Tab>")
key("<C-k>")
check(S.zoom and not S.win and vim.api.nvim_get_current_win() == right
  and vim.api.nvim_win_get_width(right) == zoom_width, "Ctrl-K returns to the zoomed diff")
key("<C-j>")
check(S.zoom and S.win and vim.api.nvim_get_current_win() == S.win
  and vim.api.nvim_win_get_height(S.win) == panel_height and vim.api.nvim_win_get_width(right) == zoom_width,
  "Ctrl-J opens a closed panel while zoomed")
key("<C-k>")
if S.zoom then session.toggle_zoom() end
check(vim.api.nvim_win_get_width(right) == normal_width, "restore zoom after changing panel visibility")
local left = review.cur_layout.a.id
vim.cmd("topleft 12vnew")
local explorer = vim.api.nvim_get_current_win()
vim.bo.filetype = "snacks_picker_list"
vim.api.nvim_set_current_win(left)
local height = vim.api.nvim_win_get_height(left)
session.toggle_width()
local wide = vim.api.nvim_win_get_width(left)
key("<C-j>")
key("<Tab>")
key("<C-k>")
check(S.zoom and S.zoom.width and vim.api.nvim_get_current_win() == left
  and vim.api.nvim_win_get_width(explorer) == 12 and vim.api.nvim_win_get_width(left) == wide, "wide diff survives opening and closing chat")
if S.zoom then session.toggle_width() end
session.toggle_tour()
vim.api.nvim_set_current_win(left)
session.toggle_zoom()
session.toggle_tour()
check(S.zoom and S.win and vim.api.nvim_win_get_height(S.win) == panel_height,
  "tour shortcut reveals the panel while zoomed")
key("<C-j>")
key("<C-k>")
session.toggle_zoom()
key("<C-j>")
local panel = S.win
check(vim.api.nvim_win_is_valid(explorer), "opening the panel keeps the explorer in place")
check(panel and vim.api.nvim_get_current_win() == panel and not S.chat_win
  and vim.api.nvim_win_get_height(panel) == math.floor(vim.o.lines * 0.3), "Ctrl-J opens tour at 30 percent")
key("<Tab>")
check(S and S.cc ~= nil, "CodeCompanion chat started")
check(not S.win and S.chat_win == panel and vim.api.nvim_get_current_win() == panel,
  "Tab switches to chat in the same split")
local initial_messages = vim.deepcopy(S.cc.messages)
local draft_line = vim.api.nvim_buf_line_count(S.cc.bufnr)
vim.api.nvim_buf_set_lines(S.cc.bufnr, -2, -1, false, { "draft" })
do
  local chat = S.cc
  local function fire(event)
    vim.api.nvim_exec_autocmds("User", { pattern = "CodeCompanionChat" .. event, data = { bufnr = chat.bufnr } })
  end
  fire("Submitted")
  key("<Tab>")
  check(S.win == panel and not S.chat_win, "Tab switches back to tour")
  check(wait(function() return not S.timer end, 500) and S.cc_started, "hidden chat pauses spinner without ending turn")
  local cursor = vim.api.nvim_win_get_cursor(panel)
  local get_cursor, probes = vim.api.nvim_win_get_cursor, 0
  vim.api.nvim_win_get_cursor = function(win)
    if win == panel then probes = probes + 1 end
    return get_cursor(win)
  end
  for _ = 1, 200 do
    chat.builder:_write({ lines = { "x" }, role_changed = false })
  end
  vim.api.nvim_win_get_cursor = get_cursor
  check(probes == 0 and vim.deep_equal(cursor, get_cursor(panel)), "hidden stream cursor probes: " .. probes)
  key("<Tab>")
  check(S.timer and vim.wo[panel].winbar:find("Thinking", 1, true)
    and vim.api.nvim_get_current_line():find(string.rep("x", 200), 1, true), "reopens on background reply with spinner")
  chat.ui:unlock_buf()
  vim.api.nvim_buf_set_lines(chat.bufnr, -2, -1, false, { "draft" })
  key("<C-k>")
  check(wait(function() return not S.timer end, 500), "collapsed chat pauses spinner")
  fire("Done")
  check(not S.cc_started and not S.timer, "hidden chat finishes without restarting spinner")
end
check(not S.chat_win and not S.win and vim.api.nvim_get_current_win() == left
  and vim.api.nvim_win_get_height(left) == height, "Ctrl-K restores the original side and height")
key("<C-j>")
check(S.chat_win and vim.api.nvim_get_current_win() == S.chat_win
  and vim.api.nvim_buf_get_lines(S.cc.bufnr, draft_line - 1, draft_line, false)[1] == "draft",
  "Ctrl-J reopens the last tab with the draft")
vim.api.nvim_buf_set_lines(S.cc.bufnr, -2, -1, false, { "" })
key("<C-k>")
if vim.api.nvim_win_is_valid(explorer) then
  vim.api.nvim_win_close(explorer, true)
end
vim.api.nvim_set_current_win(review.cur_layout.b.id)
session.toggle_floating()
require("pr_tour.config").options.floating = true
require("pr_tour.config").options.auto_explain = true
local chat = S.cc
check(vim.api.nvim_win_get_buf(S.chat_win) == chat.bufnr, "chat shown in its floating window")
check(vim.bo[chat.bufnr].filetype == "codecompanion", "it is a CodeCompanion buffer")
local pool = require("pr_tour.providers").get("claude-pool")
check(chat.adapter.url == pool.base_url .. "/v1/messages", "adapter goes through cli-proxy")
check(chat.adapter.schema.model.default == "claude-sonnet-5-5", "chosen model used")
local choices = chat.adapter.schema.model.choices(chat.adapter)
check(vim.tbl_count(choices) == 1 and choices["claude-sonnet-5-5"], "model list is fixed, not fetched from the provider")
local hosts = {
  ["claude-work"] = "work",
  codex = "work",
  ["claude-personal"] = "proxy",
  gemini = "proxy",
  compatible = "proxy",
}
for name, host in pairs(hosts) do
  local a = require("pr_tour.cc").adapter({ provider = name, model = "m" })
  local url = a.url:gsub("%${url}", a.env and a.env.url or "")
  check(vim.startswith(url, "http://" .. host .. ".test:"), name .. " uses its proxy")
end

-- A truncated edit is rejected by the executor. Replaying its error must still work.
local broken = { id = "bad", ["function"] = { name = "edit_file", arguments = [[{"path":]] } }
local valid = { id = "ok", ["function"] = { name = "edit_file", arguments = [[{"path":"test"}]] } }
local history = {
  { role = "assistant", tools = { calls = { valid, broken } } },
  { role = "tool", content = "Invalid arguments", tools = { call_id = "bad", is_error = true } },
}
local replay = chat.adapter.handlers.form_messages(chat.adapter, history).messages
check(replay[1].content[1].input.path == "test" and vim.tbl_isempty(replay[1].content[2].input)
  and replay[2].content[1].tool_use_id == "bad" and broken["function"].arguments == [[{"path":]],
  "replay keeps valid edits and the failed call without changing execution arguments")
check(chat.settings.max_tokens == 16384, "Claude has room for larger edits")

local in_use = chat.tool_registry.in_use
check(#chat.context_items > 0 and not table.concat(vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false), "\n"):find("Context:", 1, true),
  "context goes to the model but isn't listed in the chat")
check(in_use.read_file and in_use.pr_file_search and in_use.grep_search, "chat can read and search the repo")
check(in_use.edit_file and in_use.create_file and in_use.pr_file_change and in_use.pr_run, "chat can edit the review checkout")
check(in_use.pr_commit, "chat can commit locally")
check(in_use.pr_git and in_use.pr_git_change, "Git inspection and approved operations available")
check(in_use.pr_push, "chat can push later")
check(not in_use.run_command and not in_use.overwrite_file and not in_use.delete_file,
  "uses review-aware tools for commands and deletion")
check(require("codecompanion.interactions.chat.tools.approvals"):get_mode(chat.bufnr) == "auto", "read-only tools run without asking")

-- PR tools: only for GitHub PRs; posting always asks.
local prt = require("pr_tour.pr_tools")
check(not in_use.pr_comment, "no PR tools when the review isn't a GitHub PR")
local saved_ctx = prt.ctx
do
  local tool = require("codecompanion.config").interactions.chat.tools.pr_file_search.callback()
  local result, job
  local args = { query = "src/*.ts", max_results = 2 }
  local reply = tool.cmds[1](chat.tools, args, {
    register_job = function(proc) job = proc end,
    output_cb = function(r) result = r end,
  })
  check(job and not reply and not result, "file search runs asynchronously with a cancellable job")
  check(wait(function() return result ~= nil end) and result.status == "success"
    and #result.data == 2 and vim.startswith(result.data[1], saved_ctx.root .. "/src/"),
    "file search returns limited matches from the review checkout")
  check(require("codecompanion.interactions.chat.tools.builtin.file_search").name == "file_search",
    "regular CodeCompanion file search is unchanged")
end
do
  local tool = require("codecompanion.config").interactions.chat.tools.pr_test.callback()
  check(in_use.pr_test and not tool.opts.require_approval_before, "tests run without approval")
  local function run(args)
    local result
    tool.cmds[1](nil, args, { output_cb = function(r) result = r end })
    assert(wait(function() return result ~= nil end))
    return result
  end
  local args = { argv = { "node", "--test", "sample.test.js" }, directory = "src" }
  local prompt = tool.output.prompt({ args = args })
  check(prompt:find(saved_ctx.root .. "/src", 1, true) and prompt:find("sample.test.js", 1, true),
    "test command and package directory shown before execution")
  local sample = saved_ctx.root .. "/src/sample.test.js"
  vim.fn.writefile({ "require('node:assert').equal(1, 1)" }, sample)
  check(run(args).status == "success", "test command runs in the requested package")
  vim.fn.writefile({ "throw Error('test failed')" }, sample)
  local failed = run(args)
  check(failed.status == "error" and failed.data:find("test failed", 1, true), "failed tests return diagnostics")
  os.remove(sample)
  check(run({ argv = { "git", "status" } }).status == "error", "non-test command refused")
  args.directory = ".."
  check(run(args).data:find("inside the review checkout", 1, true), "test command cannot escape checkout")
end
prt.ctx = vim.tbl_extend("force", saved_ctx, { number = 42, url = "https://github.com/acme/shop/pull/42", head_sha = "abc123" })
if vim.fn.executable("gh") == 1 then
  local names = require("pr_tour.cc").tools()
  check(vim.tbl_contains(names, "pr_comments") and vim.tbl_contains(names, "pr_comment"), "GitHub PR gets the PR tools")
  local cfg = require("codecompanion.config").interactions.chat.tools
  local tool = cfg.pr_comment.callback()
  check(not tool.opts.require_approval_before, "requested comments do not prompt")
  check(cfg.pr_comments.callback().kind == "read" and not cfg.pr_comments.callback().opts, "reading comments doesn't ask")
end
local path, body = prt.request({ body = "Nit: rename", path = "src/a.ts", line = 9, start_line = 7 })
check(path == "repos/acme/shop/pulls/42/comments" and body.commit_id == "abc123" and body.side == "RIGHT"
  and body.line == 9 and body.start_line == 7 and body.start_side == "RIGHT", "line comment request")
for _, t in ipairs({ prt.comments_tool, prt.comment_tool }) do
  local props = vim.json.encode(t.schema["function"].parameters.properties)
  check(props:sub(1, 1) == "{", t.name .. " parameters encode as a JSON object")
end
path, body = prt.request({ body = "Agreed", reply_to = 77 })
check(path == "repos/acme/shop/pulls/42/comments/77/replies" and body.body == "Agreed", "reply request")
path, body = prt.request({ body = "LGTM overall" })
check(path == "repos/acme/shop/issues/42/comments" and body.body == "LGTM overall", "conversation comment request")
check(prt.describe({ body = "x", path = "src/a.ts", line = 9, side = "old" }) == "Post a comment on PR #42 on `src/a.ts:9` (old side)",
  "approval prompt says where it posts")
local prompt = prt.comment_tool.output.prompt({ args = { body = "line one\nline two" } })
check(prompt:find("> line one\n> line two", 1, true) ~= nil, "approval prompt quotes the exact text")
-- Committing: only the named files, on request; pushes to the PR branch, never forced.
do
  local cfg = require("codecompanion.config").interactions.chat.tools
  local tool = cfg.pr_commit.callback()
  check(not tool.opts.require_approval_before({args={push=false}}) and tool.opts.require_approval_before({args={push=true}})
    and cfg.pr_push.opts.protect, "only commits with push require approval")
  check(vim.json.encode(tool.schema["function"].parameters.properties):sub(1, 1) == "{", "pr_commit parameters encode as a JSON object")
  prt.ctx = vim.tbl_extend("force", saved_ctx, { cross_repo = true })
  check(not prt.can_commit() and not vim.tbl_contains(require("pr_tour.cc").tools(), "pr_commit"), "no pushing to a fork's PR")
  prt.ctx = vim.tbl_extend("force", saved_ctx, { worktree = false })
  for _, name in ipairs(require("pr_tour.cc").EDIT_TOOLS) do
    check(not vim.tbl_contains(require("pr_tour.cc").tools(), name), "no read-only checkout tool " .. name)
  end
  prt.ctx = saved_ctx
  local root = saved_ctx.root
  -- A bare origin to push to.
  local origin = root .. "/.xdg-data/origin.git"
  vim.system({ "git", "init", "-q", "--bare", origin }):wait()
  vim.system({ "git", "remote", "add", "origin", origin }, { cwd = root }):wait()
  local push_url = vim.system({ "git", "remote", "get-url", "--push", "origin" },
    { cwd = root, env = require("pr_tour.git").command_env(), text = true }):wait()
  check(vim.startswith(push_url.stdout, "pr-tour-blocked://"), "commands cannot push through the default Git URL")
  local f = io.open(root .. "/src/api.ts", "a")
  f:write("// tweak\n")
  f:close()
  f = io.open(root .. "/src/other.ts", "w")
  f:write("// unrelated work in progress\n")
  f:close()
  local rejected
  tool.cmds[1](nil, { message = "Bad paths", files = { "src/api.ts", "src" } },
    { output_cb = function(r) rejected = r end })
  check(wait(function() return rejected end) and rejected.status == "error", "rejects directory commits")
  local result
  tool.args = { message = "Tweak api", push = true, files = { root .. "/src/api.ts" } }
  tool.output.prompt(tool)
  tool.cmds[1]({tool=tool}, tool.args, { output_cb = function(r)
    result = r
  end })
  check(wait(function()
    return result ~= nil
  end) and result.status == "success", "commit and push succeed: " .. vim.inspect(result and result.data))
  local log = vim.system({ "git", "log", "-1", "--format=%s", "--name-only", saved_ctx.head_ref }, { cwd = origin, text = true }):wait().stdout
  check(log:find("Tweak api", 1, true) and log:find("src/api.ts", 1, true) and not log:find("other.ts", 1, true),
    "pushed commit has only the named file")
  check(prt.ctx.head_sha == vim.trim(vim.system({ "git", "rev-parse", "HEAD" }, { cwd = root, text = true }):wait().stdout),
    "new comments attach to the new head")
  local published = saved_ctx.head_sha
  vim.fn.writefile({ "// follow-up" }, root .. "/src/api.ts", "a")
  result = nil
  tool.cmds[1](nil, { message = "Follow up", files = { "src/api.ts" } },
    { output_cb = function(r) result = r end })
  check(wait(function() return result end) and result.status == "success"
    and saved_ctx.head_sha ~= published and saved_ctx.pushed_sha == published,
    "commit alone leaves the published head unchanged")
  local function request_push(name, args)
    local call = { id = name .. "_confirmation", type = "function",
      ["function"] = { name = name, arguments = vim.json.encode(args) } }
    local sent = false
    function chat:_submit_http() sent = true end
    chat:add_message({ role = "llm", tool_calls = {call} }, { visible = false })
    chat.tools:execute(chat, {call})
    assert(wait(function() return chat._prt_approval end), name .. " approval missing")
    local accept = vim.api.nvim_buf_call(chat.bufnr, function() return vim.fn.maparg("g2", "n", false, true) end)
    accept.callback()
    assert(wait(function() return sent end), name .. " result missing")
    return chat.tool_calls.http[call.id].output
  end
  check(request_push("pr_push", vim.empty_dict()):find("pushed", 1, true)
    and saved_ctx.pushed_sha == saved_ctx.head_sha, "later push requests fresh approval")
  check(request_push("pr_git_change", {action="push"}):find("Pushed", 1, true),
    "Git push requests separate approval")
  os.remove(root .. "/src/other.ts")
end
prt.ctx = saved_ctx

local function tagged(tag)
  for _, m in ipairs(chat.messages) do
    if m._meta and m._meta.tag == tag then
      return m
    end
  end
end
local ctxmsg = tagged("pr_tour_context")
check(ctxmsg and ctxmsg.role == "system" and ctxmsg.content:find("remembered for a while", 1, true)
  and ctxmsg.content:find("Start here: expiring entries", 1, true), "review context given to the chat")

-- Ask from a diff line: the chat gets the reference and the focus.
check(wait(function()
  local v = require("diffview.lib").get_current_view()
  return v and v.cur_entry and v.cur_entry.path == "src/cache.ts" and v.cur_layout:is_files_loaded()
    and vim.api.nvim_get_current_win() == v.cur_layout.b.id and vim.api.nvim_win_get_cursor(0)[1] == 3
end), "on step 1")
local v = require("diffview.lib").get_current_view()
vim.api.nvim_set_current_win(v.cur_layout.b.id)
local function press(keys, target, msg)
  vim.api.nvim_feedkeys(vim.keycode(keys), "x", false)
  check(vim.api.nvim_get_current_win() == target, msg)
end
press("<C-j>", S.win, "Ctrl-J enters the floating tour from after")
press("<C-h>", S.chat_win, "Ctrl-H moves from tour to CodeCompanion")
press("<C-k>", v.cur_layout.a.id, "Ctrl-K moves from chat to before")
press("<C-j>", S.chat_win, "Ctrl-J enters chat from before")
press("<C-l>", S.win, "Ctrl-L moves from chat to tour")
press("<C-w>k", v.cur_layout.b.id, "Ctrl-W k returns to after")
press("<C-w>j", S.win, "Ctrl-W j enters the tour")
press("<C-h>", S.chat_win, "chat is focused")
vim.api.nvim_set_current_win(v.cur_layout.b.id)
press("<C-c>", S.chat_win, "Ctrl-C returns to the last focused float")
vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "x", false)
check(
  not S.chat_win and vim.api.nvim_buf_is_valid(chat.bufnr),
  "Esc hides chat without deleting it"
)
session.toggle_chat()
vim.api.nvim_set_current_win(v.cur_layout.b.id)
vim.api.nvim_win_set_cursor(0, { 2, 0 })
session.toggle_zoom()
check(vim.api.nvim_win_get_config(S.chat_win).hide and not vim.api.nvim_win_get_config(S.chat_win).focusable,
  "zoomed diff excludes hidden chat from window navigation")
session.pane_click(1, 1, "l")
check(S.chat_win and not vim.api.nvim_win_get_config(S.chat_win).hide
  and vim.api.nvim_get_current_win() == S.chat_win, "chat button reveals and focuses zoom-hidden chat")
vim.api.nvim_set_current_win(v.cur_layout.b.id)
session.toggle_zoom()
session.ask()
check(wait(function()
  return vim.api.nvim_get_current_win() == S.chat_win
end), "ask moves into the chat")
local chat_cfg = vim.api.nvim_win_get_config(S.chat_win)
check(not S.zoom and not chat_cfg.hide and chat_cfg.focusable and chat_cfg.zindex > vim.api.nvim_win_get_config(S.win).zindex,
  "ask reveals chat above the tour even from a zoomed diff")
vim.cmd("stopinsert")
local last = vim.api.nvim_buf_get_lines(chat.bufnr, -2, -1, false)[1]
check(last:find("About `src/cache.ts:2`: ", 1, true) == 1, "prompt prefilled with the line reference")

local png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII="
do
  local system, executable = vim.system, vim.fn.executable
  local offered = "image/png\n"
  vim.fn.executable = function(name)
    if name == "wl-paste" then return 1 end
    return executable(name)
  end
  vim.system = function(cmd, opts, cb)
    if cmd[1] ~= "wl-paste" then return system(cmd, opts, cb) end
    cb({code=0, stdout=cmd[2] == "--list-types" and offered or vim.base64.decode(png)})
  end
  key("i<C-v><Esc>")
  check(wait(function() return not chat._prt_pasting end), "clipboard paste completes")
  vim.fn.maparg("<leader>ri", "n", false, true).callback()
  check(wait(function() return not chat._prt_pasting end) and #chat.prompt:get_context() == 2,
    "second clipboard image keeps both attachments")
  key("<C-v>")
  check(wait(function() return not chat._prt_pasting end) and #chat.prompt:get_context() == 3
    and vim.fn.mode() == "n", "normal Ctrl-V attaches a screenshot without entering Visual Block")
  offered = "text/plain\n"
  key("<C-v>")
  check(wait(function() return not chat._prt_pasting end) and vim.fn.mode() == vim.keycode("<C-v>"),
    "normal Ctrl-V keeps Visual Block for text")
  key("<Esc>")
  vim.system, vim.fn.executable = system, executable
  local draft = table.concat(vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false), "\n")
  check(draft:find("clipboard-1.png",1,true) and draft:find(last,1,true) and not draft:find(png,1,true),
    "clipboard image label preserves draft and hides binary data")
end

-- Capture the actual submission before HTTP, including the adapter’s tool conversion.
local submitted, codex_tools = {}, {}
function chat:_submit_http(payload)
  -- HTTP setup runs after chat submission and can disable registered tools.
  local codex = require("pr_tour.cc").adapter({ provider = "codex", model = "gpt-6.3-astra" })
  require("codecompanion.adapters").call_handler(codex, "setup")
  local request = require("codecompanion.http").merge_body(codex, vim.deepcopy(payload))
  check(vim.json.encode(request):find("data:image/png;base64," .. png, 1, true), "Codex receives clipboard image")
  local claude = require("pr_tour.cc").adapter({provider="claude-pool",model="claude-sonnet-5-5"})
  claude.parameters = {}
  require("codecompanion.adapters").call_handler(claude, "setup")
  local anthropic = require("codecompanion.http").merge_body(claude, vim.deepcopy(payload))
  check(vim.json.encode(anthropic):find(png,1,true) and vim.json.encode(anthropic):find("image/png",1,true),
    "Claude receives clipboard image")
  for _, tool in ipairs(request.tools or {}) do
    codex_tools[tool.name] = true
  end
  local body = self.adapter.handlers.form_tools(self.adapter, payload.tools)
  for _, tool in ipairs(body.tools) do
    submitted[tool.name] = true
  end
end
chat:submit()
check(vim.wo[S.chat_win].winbar:find("Thinking…", 1, true), "submitting starts thinking status")
local function busy_line()
  local ns = vim.api.nvim_get_namespaces().pr_tour_chat_busy
  local marks = vim.api.nvim_buf_get_extmarks(chat.bufnr, ns, 0, -1, { details = true })
  local lines = marks[1] and marks[1][4].virt_lines
  return lines and lines[#lines][1][1] or nil
end
check((busy_line() or ""):find("Thinking…", 1, true), "thinking shown in the chat under the last line")
vim.api.nvim_exec_autocmds("User", { pattern = "CodeCompanionChatDone", data = { bufnr = chat.bufnr } })
check(busy_line() == nil, "thinking line cleared when the answer is done")
chat:restore()
check(codex_tools.edit_file and codex_tools.create_file and codex_tools.pr_commit and codex_tools.pr_push,
  "Codex request includes edit, create, commit and push after adapter setup")
check(submitted.grep_search and submitted.pr_file_search and submitted.pr_web_search and codex_tools.pr_web_search, "hidden search tools sent on submit")
local focus = tagged("pr_tour_focus")
check(focus and focus.content:find("src/cache.ts, line 2", 1, true) and focus.content:find("```diff", 1, true),
  "each question carries the file, line and diff")

-- <leader>rr appends the reference and attaches the code.
vim.api.nvim_set_current_win(v.cur_layout.b.id)
vim.api.nvim_win_set_cursor(0, { 5, 0 })
session.ref_to_chat(false)
check(wait(function()
  return vim.api.nvim_buf_get_lines(chat.bufnr, -2, -1, false)[1]:find("`src/cache.ts:5`", 1, true) ~= nil
end) and vim.api.nvim_get_current_win() == v.cur_layout.b.id, "reference appended to the prompt, cursor stays")
local attached = false
for _, m in ipairs(chat.messages) do
  if m.content and m.content:find("Code at src/cache.ts:5", 1, true) then
    attached = true
  end
end
check(attached, "referenced code attached as context")
local draft = vim.api.nvim_buf_get_lines(chat.bufnr, -2, -1, false)[1]
session.toggle_floating()
session.toggle_floating()
check(vim.wo[S.chat_win].winblend == 20, "CodeCompanion keeps floating transparency")
check(vim.api.nvim_win_get_config(S.chat_win).relative == "editor" and chat.ui.winnr == S.chat_win
  and vim.api.nvim_buf_get_lines(chat.bufnr, -2, -1, false)[1] == draft,
  "docking and floating preserve the CodeCompanion draft and window association")

-- Reset recovers moved, minimized and docked panes in the same review.
local initial = vim.api.nvim_win_get_config(S.chat_win)
S.boxes.chat_win = { width = 24, height = 6, row = 1, col = 2 }
require("pr_tour.floats").refresh(S)
session.toggle_chat()
session.toggle_floating()
vim.api.nvim_set_current_win(S.win)
session.toggle_zoom()
vim.api.nvim_feedkeys((vim.g.mapleader or "\\") .. "rz", "x", false)
local restored = S.chat_win and vim.api.nvim_win_get_config(S.chat_win)
check(restored and not S.zoom and S.floating and restored.width == initial.width
  and restored.height == initial.height and restored.row == initial.row and restored.col == initial.col
  and vim.api.nvim_get_current_win() == S.win, "reset shortcut restores pane geometry and focus")
session.toggle_diff_only()
vim.cmd("PrTourReset")
check(S.win and S.chat_win and not S.diff_only and S.cc == chat and chat.ui.winnr == S.chat_win
  and vim.api.nvim_buf_get_lines(chat.bufnr, -2, -1, false)[1] == draft,
  "reset command restores both hidden panes and preserves the draft")

-- Hide and show keeps the same conversation.
vim.api.nvim_set_current_win(v.cur_layout.b.id)
session.toggle_chat()
check(S.chat_win == nil and vim.api.nvim_buf_is_valid(chat.bufnr), "chat pane hidden, conversation kept")
session.toggle_chat()
check(S.chat_win and vim.api.nvim_win_get_buf(S.chat_win) == chat.bufnr, "chat pane back with the same chat")
local pos = vim.api.nvim_win_get_position
check(pos(S.chat_win)[2] < pos(S.win)[2], "chat still bottom left")

-- Follow a reply link to a file already in the diff. Ctrl-O returns to the
-- chat input without moving the underlying code or changing tabs.
do
  vim.api.nvim_set_current_win(S.chat_win)
  local row = vim.api.nvim_buf_line_count(chat.bufnr)
  local header = chat.header_line
  vim.api.nvim_buf_set_lines(chat.bufnr, row, row, false, {
    "## CodeCompanion (Fake)", "", "See [the cache](src/cache.ts#L5) or `src/api.ts:4`.", "", "## Me", "",
  })
  chat.header_line = row + 5
  local layout = vim.fn.winlayout()
  local code = vim.api.nvim_win_get_cursor(v.cur_layout.b.id)
  for _, link in ipairs({ { 7, "cache.ts", 5 }, { 40, "api.ts", 4 } }) do
    local cursor = { row + 3, link[1] }
    vim.api.nvim_win_set_cursor(S.chat_win, cursor)
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "mx", false)
    local win = vim.api.nvim_get_current_win()
    check(vim.api.nvim_win_get_config(win).relative == "editor"
      and vim.fs.basename(vim.api.nvim_buf_get_name(0)) == link[2] and vim.fn.line(".") == link[3],
      "Enter follows the chat link to " .. link[2])
    if win ~= S.chat_win then
      vim.api.nvim_feedkeys(vim.keycode("<C-o>"), "mx", false)
      check(wait(function() return vim.api.nvim_get_current_win() == S.chat_win end, 500)
        and not vim.api.nvim_win_is_valid(win) and vim.fn.line(".") == vim.api.nvim_buf_line_count(chat.bufnr)
        and vim.deep_equal(layout, vim.fn.winlayout()) and vim.deep_equal(code, vim.api.nvim_win_get_cursor(v.cur_layout.b.id)),
        "Ctrl-O returns to the bottom of chat with the original panes")
    end
  end
  vim.api.nvim_buf_set_lines(chat.bufnr, row, -1, false, {})
  chat.header_line = header
end

-- Only this chat's turn should animate the header, even on read-only PRs.
do
  local function fire(name, buf)
    vim.api.nvim_exec_autocmds("User", {
      pattern = "CodeCompanion" .. name,
      data = { bufnr = buf or chat.bufnr },
    })
  end
  local function header()
    return vim.wo[S.chat_win].winbar
  end
  local idle = header()
  local tick = vim.api.nvim_buf_get_changedtick(chat.bufnr)
  fire("ChatSubmitted", S.buf)
  check(header() == idle, "other chats leave the review header alone")
  fire("ChatSubmitted")
  local first = header()
  check(first:find("Thinking…", 1, true) and wait(function() return header() ~= first end, 1000)
    and vim.api.nvim_buf_get_changedtick(chat.bufnr) == tick, "thinking spinner animates without editing chat")
  fire("ToolApprovalRequested")
  check(wait(function() return header():find("Waiting for approval", 1, true) end, 1000),
    "approval prompt replaces thinking status")
  fire("ToolApprovalFinished")
  fire("ChatStopped")
  check(header() == idle, "stopping restores idle header")
  fire("ChatSubmitted")
  fire("ChatDone")
  check(header() == idle, "completion restores idle header")
end

-- A question scrolls the old reply out of view without folding the transcript.
local n0 = vim.api.nvim_buf_line_count(chat.bufnr)
vim.api.nvim_buf_set_lines(chat.bufnr, n0, n0, false, {
  "q1", "", "## CodeCompanion (Fake)", "", "a1", "",
  "## Me", "", "q2",
})
local function cursor()
  return vim.api.nvim_win_get_cursor(S.chat_win)[1]
end
local function top()
  return vim.api.nvim_win_call(S.chat_win, function() return vim.fn.line("w0") end)
end
vim.api.nvim_win_set_cursor(S.chat_win, { n0 + 9, 0 })
chat:dispatch("on_before_submit", {})
check(wait(function() return top() == n0 + 7 end) and cursor() == n0 + 9,
  "send scrolls past the last exchange without moving the cursor to the top")
vim.api.nvim_buf_set_lines(chat.bufnr, -1, -1, false, {
  "", "## CodeCompanion (Fake)", "", "a2", "", "## Me", "", "",
})
vim.api.nvim_win_set_cursor(S.chat_win, { n0 + 5, 0 })
vim.api.nvim_exec_autocmds("User", { pattern = "CodeCompanionChatDone", data = { bufnr = chat.bufnr } })
check(cursor() == n0 + 5 and vim.api.nvim_win_call(S.chat_win, function()
  return vim.fn.foldclosed(n0 + 5) == -1
end), "earlier answer stays readable while scrolling back")
session.chat_exchange(1)
check(cursor() == n0 + 7, "next exchange shown")
session.chat_exchange(-1)
check(cursor() < n0 and cursor() > 0, "previous exchange shown")
vim.api.nvim_set_current_win(S.win)
vim.api.nvim_set_current_win(S.chat_win)
check(cursor() == vim.api.nvim_buf_line_count(chat.bufnr), "re-entering goes to the bottom of CodeCompanion chat")
session.toggle_chat()
session.chat_exchange(-1)
check(S.chat_win and cursor() < n0, "stepping reopens the chat")

-- Exercise CodeCompanion's real event sequence with a fake tour provider.
do
  local providers = require("pr_tour.providers")
  local run, request = providers.run, nil
  providers.run = function(_, opts)
    assert(not request, "only one refresh per turn")
    request = opts
    return { kill = function() end }
  end
  local function event(name, data)
    vim.api.nvim_exec_autocmds("User", { pattern = "CodeCompanion" .. name, data = data })
  end
  local root = S.ctx.root
  local function change(tool, file, line)
    local path = root .. "/" .. file
    event("ToolStarted", { bufnr = chat.bufnr, tool = tool, args = { filepath = path } })
    vim.fn.writefile({ line }, path, "a")
    event("FileEdited", { tool = tool, path = path })
    event("ToolFinished", { bufnr = chat.bufnr, name = tool })
  end
  vim.fn.writefile({ "// private scratch" }, root .. "/src/cache.test.ts", "a")
  local edit = {
    id = "edit_test", type = "function",
    ["function"] = { name = "edit_file", arguments = vim.json.encode({
      filepath = root .. "/src/api.ts", old_string = "// tweak", new_string = "// local edit",
      replace_all = false,
    }) },
  }
  local sent = false
  function chat:_submit_http() sent = true end
  chat:add_message({ role = "llm", tool_calls = { edit } }, { visible = false })
  chat.tools:execute(chat, { edit })
  check(wait(function() return sent end) and S.ctx.edited and S.ctx.edited["src/api.ts"]
    and vim.tbl_contains(vim.fn.readfile(root .. "/src/api.ts"), "// local edit"),
    "CodeCompanion edit_file writes the review checkout and reports the changed file")
  chat:restore()
  change("create_file", "src/added.ts", "// untracked addition")
  local staged
  require("pr_tour.git").after_stage(S.ctx, function() staged = true end)
  assert(wait(function() return staged end))
  local index = vim.fn.system({ "git", "diff", "--cached", "--name-only" })
  check(index:find("src/api.ts", 1, true) and index:find("src/added.ts", 1, true)
    and not index:find("src/cache.test.ts", 1, true), "agent edits and creations staged without unrelated work")
  local note = table.concat(vim.api.nvim_buf_get_lines(S.buf, 0, -1, false), "\n")
  check(not request and note:find("Agent edited 2 files", 1, true), "local edits noted before refresh")
  check(not note:find("Reads go through the cache", 1, true)
    and note:find("Start here: expiring entries", 1, true), "pending edits hide only outdated steps")
  event("ChatDone", { bufnr = chat.bufnr })
  session.goto_step(2)
  check(S.step == 1 and not vim.tbl_contains(S.step_lines, 2), "outdated step links disabled during refresh")
  check(request and request.prompt:find("// local edit", 1, true)
    and request.prompt:find("// untracked addition", 1, true)
    and not request.prompt:find("// private scratch", 1, true), "refresh includes only reviewed local edits")
  local focus_win = vim.api.nvim_get_current_win()
  local original = vim.deepcopy(S.tour.steps[1])
  check(not request.prompt:find("src/cache.ts", 1, true), "refresh skips unchanged PR files")
  local updated = {
    summary = "Local version",
    files = {
      ["src/api.ts"] = { summary = "Local edit" },
      ["src/added.ts"] = { summary = "New file" },
    },
    steps = {
      { file = "src/api.ts", line = 5, title = "Updated step" },
      { file = "src/added.ts", line = 1, title = "New step" },
    },
  }
  request.on_done(nil, vim.json.encode(updated))
  check(vim.deep_equal(original, S.tour.steps[1]) and S.step == 1 and #S.tour.steps == 3
    and S.tour.steps[2].line == 5 and S.tour.steps[3].file == "src/added.ts",
    "refresh preserves unaffected steps and incorporates new files")
  check(S.tour.summary == "Local version" and vim.api.nvim_get_current_win() == focus_win,
    "refresh updates the tour without moving focus")
  check(not require("pr_tour.tour").load(S.ctx), "local edits are not cached under the commit")
  check(vim.tbl_contains(require("pr_tour.tour").history(S.ctx.root), function(item)
    return item.tour.summary == "Local version" and item.label:find("local edits", 1, true)
  end, { predicate = true }), "refreshed local tour saved separately")
  request = nil
  change("edit_file", "src/api.ts", "// second edit")
  event("ChatDone", { bufnr = chat.bufnr })
  check(request and request.prompt:find("// second edit", 1, true)
    and not request.prompt:find("// untracked addition", 1, true), "refresh omits already processed edits")
  local stale = request
  request = nil
  change("edit_file", "src/added.ts", "// third edit")
  event("ChatDone", { bufnr = chat.bufnr })
  stale.on_done(nil, "invalid")
  check(request and not S.error and request.prompt:find("// second edit", 1, true)
    and request.prompt:find("// third edit", 1, true), "superseded refresh carries pending edits forward")
  request.on_done(nil, vim.json.encode(updated))
  request = nil
  session.generate(S.choice)
  local pending = table.concat(vim.api.nvim_buf_get_lines(S.buf, 0, -1, false), "\n")
  check(not next(S.step_lines) and not pending:find("Updated step", 1, true)
    and not pending:find("Local version", 1, true), "full rebuild hides previous tour")
  request.on_done("interrupted")
  check(vim.tbl_contains(S.step_lines, 2), "failed rebuild restores previous steps")
  providers.run = run
  local full = require("pr_tour.tour").tour_prompt(S.ctx)
  check(full:find("src/cache.ts", 1, true) and not full:find("Search and read files", 1, true)
    and full:find("Omit callers", 1, true), "full rebuild includes all files and defers caller research")
  check(wait(function() return #require("diffview.lib").get_current_view().files.working == 4 end), "main review shows new files")
  session.review_local()
  local dv = require("diffview.lib").get_current_view()
  check(dv and dv.tabpage ~= S.tab and wait(function()
    return #dv.files.working == 2
  end), "local edit review opens only the touched files, including untracked files")
  if dv and dv.tabpage ~= S.tab then
    require("diffview").close()
  end
end

-- Exercise CodeCompanion's real tool dispatcher against the local bare origin.
do
  local view = require("diffview.lib").get_current_view()
  local focus = vim.api.nvim_get_current_win()
  local old_head = S.ctx.head_sha
  local providers = require("pr_tour.providers")
  local run, request = providers.run, nil
  providers.run = function(_, opts)
    request = opts
    return { kill = function() end }
  end
  local call = {
    id = "push_test", type = "function",
    ["function"] = { name = "pr_commit", arguments = vim.json.encode({
      message = "Add file", files = { "src/added.ts" }, push = true,
    }) },
  }
  local sent = false
  function chat:_submit_http() sent = true end
  chat:add_message({ role = "llm", tool_calls = { call } }, { visible = false })
  chat.tools:execute(chat, { call })
  assert(wait(function() return chat._prt_approval end), "commit approval missing")
  local accept = vim.api.nvim_buf_call(chat.bufnr, function() return vim.fn.maparg("g2", "n", false, true) end)
  accept.callback()
  check(wait(function() return sent end) and not chat._prt_approval and not chat:has_orphaned_tool_calls()
    and chat.tool_calls.http[call.id].output:find("pushed", 1, true), "chat commits and pushes after one approval")
  local remote = vim.trim(vim.fn.system({ "git", "--git-dir=.xdg-data/origin.git", "rev-parse", S.ctx.head_ref }))
  check(remote ~= old_head and remote == S.ctx.head_sha and S.ctx.edited["src/api.ts"]
    and not S.ctx.edited["src/added.ts"], "push advances the PR and preserves other edits")
  check(wait(function()
    for _, entry in ipairs(view.files.working) do
      if entry.path == "src/added.ts" and entry.status == "A" then return true end
    end
  end) and view == require("diffview.lib").get_current_view() and focus == vim.api.nvim_get_current_win(),
    "pushed file changes from untracked to added in the same diff without moving focus")
  vim.api.nvim_exec_autocmds("User", { pattern = "CodeCompanionChatDone", data = { bufnr = chat.bufnr } })
  check(request and request.prompt:find(remote, 1, true), "refreshed tour uses pushed head")
  providers.run = run
end

-- Run against the disposable origin created above. The local commit and
-- tracked edits must remain recoverable after a requested reset.
do
  local cfg = require("codecompanion.config").interactions.chat.tools
  local read, change = cfg.pr_git.callback(), cfg.pr_git_change.callback()
  local root = saved_ctx.root
  local function git(...)
    local cmd = vim.list_extend({ "git" }, { ... })
    local r = vim.system(cmd, { cwd = root, text = true }):wait()
    assert(r.code == 0, r.stderr)
    return vim.trim(r.stdout)
  end
  local function run(tool, action, path)
    local result
    tool.cmds[1](nil, { action = action, path = path }, { output_cb = function(r) result = r end })
    assert(wait(function() return result ~= nil end), action)
    return result
  end
  local branch = saved_ctx.head_ref
  local remote = git("rev-parse", "origin/" .. branch)
  git("commit", "--allow-empty", "-qm", "Local only")
  local before = git("rev-parse", "HEAD")
  check(read.kind == "read" and not read.opts and change.opts.protect and change.opts.require_cmd_approval,
    "Git reads run freely and pushes are protected")
  check(run(read, "status").status == "success" and run(read, "log").status == "success"
    and run(read, "worktrees").status == "success", "Git reports status, history and worktrees")
  check(run(read, "pr_diff", "src/api.ts").data.for_llm:find("diff --git", 1, true),
    "Git can inspect the committed PR diff")
  check(run(read, "reset_to_origin").status == "error" and run(change, "clean").status == "error"
    and run(read, "diff", "../file").status == "error", "Git rejects unsupported commands and invalid paths")
  local prompt = change.output.prompt({ args = { action = "reset_to_origin" } })
  check(prompt:find("HARD RESET", 1, true) and prompt:find("origin/" .. branch, 1, true)
    and prompt:find(root, 1, true), "reset approval identifies checkout, danger and branch")
  local unsaved = vim.fn.bufadd(root .. "/unsaved.cs")
  vim.fn.bufload(unsaved)
  vim.api.nvim_buf_set_lines(unsaved, 0, -1, false, { "unsaved" })
  local refused = run(change, "reset_to_origin")
  check(refused.status == "error" and refused.data:find("Unsaved buffer", 1, true)
    and git("rev-parse", "HEAD") == before, "unsaved buffers block Git reset")
  vim.api.nvim_buf_delete(unsaved, { force = true })
  git("switch", "--detach", "-q")
  vim.fn.writefile({ "// keep me" }, root .. "/untracked.txt")
  vim.fn.writefile({ "// tracked edit" }, root .. "/src/api.ts", "a")
  check(run(read, "diff", "src/api.ts").data.for_llm:find("tracked edit", 1, true),
    "Git diff includes requested file")
  local call = {
    id = "git_reset_test", type = "function",
    ["function"] = { name = "pr_git_change", arguments = vim.json.encode({ action = "reset_to_origin" }) },
  }
  local sent = false
  function chat:_submit_http() sent = true end
  chat:add_message({ role = "llm", tool_calls = { call } }, { visible = false })
  chat.tools:execute(chat, { call })
  check(not chat._prt_approval, "requested local reset runs without approval")
  assert(wait(function() return sent end), "Git result missing")
  local out = chat.tool_calls.http[call.id].output
  local backup = out:match("refs/pr%-tour/backups/%x+")
  check(backup and git("rev-parse", backup .. "^1") == before
    and git("show", backup .. ":src/api.ts"):find("tracked edit", 1, true), "reset saves tracked edits and prior commit")
  check(git("branch", "--show-current") == branch and git("rev-parse", "HEAD") == remote
    and saved_ctx.head_sha == remote and vim.fn.filereadable(root .. "/untracked.txt") == 1
    and out:find("Reset to", 1, true), "requested reset switches branch, matches origin and keeps untracked files")
  check(run(change, "pull_ff").status == "success", "Git fast-forward sync succeeds")
  git("switch", "--detach", "-q")
  git("branch", "-D", branch)
  local switched = run(change, "switch")
  check(switched.status == "success" and git("branch", "--show-current") == branch
    and git("rev-parse", "@{upstream}") == remote, "switch can create a missing local tracking branch")
  check(change.opts.require_approval_before({args={action="push"}}) and
    not change.opts.require_approval_before({args={action="fetch"}}), "Git change only asks on push")
  check(run(change, "push").status == "error", "push fails closed if approval was skipped")
  git("rm", "-q", "--cached", "src/api.ts")
  vim.fn.writefile({ "// untracked collision" }, root .. "/src/api.ts")
  local blocked = run(change, "reset_to_origin")
  check(blocked.status == "error" and blocked.data:find("blocked", 1, true)
    and vim.fn.readfile(root .. "/src/api.ts")[1] == "// untracked collision",
    "reset preserves untracked files that obstruct checkout")
  git("remote", "remove", "origin")
  check(run(change, "reset_to_origin").status == "error" and git("rev-parse", "HEAD") == remote,
    "failed fetch stops reset")
end

do
  local root = saved_ctx.root
  local function execute(name, id, args)
    local call = {
      id = id,
      type = "function",
      ["function"] = { name = name, arguments = vim.json.encode(args) },
    }
    local sent = false
    function chat:_submit_http()
      sent = true
    end
    chat:add_message({ role = "llm", tool_calls = { call } }, { visible = false })
    chat.tools:execute(chat, { call })
    assert(not chat._prt_approval, name .. " unexpectedly prompted")
    assert(
      wait(function()
        return sent
      end),
      name .. " result missing"
    )
    return chat.tool_calls.http[id].output
  end
  local file = "src/generated.txt"
  local cmd = {
    directory = "src",
    argv = { "node", "-e", "require('fs').writeFileSync('generated.txt','ok')" },
  }
  local out = execute("pr_run", "command_confirm", cmd)
  assert(out:find("Exit 0", 1, true), out)
  check(
    saved_ctx.edited[file] and vim.fn.readfile(root .. "/" .. file)[1] == "ok",
    "command output appears in local review"
  )
  local failed = execute("pr_run", "command_error", {
    argv = { "node", "-e", "console.error('build failed'); process.exit(2)" },
  })
  check(failed:find("Exit 2", 1, true) and failed:find("build failed", 1, true),
    "failed project command returns exit code and diagnostics")
  local moved = "src/moved.txt"
  local msg =
    execute("pr_file_change", "rename", { action = "move", filepath = file, destination = moved })
  assert(msg:find("Moved"), msg)
  check(
    saved_ctx.edited[moved] and not vim.uv.fs_stat(root .. "/" .. file),
    "move file tracks both paths"
  )
  local args = { action = "delete", filepath = moved }
  local tool = require("codecompanion.config").interactions.chat.tools.pr_file_change.callback()
  check(vim.fn.system({"git", "show", ":" .. moved}) == "ok", "move destination staged automatically")
  local buf = vim.fn.bufadd(root .. "/" .. moved)
  vim.fn.bufload(buf)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "unsaved" })
  check(tool.cmds[1](nil,args).data:find("Unsaved buffer", 1, true), "unsaved buffers block deletion")
  vim.api.nvim_buf_delete(buf, { force = true })
  execute("pr_file_change", "delete_confirm", args)
  check(not vim.uv.fs_stat(root .. "/" .. moved), "automatic deletion removes file")
  local cfg = require("codecompanion.config").interactions.chat.tools
  local function blocked(name, args)
    local tool = cfg[name].callback()
    return tool.cmds[1](nil,args).status == "error"
  end
  check(
    blocked("pr_file_change", { action = "delete", filepath = ".git/config" })
      and blocked("pr_file_change", { action = "delete", filepath = "../other.txt" })
      and blocked(
        "pr_file_change",
        { action = "move", filepath = "src/added.ts", destination = "src/api.ts" }
      )
      and blocked("pr_run", { argv = { "pwd" }, directory = ".." })
      and blocked("pr_run", { argv = { "git", "push", "origin" } }),
    "checkout tools reject unsafe paths and overwrites"
  )
  local tracked = "src/added.ts"
  execute("pr_file_change", "delete_tracked", { action = "delete", filepath = tracked })
  check(saved_ctx.edited[tracked] and vim.fn.system({"git","diff","--cached","--name-only","--diff-filter=D"}):find(tracked,1,true),
    "tracked deletion staged automatically")
  local commit =
    execute("pr_commit", "commit_delete", { message = "Remove added file", files = { tracked } })
  assert(commit:find("Committed"), commit)
  check(
    not saved_ctx.edited or not saved_ctx.edited[tracked],
    "automatic commit includes exact deleted file"
  )
end

-- Exercise real CodeCompanion approval and result delivery with offline search responses.
do
  local tool = require("codecompanion.config").interactions.chat.tools.pr_web_search.callback()
  local query = "site:neovim.io vim.system docs"
  local prompt = tool.output.prompt({ args = { query = query } })
  check(prompt:find("DuckDuckGo", 1, true) and prompt:find(query, 1, true), "search approval shows query and provider")
  local system, requests, sent = vim.system, {}, false
  vim.system = function(cmd, opts, cb)
    if cmd[1] ~= "curl" then return system(cmd, opts, cb) end
    table.insert(requests, opts.stdin)
    cb({ code = 0, stdout = [[<a class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fneovim.io%2Fdoc">API</a>
      <a class="result__snippet" href="https://neovim.io/doc">Run a system command</a>]] })
    return { kill = function() end }
  end
  function chat:_submit_http() sent = true end
  local function search(id, text)
    local call = {
      id = id, type = "function",
      ["function"] = { name = "pr_web_search", arguments = vim.json.encode({ query = text }) },
    }
    sent = false
    chat:add_message({ role = "llm", tool_calls = { call } }, { visible = false })
    chat.tools:execute(chat, { call })
    assert(not chat._prt_approval)
    assert(wait(function() return sent end), "documentation result missing")
    return chat.tool_calls.http[id].output
  end
  local output = search("docs_allowed", query)
  vim.system = system
  check(#requests == 1 and requests[1] == query and output:find("https://neovim.io/doc", 1, true)
    and output:find("Run a system command", 1, true), "public query returns documentation links and snippets")
end

do
  local settings = require("pr_tour.config").options
  local original = settings.bruno_dir
  local root = vim.fn.tempname()
  settings.bruno_dir = root
  local tools = require("codecompanion.config").interactions.chat.tools
  local reader = tools.pr_bruno_read.callback()
  local function read(path)
    local result = reader.cmds[1](reader, { path = path })
    if result.status == "success" then return result.data.for_llm end
  end
  local function write(id, args)
    local call = { id = id, type = "function",
      ["function"] = { name = "pr_bruno_write", arguments = vim.json.encode(args) } }
    local sent = false
    function chat:_submit_http() sent = true end
    chat:add_message({ role = "llm", tool_calls = {call} }, { visible = false })
    chat.tools:execute(chat, {call})
    assert(not chat._prt_approval)
    assert(wait(function() return sent end), "Bruno tool output missing")
    return chat.tool_calls.http[id].output
  end
  check(in_use.pr_bruno_read and in_use.pr_bruno_write and read("@guide"):find("cleanupId"), "Bruno chat tools installed")
  local create = {action="create",path="DEMO-42",json=vim.json.encode({
    baseUrl="http://localhost:3000",requests={{name="Test",method="GET",path="/wrong",auth="bearer",status=200}}
  })}
  local saved = write("bruno_create", create, "g1")
  assert(saved:find("Created"), saved)
  local path = "PR Tour/DEMO-42/01-test.bru"
  local parsed = vim.json.decode(read(path))
  check(parsed.path == "/wrong" and read("PR Tour"):find("DEMO%-42/") and not read("PR Tour/environments/local.bru"),
    "Bruno chat creates and browses without environment access")
  local update = {action="update",path=path,revision=parsed.revision,json='{"method":"POST","path":"/correct","body":{"value":2},"status":201}'}
  local out = write("bruno_update", update, "g1")
  assert(out:find("Updated"),out)
  local changed = vim.json.decode(read(path))
  check(changed.path == "/correct" and changed.status == 201 and changed.method == "POST"
    and changed.body.value == 2 and changed.auth == "bearer","Bruno chat repairs only approved fields")
  local function blocked(args, before)
    local tool = tools.pr_bruno_write.callback()
    tool.args = args
    if before then before() end
    return tool.cmds[1]({tool=tool},args).status == "error"
  end
  local append = { action = "append", path = "PR Tour/DEMO-42", json = vim.json.encode({
    baseUrl = "http://localhost:3000", setup = "Sign in as Alex.",
    requests = {{ name = "My projects", method = "GET", path = "/api/projects/mine", auth = "bearer", status = 200 }},
  }) }
  local added = "PR Tour/DEMO-42/02-my-projects.bru"
  local result = write("append_allow", append, "g1")
  assert(result:find("Added to"), result)
  local contents = table.concat(vim.fn.readfile(root .. "/" .. added), "\n")
  check(vim.json.decode(read(added)).path == "/api/projects/mine" and contents:find("seq: 2",1,true)
    and contents:find("Sign in as Alex",1,true) and vim.json.decode(read(path)).revision == changed.revision
    and not vim.uv.fs_stat(root .. "/PR Tour/DEMO-42-2"), "Bruno chat appends to the existing folder in sequence")
  local external = {
    name = "Vendor webhook", method = "POST", origin = "https://sandbox.example.test",
    path = "/webhooks", auth = "none",
    headers = { ["X-Vendor-Api-Key"] = "{{vendorBackendKey}}", Accept = "application/json" },
  }
  local function provider(overrides)
    local req = vim.tbl_extend("force", external, overrides or {})
    return { action = "append", path = append.path,
      json = vim.json.encode({ baseUrl = "http://localhost:3000", requests = { req } }) }
  end
  check(read("@guide"):find("X-Vendor-Api-Key", 1, true) and
    not pcall(require("pr_tour.bruno").render, "DEMO-42", provider().json),
    "external requests require chat")
  for _, invalid in ipairs({
    { origin = "http://example.com" }, { origin = "https://user@example.com" },
    { origin = "https://example.com/path" }, { auth = "bearer" },
    { headers = { ["X-Vendor-Api-Key"] = "literal-key" } },
    { headers = { ["X-Key"] = "{{token}}" } },
    { headers = { ["X-Key\nOther"] = "{{key}}" } },
    { headers = { ["X-Key"] = "{{key}}\n}" } },
    { cleanupId = "itemId", cleanupStatus = 204 },
  }) do
    check(blocked(provider(invalid)), "reject unsafe provider settings")
  end
  local destination = "PR Tour/DEMO-42/03-vendor-webhook.bru"
  local response = write("provider_allow", provider(), "g1")
  assert(response:find("Added to"), response)
  local saved_request = vim.json.decode(read(destination))
  local bru = table.concat(vim.fn.readfile(root .. "/" .. destination), "\n")
  check(bru:find("url: " .. external.origin .. external.path, 1, true)
    and bru:find("X-Vendor-Api-Key: {{vendorBackendKey}}", 1, true) and not bru:find("{{token}}", 1, true)
    and saved_request.origin == external.origin and saved_request.headers["X-Vendor-Api-Key"] == "{{vendorBackendKey}}",
    "Vendor request uses its own HTTPS origin and a secret reference")
  local edit = { action = "update", path = destination, revision = saved_request.revision,
    json = vim.json.encode({ headers = { ["X-Vendor-Api-Key"] = "{{sandboxKey}}" }, body = { updated = true }, status = 201 }) }
  local edited = write("provider_edit", edit, "g1")
  assert(edited:find("Updated"), edited)
  local refreshed = vim.json.decode(read(destination))
  check(refreshed.headers["X-Vendor-Api-Key"] == "{{sandboxKey}}" and refreshed.body.updated
    and refreshed.status == 201 and refreshed.origin == external.origin, "provider header and body changes preserve destination")
  vim.fn.writefile(vim.split((bru:gsub("{{vendorBackendKey}}", "private-value")), "\n"), root .. "/" .. destination)
  edit.revision = vim.json.decode(read(destination)).revision
  check(not read(destination):find("private-value", 1, true) and blocked(edit),
    "literal header values stay private during reads and edits")
  for _, target in ipairs({"PR Tour/General", "Example API", "PR Tour/DEMO-42/../General", "DEMO-999"}) do
    append.path = target
    check(blocked(append), "Bruno chat rejects append to " .. target)
  end
  check(blocked(update), "Bruno chat rejects stale edits")
  update.revision = changed.revision
  update.json = '{"path":"/next"}'
  check(blocked(update,function() vim.fn.writefile({"# edited"},root .. "/" .. path,"a") end),
    "Bruno chat detects stale revisions")
  vim.fn.mkdir(root .. "/Example API")
  local copy = root .. "/Example API/Login.bru"
  vim.fn.writefile(vim.split(table.concat(vim.fn.readfile(root .. "/" .. path),"\n"):gsub('"value":2','"password":"hidden"'),"\n"),copy)
  update.path = "Example API/Login.bru"
  update.revision = vim.json.decode(read(update.path)).revision
  check(not read(update.path):find("hidden") and blocked(update), "Bruno chat redacts credentials and protects Example API")
  vim.uv.fs_symlink(copy,root .. "/PR Tour/DEMO-42/link.bru")
  check(not read("PR Tour/DEMO-42/link.bru") and not read("PR Tour/../Example API/Login.bru"),"Bruno chat rejects links and traversal")
  settings.bruno_dir = original
  vim.fn.delete(root,"rf")
end

-- Capture actual Claude serialization after the stored header drifts past the draft.
do
  local companion = require("pr_tour.cc")
  local claude = companion.adapter({ provider = "claude-work", model = "claude-sonnet-5-5" })
  claude.parameters = {}
  require("codecompanion.adapters").call_handler(claude, "setup")
  local sent = {}
  function chat:_submit_http(payload)
    local body = require("codecompanion.http").merge_body(claude, vim.deepcopy(payload))
    local blocks = body.messages[#body.messages].content
    table.insert(sent, blocks[#blocks].text)
  end
  local function turn(text, offset)
    chat.ui:unlock_buf()
    local row = vim.api.nvim_buf_line_count(chat.bufnr)
    vim.api.nvim_buf_set_lines(chat.bufnr, row, row, false, {
      "", "## CodeCompanion (Claude (Work))", "", "Previous reply", "", "## Me", "", text,
    })
    chat.header_line = row + 6 + offset
    chat:add_message({ role = "llm", content = "Previous reply" })
    chat:submit()
    chat:restore()
  end
  local question = "I don't see it in the diff"
  turn(question, 1)
  turn(question, 2)
  check(vim.deep_equal(sent, {question, question}), "Claude receives repeated drafts despite stale header rows")
  turn("> quoted question", 0)
  check(sent[3] == "> quoted question", "Markdown parser cannot discard a quoted draft")
  turn("   ", 0)
  check(#sent == 3, "blank draft does not submit an empty Claude prompt")
  vim.api.nvim_buf_set_lines(chat.bufnr, -3, -1, false, { "## CodeCompanion (Claude (Work))", "", "Still typing" })
  chat:submit()
  check(#sent == 3, "missing draft heading cannot resend the previous reply")
  local parser = require("codecompanion.interactions.chat.parser")
  local headers, messages = parser.headers, parser.messages
  parser.headers = function() return nil end
  parser.messages = function() return nil end
  turn("Recovered after reopening chat", 2)
  check(sent[4] == "Recovered after reopening chat", "recover visible draft when Markdown misses the heading")
  chat.ui:unlock_buf()
  vim.api.nvim_buf_set_lines(chat.bufnr, 0, -1, false, {
    "## CodeCompanion (Fake)", "", "```markdown", "## Me", "previous reply", "```",
  })
  chat:submit()
  check(#sent == 4, "a fenced user heading in a reply cannot become a draft")
  vim.api.nvim_buf_set_lines(chat.bufnr, 0, -1, false, { "missing heading after a reply" })
  chat:submit()
  check(#sent == 4, "never guess the draft boundary in an existing conversation")
  parser.headers, parser.messages = headers, messages
  chat.messages = initial_messages
  vim.api.nvim_buf_set_lines(chat.bufnr, 0, -1, false, { "first question" })
  chat:submit()
  check(sent[5] == "first question", "recover an overwritten first heading in a fresh chat")
  chat:restore()
  chat:add_buf_message({ role = "llm", content = "interrupted reply" }, { force_role = true })
  chat:reset()
  local prompt = vim.api.nvim_buf_get_lines(chat.bufnr, chat.header_line - 1, chat.header_line, false)
  check(prompt[1] == chat.ui:format_header(chat.ui.roles.user), "fresh prompt after interrupted reply")
  local count = vim.api.nvim_buf_line_count(chat.bufnr)
  chat:reset()
  check(vim.api.nvim_buf_line_count(chat.bufnr) == count, "reset does not duplicate the prompt after a reply")
  companion.prefill(chat, "What about staging?")
  parser.headers = function() return 0 end
  chat:submit()
  parser.headers = headers
  check(sent[6] == "What about staging?", "stale parse sends only the new draft after an interrupted reply")
end

session.close()
check(session._state() == nil, "closed")

-- A repository tour also works on a default branch with no PR or remote.
do
  vim.cmd.cd(vim.env.PR_TOUR_TEST_REPO)
  require("pr_tour.config").options.auto_explain = false
  local providers = require("pr_tour.providers")
  local run = providers.run
  local calls = 0
  providers.run = function(_, opts)
    calls = calls + 1
    check(opts.prompt:find("entire codebase", 1, true) and opts.prompt:find("src", 1, true)
      and not opts.prompt:find("diff --git", 1, true), "codebase prompt uses repository context")
    vim.schedule(function()
      opts.on_done(nil, vim.json.encode({
        gist = "A user lookup.", summary = "Look up users through the cache.",
        steps = {
          { title = "Route", file = "src/user route.ts", line = 2 },
          { title = "Cache", file = "src/cache.ts", line = 3 },
        },
      }))
    end)
    return {kill = function() end}
  end
  vim.cmd("Tour codebase provider=claude-pool model=claude-sonnet-5-5")
  local state = assert(session._state())
  check(wait(function() return state.overview end) and state.ctx.codebase, "codebase opens on the overview")
  key("<CR>")
  check(wait(function() return state.step == 1 and vim.api.nvim_buf_get_name(0):find("user route.ts",1,true) end)
    and state.win and not vim.wo.diff, "codebase shows a real source file and the tour")
  vim.api.nvim_set_current_win(state.win)
  for row, step in pairs(state.step_lines) do
    if step == 2 then vim.api.nvim_win_set_cursor(state.win, {row, 0}) end
  end
  key("<CR>")
  check(state.step == 2 and vim.api.nvim_get_current_win() == state.win and state.step_lines[vim.fn.line(".")] == 2,
    "codebase step selection stays in the review")
  vim.api.nvim_set_current_win(state.editor)
  check(vim.api.nvim_buf_get_name(0):find("src/cache.ts",1,true) and vim.fn.line(".") == 3, "codebase navigates to step lines")
  if state.floating then session.toggle_floating() end
  vim.api.nvim_win_close(state.editor, true)
  vim.cmd("TourBack")
  check(vim.api.nvim_get_current_win() == state.editor and vim.fn.line(".") == 3,
    "recover a closed codebase editor")
  key("<C-j>")
  key("<Tab>")
  check(state.cc and state.chat_win and state.cc.tool_registry.in_use.pr_bruno_read
    and state.cc.tool_registry.in_use.pr_test, "codebase shares CodeCompanion tools")
  local path = require("pr_tour.tour").path(state.ctx)
  check(path:find("codebase-",1,true) and vim.fn.filereadable(path) == 1, "codebase cache separate from PRs")
  session.close()
  vim.cmd("Tour codebase provider=claude-pool model=claude-sonnet-5-5")
  check(wait(function() return session._state().overview end) and calls == 1, "codebase reopens saved overview")
  session.close()
  providers.run = run
end

io.stdout:write(failures == 0 and "\nall passed\n" or ("\n%d failed\n"):format(failures))
vim.cmd(failures == 0 and "qa!" or "cq!")
