-- Headless end-to-end check with a fake provider. Run via tests/run.sh.
--   PR_TOUR_TEST_REPO   a git repo whose current branch differs from main
--   PR_TOUR_DIFFVIEW    path to diffview.nvim
local plugin = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.rtp:prepend(vim.env.PR_TOUR_DIFFVIEW)
vim.opt.rtp:prepend(plugin)
vim.cmd("runtime plugin/pr_tour.lua")
require("diffview").setup({})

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

local repo = vim.env.PR_TOUR_TEST_REPO
vim.cmd.cd(repo)

local config = require("pr_tour.config")
local providers = require("pr_tour.providers")
for _, p in ipairs(config.options.providers) do
  check(not p.base_url and vim.fn.executable(p.kind) == 1, "default menu uses installed CLIs")
end
config.setup({providers={
  {name="local-cli",kind="codex",models={"first","second"},thinking=false},
  {name="remote",kind="claude",base_url="https://proxy.test",thinking={"low"}},
}})
local first, second = unpack(providers.list())
providers.models(first, function(err, models)
  check(not err and models[2]=="second" and not providers.thinking_levels(first)
    and providers.thinking_levels(second)[1]=="low", "configured menus preserve order without discovery")
end)
for _, kind in ipairs({"codex","claude","gemini"}) do
  local argv, env = providers._adapters[kind]({kind=kind},{model="default"},"hello")
  check(not vim.tbl_contains(argv,"default") and not table.concat(argv):find("prtour_proxy")
    and not env.LINEAR_API_KEY, kind .. " uses its default login and model")
end
check(not pcall(config.setup, {providers={first,first}}), "duplicate provider names rejected")
check(not pcall(providers.assert_proxied,second,"https://proxy.test.evil/messages"),"reject proxy redirects")

do
  local system = vim.system
  vim.system = function(argv, _, cb)
    check(argv[#argv] == "https://proxy.test/v1/models", "discovery uses configured proxy")
    cb({code=0,stdout='{"data":[null,{"id":42},{"id":"m1"},{"id":"m1"},{"id":"embed"}]}'})
  end
  local found
  providers.models(second, function(_, models) found = models end)
  vim.system = system
  check(wait(function() return found end) and vim.deep_equal(found, {"m1"}), "discovery ignores invalid and duplicate IDs")
end

-- Fake answers: a tour for tour prompts, plain text for everything else.
local fixture = vim.fn.tempname()
vim.fn.writefile({
  vim.json.encode({
    gist = "User lookups are now remembered for a while.",
    summary = "Adds a TTL cache in front of user lookups.",
    review_hints = { "Expiry uses <=, so a TTL of 0 never caches." },
    files = {
      ["src/cache.ts"] = { role = "core", summary = "Cache entries now expire." },
      ["src/api.ts"] = { role = "support", summary = "fetchUser reads through the cache." },
    },
    steps = {
      { title = "Start here: expiring entries", file = "src/cache.ts", line = 3, end_line = 11, explanation = "get() drops stale entries.", why = "Core behavior change.",
        highlights = {
          {line = 6, label = "Drops expired entries"},
          {line = 6, label = "Duplicate"},
          {line = 15, label = "Outside range"},
          {line = "bad", label = "Invalid"},
        },
        callers = { "GET /users/:id  `src/user route.ts:3`", "└─ fetchUser  `src/api.ts:4`", "   └─ Cache.get  ← here" } },
      { title = "Old plain store", file = "src/cache.ts", line = 5, side = "old", explanation = "The old store had no expiry.", why = "Compare." },
      { title = "Callers use the cache", file = "src/api.ts", line = 4, explanation = "fetchUser checks the cache first.", why = "30s TTL." },
    },
  }),
}, fixture)
local script = ([[
p=$(cat)
case "$p" in
  *"HTTP request plan for OpenAPI export"*"Ticket DEMO-42: Look up user"*"fetchUser"*) echo '{"baseUrl":"http://localhost:3000","requests":[{"name":"Lookup user","method":"GET","path":"/users/{{userId}}","auth":"bearer","status":200}]}' ;;
  *"guided code-review tour"*) echo 'Here is the tour:'; echo '```json'; cat %s; echo '```' ;;
  *"where one piece of changed code sits"*) echo '{"callers": "main() (src/api.ts:4)\n└─ fetchUser  ← here"}' ;;
  *"Explain the change to one file"*) echo '{"purpose": "Unit tests for the cache module.", "summary": "The test covers expiry at the boundary.", "terms": [{"term": "TTL", "meaning": "how long an entry stays valid"}]}' ;;
  *) echo 'It returns undefined once the entry is expired.' ;;
esac
]]):format(fixture)

require("pr_tour").setup({
  floating = true,
  proxy_host = "proxy.test",
  bruno_dir = vim.fn.tempname(),
  openapi_dir = vim.fn.tempname(),
  providers = {
    { name = "fake", label = "Fake", kind = "command", base_url = "http://proxy.test:1", cmd = { "sh", "-c", script } },
    { name = "leaky", label = "Leaky", kind = "command", base_url = "https://api.anthropic.com", cmd = { "true" } },
  },
})

local session = require("pr_tour.session")
local tour = require("pr_tour.tour")

do
  local caller = require("pr_tour.links").caller
  local legacy, missing = caller("└─ fetchUser", {})
  check(legacy == "└─ fetchUser" and not missing, "legacy callers remain readable without invented links")
  local _, target = caller("└─ fetchUser src/api.ts:4", { side = "new" })
  check(target and target.file == "src/api.ts" and target.line == 4, "bare file references work too")
  local source = require("pr_tour.git").caller_source
  local ctx = require("pr_tour.git").resolve(nil, repo)
  check(not source(ctx, "../outside.ts", 1024), "caller links stay in the review")
  check(not source(ctx, "src/user route.ts", 1), "unchanged callers respect the size limit")
end

-- The proxy rule.
local leaked
require("pr_tour.providers").run({ provider = "leaky", model = "x" }, {
  prompt = "",
  cwd = repo,
  on_done = function(err)
    leaked = err or "ran"
  end,
})
wait(function()
  return leaked ~= nil
end)
check(leaked and leaked:find("refusing to run"), "provider outside cli-proxy is refused")

-- Generation from scratch, with the choice passed in (no picker).
os.remove(tour.path(require("pr_tour.git").resolve(nil, repo)))
for _, key in ipairs({ "h", "j", "k", "l" }) do
  vim.keymap.set("n", "<C-" .. key .. ">", "<C-w>" .. key, { desc = "Switch window" })
end
-- An existing hidden buffer can be saved by chat without a window switch.
local save_file = repo .. "/.git/save-test.cs"
vim.fn.writefile({ "old line   ", "before" }, save_file, "b")
local save_buf = vim.fn.bufadd(save_file)
vim.fn.bufload(save_buf)
vim.b[save_buf].autoformat = true
local editorconfig = require("editorconfig").properties
vim.api.nvim_create_augroup("nvim.editorconfig", { clear = false })
editorconfig.trim_trailing_whitespace(save_buf, "true")
editorconfig.insert_final_newline(save_buf, "true")
local outside = vim.fn.bufadd(fixture)
vim.fn.bufload(outside)
session.start({ provider = "fake", model = "m1" })
local S = session._state()
check(S ~= nil, "session started")
check(S.job ~= nil, "loading state shown while the tour is composed")
do
  check(vim.b[outside].autoformat == nil and vim.b[save_buf].autoformat == false,
    "format protection is scoped to the review checkout")
  local group = vim.api.nvim_create_augroup("nvim.lsp.b_" .. save_buf .. "_save", {})
  local formatted, saved = false, false
  vim.api.nvim_create_autocmd("BufWritePre", {
    group = group, buffer = save_buf, desc = "vim.lsp: textDocument/willSave",
    callback = function() formatted = true end,
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group, buffer = save_buf, callback = function() saved = true end,
  })
  vim.api.nvim_exec_autocmds("LspAttach", { buffer = save_buf, data = { client_id = -1 }, group = S.augroup })
  vim.api.nvim_buf_set_lines(save_buf, 1, 2, false, { "after" })
  vim.api.nvim_buf_call(save_buf, function() vim.cmd("silent write") end)
  check(not formatted and saved and vim.deep_equal(vim.fn.readfile(save_file, "b"), { "old line   ", "after" }),
    "save preserves whitespace and final newline status after LSP attach")
end
check(wait(function()
  return S.tour ~= nil
end), "tour generated")
check(S.tour and #S.tour.steps == 3, "tour has 3 steps")
local function dismiss_overview()
  check(wait(function()
    return S.overview and vim.api.nvim_get_current_win() == S.overview
  end), "overview opens focused")
  local popup = vim.api.nvim_win_get_config(S.overview)
  local backdrop
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local cfg = vim.api.nvim_win_get_config(win)
    if cfg.relative == "editor" and cfg.zindex == popup.zindex - 1 and not cfg.focusable
      and cfg.width == vim.o.columns and cfg.height == vim.o.lines and vim.wo[win].winblend == 0 then
      backdrop = win
    end
  end
  check(backdrop ~= nil, "overview covers the review panes with an opaque backdrop")
  local content = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), " "):gsub("%s+", " ")
  check(popup.relative == "editor" and content:find("remembered for a while", 1, true)
    and content:find("Adds a TTL cache", 1, true), "overview contains gist and summary")
  vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
  check(wait(function() return S.step == 1 end), "enter starts the review")
  check(not vim.api.nvim_win_is_valid(backdrop), "overview removes the backdrop on dismissal")
end
dismiss_overview()

check(vim.fn.filereadable(tour.path(S.ctx)) == 1, "tour saved for the head commit")
do
  -- A spinner tick rewrites only the lines that changed, so headers don't flicker.
  local touched = {}
  vim.api.nvim_buf_attach(S.buf, false, {
    on_lines = function(_, _, _, first, last_old)
      table.insert(touched, { first, last_old })
    end,
  })
  local l1 = vim.api.nvim_buf_get_lines(S.buf, 0, 1, false)[1]
  S.tick = S.tick + 1
  session._render()
  session._render()
  local header_rewritten = false
  for _, t in ipairs(touched) do
    header_rewritten = header_rewritten or t[1] == 0
  end
  check(not header_rewritten and vim.api.nvim_buf_get_lines(S.buf, 0, 1, false)[1] == l1,
    "re-rendering leaves unchanged lines alone")
end
check(wait(function()
  local raw = table.concat(vim.api.nvim_buf_get_lines(S.buf, 0, -1, false), "\n")
  local tt = raw:gsub("%s+", " ")
  local function at(x)
    return tt:find(x, 1, true) or math.huge
  end
  return raw:find("\n    GET /users/:id", 1, true) ~= nil and raw:find("       └─ Cache.get  ← here", 1, true) ~= nil
    and at("Cache.get ← here") < at("**What it is:** get() drops stale entries.")
    and at("**What it is:**") < at("**Why it changed:** Core behavior change.")
    and at("**Why it changed:**") < at("**What changed:** Cache entries now expire.")
    and at("**What changed:**") < math.huge
end), "step shows callers, what it is, why it changed, then what changed")

check(wait(function()
  local w = vim.api.nvim_get_current_win()
  return S.step == 1 and vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)):find("cache.ts") ~= nil
end), "jumped to step 1 in src/cache.ts")
check(vim.b.autoformat == false, "newly opened diff buffer skips autoformat")
check(wait(function()
  return vim.api.nvim_win_get_cursor(0)[1] == 3
end), "cursor on the step's line")
do
  local bruno = require("pr_tour.bruno")
  check(bruno.detect({head_ref = "dev/demo-42-user", title = "DEMO-51"}) == "DEMO-42"
    and bruno.detect({body = "https://linear.app/team/issue/DEMO-99/details"}) == "DEMO-99",
    "Bruno finds the branch ticket or a linked issue")
  local fetch = bruno.fetch
  local system = vim.system
  local original_key = vim.env.LINEAR_API_KEY
  vim.env.LINEAR_API_KEY = "synthetic-linear-key"
  vim.system = function(argv, opts, cb)
    if argv[1] ~= "curl" then return system(argv, opts, cb) end
    check(opts.stdin:find("synthetic-linear-key", 1, true)
      and not table.concat(argv):find("synthetic-linear-key", 1, true)
      and table.concat(argv):find("DEMO-42", 1, true), "Bruno fetch sends Linear credentials only over stdin")
    cb({code=0,stdout='{"data":{"issue":{"identifier":"DEMO-42","title":"Look up user","description":"Check the response"}}}'})
  end
  local win = vim.api.nvim_get_current_win()
  local snacks, progress = _G.Snacks, nil
  _G.Snacks = {
    config = { notifier = { enabled = true } },
    notifier = { notify = function(_, _, opts)
      progress = opts
      return 1
    end },
  }
  local notify, result = vim.notify, nil
  vim.notify = function(msg, level, opts)
    if opts and opts.id == 1 then
      result = { title = opts.title, message = msg }
    else
      notify(msg, level, opts)
    end
  end
  vim.cmd("Tour openapi demo-42")
  _G.Snacks = snacks
  local notification = {}
  progress.opts(notification)
  check(progress.keep() and progress.title:find("DEMO-42", 1, true)
    and notification.msg:find("Reading Linear", 1, true) and notification.icon,
    "Bruno progress starts with the ticket and loading stage")
  check(wait(function() return S.bruno_path ~= nil end) and win == vim.api.nvim_get_current_win(),
    "Bruno command uses ticket and diff without moving focus")
  progress.opts(notification)
  check(not progress.keep() and notification.msg:find("Building requests", 1, true),
    "Bruno progress tracks generation and clears when done")
  vim.notify = notify
  check(vim.fn.filereadable(S.openapi_path) == 1, "Bruno insertion also saves OpenAPI")
  local dir = assert(S.bruno_path)
  check(result and not result.title and result.message == "results saved", "Bruno completion shows only results saved")
  do
    local prompt = bruno.prompt(S.ctx, "DEMO-42", "test")
    local spec = vim.json.decode(prompt:match('(\n{"baseUrl".-}\n)'))
    local create, read = unpack(spec.requests)
    create.capture.divisionId = "divisions.0.id"
    local child = {phase="setup", name="Child", method="POST", path="/api/items/{{itemId}}/children",
      body={division="{{divisionId}}"}, auth="bearer", status=201, capture={childId="childId"},
      cleanupId="childId", cleanupStatus=204}
    table.insert(spec.requests, 2, child)
    local files, count, names, _, notes = bruno.render("DEMO-42", vim.json.encode(spec))
    local function contents(file) return table.concat(files[file .. ".bru"], "\n") end
    local post = contents("01-create-item")
    local key = assert(post:match("prt%d+_itemId"))
    check(count == 6 and #names == 0 and #notes == 3 and post:find('["divisions"]["0"]["id"]', 1, true)
      and contents("02-child"):find("prt%d+_divisionId") and contents("03-read-item"):find(key),
      "Bruno chains scoped IDs and includes setup, actor and teardown notes")
    check(contents("04-teardown-childId"):find("req.setUrl", 1, true)
      and contents("05-teardown-itemId"):find("Remove childId first", 1, true)
      and contents("05-teardown-itemId"):find('if (res.getStatus() === 204) bru.deleteVar("' .. key, 1, true)
      and contents("06-clear-run-variables"):find("bru.runner.skipRequest()", 1, true),
      "Bruno tears down children first and preserves failed IDs")
    for _, path in ipairs({"/items/{{externalId}}", "/items/`bad`", "/items/../other"}) do
      child.path = path
      check(not pcall(bruno.render, "DEMO-42", vim.json.encode(spec)), "Bruno rejects unsafe cleanup " .. path)
    end
    spec.requests = {create, read}
    create.status = 200
    check(not pcall(bruno.render, "DEMO-42", vim.json.encode(spec)), "Bruno requires 201 before cleanup")
  end
  local labels = bruno.render("DEMO-42", vim.json.encode({
    baseUrl = "http://localhost:3000",
    requests = {{name = "Read {{id}}\n{item}", path = "/items/{{id}}", method = "GET", auth = "none", status = 200}},
  }))
  check(labels["01-read-id-item.bru"] ~= nil, "Bruno handles request names with route variables")
  local collection = vim.fs.dirname(dir)
  local environment = collection .. "/environments/local.bru"
  local staging = collection .. "/environments/staging.bru"
  check(vim.fs.basename(collection) == "PR Tour" and vim.fn.filereadable(dir .. "/folder.bru") == 1
    and vim.fn.filereadable(collection .. "/bruno.json") == 1, "Bruno saves tickets under PR Tour")
  local env = table.concat(vim.fn.readfile(environment), "\n")
  local get = table.concat(vim.fn.readfile(dir .. "/01-lookup-user.bru"), "\n")
  check(env:find("vars:secret", 1, true) and env:find("userId:", 1, true)
    and get:find("{{baseUrl}}/users/{{userId}}", 1, true) and get:find("res.status: eq 200", 1, true),
    "Bruno emits local variables, bearer auth and status assertions")
  local staged = table.concat(vim.fn.readfile(staging), "\n")
  check(staged:find("userId:", 1, true) and staged:find("vars:secret", 1, true)
    and not staged:find("localhost"), "Bruno initializes staging separately")
  vim.fn.writefile({ "vars {", "  baseUrl: https://stage.example.org", "  userId: 42", "}", "",
    "vars:secret [", "  token", "]" }, staging)
  local old = S.ctx.head_ref
  S.ctx.head_ref = "dev/demo-42-lookup"
  vim.fn.maparg("<leader>rB", "n", false, true).callback()
  check(wait(function() return S.bruno_path == dir .. "-2" end)
    and vim.fn.filereadable(staging) == 1
    and table.concat(vim.fn.readfile(environment), "\n") == env, "Bruno preserves previous exports")
  S.ctx.head_ref = old
  vim.system = system
  bruno.save("DEMO-55", vim.json.encode({
    baseUrl = "http://localhost:9999",
    requests = {{name = "Fetch", method = "GET", path = "/{{userId}}/{{newId}}", auth = "none", status = 200}},
  }))
  local next_stage = table.concat(vim.fn.readfile(staging), "\n")
  check(vim.deep_equal(vim.fn.readdir(collection .. "/environments"), { "local.bru", "staging.bru" })
    and next_stage:find("https://stage.example.org", 1, true) and next_stage:find("userId: 42", 1, true)
    and next_stage:find("newId:", 1, true) and not next_stage:find("9999")
    and not table.concat(vim.fn.readfile(environment), "\n"):find("9999"),
    "Bruno adds missing IDs to shared environments without replacing values")
  vim.env.LINEAR_API_KEY = original_key
  local settings = require("pr_tour.config").options
  local output = settings.bruno_dir
  settings.bruno_dir = nil
  local batch = { baseUrl="http://localhost:3000", requests={
    {method="POST",path="/items",phase="setup",body={name="demo"},auth="bearer",status=201,
      capture={itemId="id"},cleanupId="itemId",cleanupStatus=204},
    {method="GET",path="/items/{{itemId}}?limit=10",auth="bearer",status=200},
    {method="GET",path="/items/{{otherId}}",auth="none",status=401},
  }}
  local path, folder = bruno.export("DEMO-56",batch)
  local doc = vim.json.decode(vim.fn.readfile(path)[1])
  local item = doc.paths["/items/{itemId}"]
  check(not folder and doc.openapi=="3.1.0" and item.get.responses["401"] and item.get.responses["200"]
    and item.get.parameters[1].required and item.get.parameters[2].name=="limit"
    and item.delete.responses["204"] and #item.get.security==2
    and doc.paths["/items"].post.requestBody.content["application/json"].examples.request1.value.name=="demo"
    and bruno.export("DEMO-56",batch) ~= path, "OpenAPI-only export preserves scenarios and cleanup")
  settings.bruno_dir = output
  bruno.fetch = function(_, cb) cb("Missing key") end
  local select = vim.ui.select
  vim.ui.select = function(_, _, cb) cb(nil, nil) end
  session.bruno("DEMO-59")
  check(not S.bruno_job and S.bruno_path == dir .. "-2", "Bruno cancels cleanly without a Linear key")
  vim.ui.select = select
  bruno.fetch = fetch
  local invalid = {baseUrl = "http://localhost:3000", requests = {
    {method="POST", name="Bad", path="/ok\n}\nscript:pre-request {", auth="none", status=201},
  }}
  check(not pcall(bruno.save, "DEMO-43", vim.json.encode(invalid))
    and vim.fn.isdirectory(output .. "/PR Tour/DEMO-43") == 0, "Bruno rejects injected blocks before writing")
  invalid.requests[1].path = "/ok"
  settings.bruno_dir = repo
  check(not pcall(bruno.save, "DEMO-44", vim.json.encode(invalid)), "Bruno never exports into the reviewed repo")
  settings.bruno_dir = output
  invalid.baseUrl = "https://prod.example.org"
  check(not pcall(bruno.render, "DEMO-44", vim.json.encode(invalid)), "Bruno rejects production URLs")
  check(not pcall(bruno.save, "DEMO-45", '{"requests":[],"reason":"UI only"}'),
    "Bruno skips tickets without HTTP endpoints")
end
local marks = vim.api.nvim_buf_get_extmarks(0, vim.api.nvim_create_namespace("pr_tour"), 0, -1, { details = true })
local signed, bg, labels = 0, false, {}
for _, m in ipairs(marks) do
  if m[4].sign_text then
    signed = signed + 1
    if m[4].virt_text then labels[m[2] + 1] = m[4].virt_text[1][1] end
  end
  if m[4].hl_group or m[4].line_hl_group then
    bg = true
  end
end
check(labels[3]:find("L3–11", 1, true) and labels[11]:find("End step 1", 1, true)
  and labels[6]:find("Drops expired entries", 1, true) and vim.tbl_count(labels) == 3,
  "range labels and key lines appear without extra buffer rows")
check(#S.tour.steps[1].highlights == 1, "duplicate, invalid and out-of-range highlights are ignored")
check(signed == 9 and not bg, "step lines marked in the gutter, no background that looks like a diff")

local text = table.concat(vim.api.nvim_buf_get_lines(S.buf, 0, -1, false), "\n")
check(text:find("What this change does", 1, true) and text:find("Step 1 of 3", 1, true), "sidebar shows summary and tour")
check(text:find("Step 1 of 3", 1, true) < text:find("What this change does", 1, true), "current step comes before the overview")
check(text:find("In short", 1, true) and text:gsub("%s+", " "):find("remembered for a", 1, true)
  and text:find("In short", 1, true) < text:find("Step 1 of 3", 1, true), "simplest explanation opens the sidebar")

local lv0 = require("diffview.lib").get_current_view()
local function bar(win)
  return vim.wo[win].winbar
end
check(vim.wo[lv0.cur_layout.a.id].winhighlight:find("DiffChange:PrTourDiffDel", 1, true)
  and vim.wo[lv0.cur_layout.a.id].winhighlight:find("DiffAdd:PrTourDiffDel", 1, true), "before side colored red like GitHub")
check(vim.wo[lv0.cur_layout.b.id].winhighlight:find("DiffChange:PrTourDiffAdd", 1, true), "after side colored green like GitHub")
check(vim.api.nvim_get_hl(0, { name = "PrTourDiffDel" }).bg ~= nil, "red and green come from the theme")
for _, side in ipairs({ "Add", "Del" }) do
  local line = vim.api.nvim_get_hl(0, { name = "PrTourDiff" .. side })
  local word = vim.api.nvim_get_hl(0, { name = "PrTourDiff" .. side .. "Text" })
  check(word.underline and word.sp and word.bg ~= line.bg and not word.fg and not line.fg,
    side .. " underlines changed words and preserves syntax colors")
end
local add_bg = vim.api.nvim_get_hl(0, { name = "PrTourDiffAdd" }).bg
check(bit.band(bit.rshift(add_bg, 8), 255) > bit.band(bit.rshift(add_bg, 16), 255) + 20,
  "added lines have a distinct green tint")
check(bar(lv0.cur_layout.a.id):find("BEFORE", 1, true) and bar(lv0.cur_layout.a.id):find("main", 1, true), "left pane labelled BEFORE with the base")
check(bar(lv0.cur_layout.b.id):find("AFTER", 1, true) and bar(lv0.cur_layout.b.id):find("src/cache.ts", 1, true), "right pane labelled AFTER with the file")
check(bar(S.win):find("REVIEW TOUR", 1, true) and bar(S.win):find("step 1 of 3", 1, true), "sidebar labelled with progress")
check(text:gsub("%s+", " "):find("Cache entries now expire", 1, true), "sidebar shows this file's note")

local link_cursor, link_screen_row
local function on_link()
  return vim.api.nvim_get_current_win() == S.win
    and vim.deep_equal(vim.api.nvim_win_get_cursor(S.win), link_cursor)
end
local function enter_on(needle)
  assert(vim.api.nvim_get_current_win() == S.win, "focus left the tour")
  for row, line in ipairs(vim.api.nvim_buf_get_lines(S.buf, 0, -1, false)) do
    local col = line:find(needle, 1, true)
    if col then
      link_cursor = { row, col - 1 }
      vim.api.nvim_win_set_cursor(S.win, link_cursor)
      vim.cmd.redraw()
      link_screen_row = vim.fn.winline()
      vim.api.nvim_feedkeys("\r", "x", false)
      return
    end
  end
  error("missing tour link " .. needle)
end

local lv = require("diffview.lib").get_current_view()
vim.api.nvim_set_current_win(S.win)
enter_on("Drops expired entries")
check(wait(function()
  return vim.api.nvim_win_get_cursor(lv.cur_layout.b.id)[1] == 6 and S.preview and S.preview.match
end) and on_link() and S.step == 1, "highlight previews its line without taking focus")
enter_on("api.ts:4")
check(wait(function()
  return lv.cur_entry.path == "src/api.ts" and vim.api.nvim_win_get_cursor(lv.cur_layout.b.id)[1] == 4
    and S.preview and S.preview.match
end) and on_link() and S.step == 1 and not S.visited[3], "focus stays on the caller after changing diff files")
local link_ns = vim.api.nvim_create_namespace("pr_tour_links")
check(
  #vim.api.nvim_buf_get_extmarks(S.buf, link_ns, 0, -1, {}) == 5,
  "caller links survive diff navigation"
)
enter_on("user route.ts:3")
local preview = S.preview.float
check(on_link() and vim.api.nvim_win_get_cursor(preview)[1] == 3
  and vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(preview)) == repo .. "/src/user route.ts",
  "unchanged caller previews above the tour")
S.ctx.worktree = false
enter_on("GET /users")
local blob = S.preview.float
check(on_link() and not vim.api.nvim_win_is_valid(preview) and vim.api.nvim_win_call(blob, function()
  return not vim.bo.modifiable and vim.api.nvim_get_current_line() == 'fetchUser("a");'
end), "read-only caller previews the PR blob with leading blank lines")
S.ctx.worktree = true
enter_on("← here")
check(wait(function()
  return lv.cur_entry.path == "src/cache.ts" and vim.api.nvim_win_get_cursor(lv.cur_layout.b.id)[1] == 3
    and S.preview and S.preview.match
end) and on_link() and not vim.api.nvim_win_is_valid(blob), "current frame previews without moving the tour cursor")
enter_on("2. Old plain store")
check(
  wait(function()
    return S.step == 2 and vim.api.nvim_get_current_win() == S.win and vim.api.nvim_win_get_cursor(lv.cur_layout.a.id)[1] == 5
  end),
  "step selection updates the before side without leaving the review"
)
do
  local ns = vim.api.nvim_create_namespace("pr_tour")
  local old_marks = vim.api.nvim_buf_get_extmarks(vim.api.nvim_win_get_buf(lv.cur_layout.a.id), ns, 0, -1, { details = true })
  local after = vim.api.nvim_win_get_buf(lv.cur_layout.b.id)
  check(#old_marks == 1 and old_marks[1][2] == 4 and old_marks[1][4].virt_text[1][1]:find("L5", 1, true),
    "legacy single-line step has one label on the before side")
  check(#vim.api.nvim_buf_get_extmarks(after, ns, 0, -1, {}) == 0,
    "changing steps clears the previous range and highlights")
end
check(
  wait(function()
    return S.tour.steps[2].callers
  end),
  "older tour receives a diagram"
)
vim.cmd.redraw()
check(vim.api.nvim_get_current_win() == S.win and S.step_lines[vim.fn.line(".")] == 2
  and vim.fn.winline() == link_screen_row and vim.fn.charcol(".") == 3,
  "step list keeps its screen row and cursor column after caller notes arrive")
vim.api.nvim_set_current_win(S.win)
enter_on("main()")
check(
  wait(function()
    return lv.cur_entry.path == "src/api.ts"
      and on_link() and vim.api.nvim_win_get_cursor(lv.cur_layout.a.id)[1] == 4
  end),
  "a background caller link follows the step's before side"
)
session.overview()
vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "x", false)
check(S.step == 2 and on_link() and not S.preview, "overview preserves the link and clears the preview")

session.next_step()
check(
  wait(function()
    return vim.api.nvim_buf_get_name(0):find("api.ts") ~= nil and S.cur_file == "src/api.ts"
  end),
  "step 3 opens src/api.ts and the file note follows"
)

check(vim.api.nvim_win_get_cursor(S.win)[1] == S.step_row,
  "next step still positions the tour at the step heading")
vim.api.nvim_set_current_win(S.win)
enter_on("1. Start here")
check(wait(function()
  return lv.cur_entry.path == "src/cache.ts" and lv.cur_layout.b:is_file_open()
    and vim.api.nvim_win_get_cursor(lv.cur_layout.b.id)[1] == 3
end) and vim.api.nvim_get_current_win() == S.win and S.step_lines[vim.fn.line(".")] == 1
  and vim.fn.winline() == link_screen_row, "step selection keeps the list steady when switching files")
session.goto_step(3)
check(wait(function()
  return lv.cur_entry.path == "src/api.ts" and vim.api.nvim_get_current_win() == lv.cur_layout.b.id
end), "explicit navigation can still focus the diff")

-- Single pane + before/after toggle.
session.toggle_layout()
check(wait(function()
  local v = require("diffview.lib").get_current_view()
  return v.cur_layout.a == nil and v.cur_layout.b and vim.api.nvim_win_is_valid(v.cur_layout.b.id)
end), "single-pane layout")
session.toggle_side()
check(vim.api.nvim_buf_get_name(0):find("pr%-tour://before/src/api.ts") ~= nil, "toggle shows the before version")
check(vim.api.nvim_buf_get_lines(0, 3, 4, false)[1]:find("fetch", 1, true) ~= nil, "before buffer has the original content")
session.toggle_side()
check(vim.api.nvim_buf_get_name(0):find("api.ts") and not vim.api.nvim_buf_get_name(0):find("pr%-tour://"), "toggle back to after")
check(vim.api.nvim_win_is_valid(S.win), "sidebar survives layout changes")
session.toggle_layout()

-- Plain view, fullscreen, links.
session.goto_step(1)
local pv
check(wait(function()
  pv = require("diffview.lib").get_current_view()
  return vim.api.nvim_buf_get_name(0):find("src/cache.ts", 1, true) ~= nil and vim.wo[pv.cur_layout.b.id].diff
end), "back on step 1 in diff mode")
local function aligned()
  return not vim.wo[pv.cur_layout.a.id].wrap and not vim.wo[pv.cur_layout.b.id].wrap
end
check(aligned() and vim.wo[S.win].wrap and vim.wo[S.chat_win].wrap,
  "only the diff panes disable wrapping")
local hint_filter = { bufnr = vim.api.nvim_win_get_buf(pv.cur_layout.b.id) }
vim.lsp.inlay_hint.enable(true, hint_filter)
vim.api.nvim_exec_autocmds("User", { pattern = "DiffviewDiffBufWinEnter" })
check(wait(function() return not vim.lsp.inlay_hint.is_enabled(hint_filter) end),
  "side-by-side diff suppresses inline hints")
vim.wo[pv.cur_layout.b.id].wrap = true
session.toggle_diff()
check(aligned(), "plain view clears asymmetric wrapping")
check(wait(function() return vim.lsp.inlay_hint.is_enabled(hint_filter) end),
  "plain view restores inline hints")
vim.lsp.inlay_hint.enable(false, hint_filter)
check(not vim.wo[pv.cur_layout.a.id].diff and not vim.wo[pv.cur_layout.b.id].diff, "plain view turns diff off in both panes")
check(vim.wo[pv.cur_layout.b.id].winbar:find("plain view", 1, true), "plain view shown in the pane label")
local function aligned(layout)
  for _, w in ipairs({ layout.a, layout.b }) do
    local o = vim.wo[w.id]
    if not o.diff or not o.scrollbind or not o.cursorbind or o.wrap then
      return false
    end
  end
  return true
end
vim.wo[pv.cur_layout.b.id].wrap = true
session.goto_step(2)
check(aligned(pv.cur_layout), "same-file jump restores aligned diff from plain view")
session.toggle_diff()
session.goto_step(3)
check(wait(function()
  return vim.api.nvim_buf_get_name(0):find("api.ts", 1, true) and aligned(pv.cur_layout)
    and not S.plain and vim.api.nvim_win_get_cursor(0)[1] == 4
end), "new-file jump restores aligned diff")
session.toggle_diff()
vim.api.nvim_win_call(pv.cur_layout.a.id, function()
  vim.api.nvim_win_set_cursor(0, { 4, 0 })
  vim.cmd("normal! zt")
end)
session.toggle_diff()
check(aligned(pv.cur_layout), "diff toggle restores aligned scrolling")
vim.cmd("redraw")
local old_row = vim.fn.screenpos(pv.cur_layout.a.id, 4, 1).row
local new_row = vim.fn.screenpos(pv.cur_layout.b.id, 6, 1).row
check(old_row > 0 and old_row == new_row, "unchanged fetch call lines up after two inserted lines (" .. old_row .. ", " .. new_row .. ")")
check(vim.wo[pv.cur_layout.a.id].winhighlight:find("PrTourDiffDel", 1, true), "GitHub colors kept on other files")

local zw = vim.api.nvim_get_current_win()
local before_h = vim.api.nvim_win_get_height(S.win)
local function dimensions(w)
  return { vim.api.nvim_win_get_width(w), vim.api.nvim_win_get_height(w) }
end
local function check_width(target, peer, other, other_peer)
  local original = vim.api.nvim_get_current_win()
  vim.api.nvim_set_current_win(target)
  local a, b, c, d = dimensions(target), dimensions(peer), dimensions(other), dimensions(other_peer)
  local toggle = vim.fn.maparg("<leader>wM", "n", false, true).callback
  toggle()
  check(dimensions(target)[1] > a[1] and (dimensions(peer)[1] <= 2 or vim.api.nvim_win_get_config(peer).hide) and dimensions(target)[2] == a[2]
    and vim.deep_equal(c, dimensions(other)) and vim.deep_equal(d, dimensions(other_peer))
    and vim.wo[target].winbar:find("WIDE", 1, true), "horizontal zoom keeps the other row unchanged")
  toggle()
  check(vim.deep_equal(a, dimensions(target)) and vim.deep_equal(b, dimensions(peer))
    and vim.api.nvim_get_current_win() == target, "horizontal zoom restores split widths and focus")
  vim.api.nvim_set_current_win(original)
end
local original_chat_width = vim.api.nvim_win_get_width(S.chat_win)
vim.api.nvim_win_set_width(S.chat_win, original_chat_width - 5)
check_width(zw, pv.cur_layout.a.id, S.win, S.chat_win)
check_width(pv.cur_layout.a.id, zw, S.win, S.chat_win)
check_width(S.win, S.chat_win, zw, pv.cur_layout.a.id)
check_width(S.chat_win, S.win, zw, pv.cur_layout.a.id)
vim.api.nvim_win_set_width(S.chat_win, original_chat_width)
session.toggle_width()
session.toggle_zoom()
check(vim.api.nvim_win_get_width(zw) > vim.o.columns - 15 and vim.api.nvim_win_get_config(S.win).hide,
  "fullscreen diff hides the floating panes")
check(vim.wo[zw].winbar:find("FULLSCREEN", 1, true), "fullscreen shown in the pane label")
session.toggle_zoom()
check(vim.api.nvim_win_get_height(S.win) == before_h and vim.wo[S.win].winfixheight, "layout restored after fullscreen")
local cfg = vim.api.nvim_win_get_config
check(cfg(S.win).relative == "editor" and cfg(S.chat_win).relative == "editor", "both panes float when configured")
check(vim.wo[S.win].winblend == 20 and vim.wo[S.chat_win].winblend == 20, "floating pane transparency")
check(not vim.wo[S.win].winbar:find("pane_click") and not vim.wo[S.chat_win].winbar:find("pane_click"),
  "no restore buttons on the floats")
local original_line = vim.wo[zw].statusline
session.toggle_chat()
check(vim.wo[zw].statusline:find(" Chat ", 1, true) and not vim.wo[zw].statusline:find(" Tour ", 1, true),
  "only minimized chat appears on the status line")
session.toggle_tour()
local bar = vim.wo[zw].statusline
check(not S.win and not S.chat_win and bar:find(" Chat ", 1, true) and bar:find(" Tour ", 1, true),
  "both buttons remain when both panes are hidden")
session.pane_click(2, 1, "l")
session.pane_click(1, 1, "l")
check(S.win and S.chat_win and vim.wo[zw].statusline == original_line, "buttons restore both panes and original status line")
check(vim.api.nvim_get_current_win() == S.chat_win, "restoring chat brings it to the front")
vim.api.nvim_set_current_win(zw)
do
  local original = vim.api.nvim_get_current_buf()
  local other = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_win_set_buf(zw, other)
  vim.api.nvim_feedkeys(vim.keycode("<C-j>"), "x", false)
  check(vim.api.nvim_get_current_win() == S.win, "can focus tour after a file jump")
  vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "x", false)
  check(not S.win and vim.api.nvim_get_current_win() == zw, "Esc hides tour and returns to the file")
  vim.api.nvim_set_current_win(zw)
  vim.api.nvim_feedkeys((vim.g.mapleader or "\\") .. "rt", "x", false)
  check(S.win and vim.api.nvim_win_is_valid(S.win), "can restore tour after a file jump")
  vim.api.nvim_win_set_buf(zw, original)
  vim.api.nvim_buf_call(other, function()
    check(vim.fn.maparg("<C-j>", "n", false, true).buffer ~= 1, "pane bindings leave the visited file")
  end)
  vim.api.nvim_buf_delete(other, { force = true })
end
vim.api.nvim_set_current_win(S.win)
session.toggle_zoom()
check(cfg(S.chat_win).hide and cfg(S.win).width == vim.o.columns - 2, "tour can fill the screen")
session.toggle_zoom()
check(not cfg(S.chat_win).hide and cfg(S.win).height == before_h, "float size and chat restored")
vim.api.nvim_feedkeys((vim.g.mapleader or "\\") .. "rm", "x", false)
check(cfg(S.win).relative == "" and not S.chat_win and vim.api.nvim_get_current_win() == S.win,
  "dock shortcut shows only the focused panel")
check(vim.wo[S.win].winblend == 0, "opaque docked panel")
vim.api.nvim_set_current_win(zw)
vim.api.nvim_feedkeys(vim.keycode("<C-j>"), "x", false)
check(vim.api.nvim_get_current_win() == S.win, "Ctrl-J still enters the docked tour")
session.toggle_floating()
vim.api.nvim_set_current_win(zw)

vim.api.nvim_win_set_cursor(0, { 4, 0 })
session.copy_ref(false)
check(vim.fn.getreg('"') == "src/api.ts:4", "path:line reference copied")
local links = require("pr_tour.links")
local gh = links.parse_remote("git@github.com:acme/app.git")
check(gh and gh.repo == "acme/app" and gh.github, "parses GitHub ssh remote")
local fj = links.parse_remote("ssh://forgejo@forge.example.test:2200/team/project.git")
check(fj and fj.host == "forge.example.test" and fj.repo == "team/project" and not fj.github, "parses Forgejo ssh remote")
local hs = links.parse_remote("https://forge.example.test/owner/project.git")
check(hs and hs.repo == "owner/project", "parses https remote")
local pr_ctx = { number = 7, merge_base = "aaa", head_sha = "bbb" }
check(links.web(pr_ctx, gh, { path = "src/api.ts", side = "new", first = 4, last = 6 })
  == "https://github.com/acme/app/pull/7/files#diff-" .. vim.fn.sha256("src/api.ts") .. "R4-R6", "GitHub PR link to new lines")
check(links.web(pr_ctx, gh, { path = "src/api.ts", side = "old", first = 2 }):find("L2$") ~= nil, "GitHub PR link to old line")
check(links.web({ merge_base = "aaa", head_sha = "bbb" }, hs, { path = "a b.ts", side = "new", first = 3 })
  == "https://forge.example.test/owner/project/src/commit/bbb/a%20b.ts#L3", "Forgejo permalink")

local fv = require("diffview.lib").get_current_view()
local function pos(w)
  return vim.api.nvim_win_get_position(w)
end
-- Floating layout after returning from the panel.
check(S.chat_win and vim.api.nvim_win_is_valid(S.chat_win), "chat pane open")
check(pos(S.win)[1] > pos(fv.cur_layout.a.id)[1] and pos(S.chat_win)[1] == pos(S.win)[1]
  and pos(S.chat_win)[2] < pos(S.win)[2], "chat bottom left, tour bottom right")
check(pos(fv.cur_layout.a.id)[2] < pos(fv.cur_layout.b.id)[2], "before top left, after top right")
check(vim.wo[S.chat_win].winbar:find("CHAT", 1, true), "chat pane labelled")
check(not fv.panel:is_open(), "changed-files list starts hidden")

do
  local original = vim.api.nvim_get_current_win()
  vim.api.nvim_set_current_win(S.win)
  local step = S.step
  vim.cmd.edit()
  check(vim.api.nvim_buf_line_count(S.buf) > 1 and S.step == step
    and vim.api.nvim_win_get_cursor(S.win)[1] == S.step_row, ":edit restores the active tour step")
  check(not pcall(vim.cmd.edit, "src/api.ts") and vim.api.nvim_get_current_buf() == S.buf,
    "tour pane resists accidental buffer replacement")
  for _ = 1, 8 do
    vim.api.nvim_feedkeys(vim.keycode("<C-h><C-k><C-l><C-j>"), "mx", false)
    assert(vim.api.nvim_get_current_win() == S.win)
  end
  check(vim.b[S.buf].minianimate_disable and S.step == step, "rapid pane switches preserve the step")
  vim.api.nvim_set_current_win(original)
end
local cw = vim.api.nvim_get_current_win()
session.toggle_files()
check(fv.panel:is_open() and vim.api.nvim_get_current_win() == cw, "changed-files list shown, focus kept")
check(vim.wo[fv.panel.winid].winbar:find("CHANGED FILES", 1, true), "changed-files list labelled")
session.toggle_files()
check(not fv.panel:is_open(), "changed-files list hidden again")

-- A stand-in for the user's explorer mapping: opens a window like snacks' explorer.
local explorer_win
vim.keymap.set("n", "<leader>e", function()
  vim.cmd("topleft vsplit")
  explorer_win = vim.api.nvim_get_current_win()
  local b = vim.api.nvim_create_buf(false, true)
  vim.bo[b].filetype = "snacks_picker_list"
  vim.api.nvim_win_set_buf(explorer_win, b)
end)
local function explorer_open()
  return explorer_win and vim.api.nvim_win_is_valid(explorer_win)
end
vim.api.nvim_set_current_win(fv.cur_layout.b.id)
check(wait(function()
  local em = vim.fn.maparg("<leader>e", "n", false, true)
  return em.buffer == 1 and em.desc:find("pr-tour", 1, true)
end), "<leader>e taken back from diffview in diff panes")
session.toggle_explorer()
check(explorer_open() and pos(explorer_win)[2] == 0 and vim.api.nvim_win_get_height(explorer_win) > vim.o.lines - 6,
  "explorer full height on the far left")
vim.api.nvim_set_current_win(fv.cur_layout.b.id)
session.toggle_explorer()
check(not explorer_open(), "explorer hidden again")

vim.api.nvim_set_current_win(fv.cur_layout.b.id)
session.toggle_tour()
check(S.win == nil and vim.api.nvim_win_is_valid(S.chat_win), "tour pane hidden, chat kept")
session.toggle_tour()
check(S.win and vim.api.nvim_win_is_valid(S.win) and pos(S.win)[2] > pos(S.chat_win)[2]
  and vim.api.nvim_get_current_win() == fv.cur_layout.b.id, "tour pane back on the right, focus kept")

session.toggle_chat()
check(S.chat_win == nil and vim.api.nvim_win_is_valid(S.win), "chat pane hidden, tour kept")
session.toggle_chat()
check(S.chat_win and vim.api.nvim_win_is_valid(S.chat_win) and pos(S.chat_win)[2] < pos(S.win)[2], "chat pane back on the left")

session.toggle_explorer()
check(explorer_open(), "explorer open before diff-only")
local explorer_size = dimensions(explorer_win)
check_width(fv.cur_layout.b.id, fv.cur_layout.a.id, S.win, S.chat_win)
check(vim.deep_equal(explorer_size, dimensions(explorer_win)), "horizontal zoom keeps explorer size")
vim.api.nvim_set_current_win(fv.cur_layout.b.id)
session.toggle_diff_only()
check(wait(function()
  return S.win == nil and S.chat_win == nil and not explorer_open() and #vim.api.nvim_tabpage_list_wins(0) == 2
end), "diff-only view shows just the two diffs")
session.toggle_diff_only()
check(wait(function()
  return S.win and vim.api.nvim_win_is_valid(S.win) and S.chat_win and vim.api.nvim_win_is_valid(S.chat_win) and explorer_open()
end), "tour, chat and explorer come back")
check(explorer_open() and vim.api.nvim_win_get_height(explorer_win) > vim.o.lines - 6, "explorer still full height")
check(table.concat(vim.api.nvim_buf_get_lines(S.buf, 0, -1, false), "\n"):find("In short", 1, true) ~= nil, "tour text kept while hidden")
session.toggle_explorer()
vim.keymap.del("n", "<leader>e")

-- Keys aren't listed in the tour pane; the key hints (which-key) show them from the
-- mappings' descriptions.
local sidebar_text = table.concat(vim.api.nvim_buf_get_lines(S.buf, 0, -1, false), "\n")
check(not sidebar_text:find("## Keys", 1, true), "no key list in the tour pane")
local missing = {}
vim.api.nvim_buf_call(vim.api.nvim_win_get_buf(require("diffview.lib").get_current_view().cur_layout.b.id), function()
  for name, lhs in pairs(require("pr_tour.config").options.keys) do
    local m = vim.fn.maparg(lhs, "n", false, true)
    if m.buffer ~= 1 or not (m.desc or ""):find("^pr%-tour: ") then
      table.insert(missing, name)
    end
  end
end)
check(#missing == 0, "every shortcut has a hint" .. (#missing > 0 and (" (missing: " .. table.concat(missing, ", ") .. ")") or ""))

-- Questions never change the tour.
check(wait(function()
  local c = S.tour.steps[3].callers
  return c and c[2] == "└─ fetchUser  ← here" and not S.flowing[3]
end), "a step without a call diagram gets one in the background")
check(S.tour.steps[2].callers ~= nil, "visited steps all get one")
local before = vim.json.encode(S.tour.steps)
session.ask("What happens after expiry?")
check(wait(function()
  return S.chat[1] and S.chat[1].a ~= nil
end), "question answered")
check(S.chat[1].a:find("undefined", 1, true), "answer text recorded")
check(vim.json.encode(S.tour.steps) == before, "asking leaves the tour unchanged")

vim.api.nvim_set_current_win(S.chat_win)
vim.api.nvim_win_set_cursor(S.chat_win, { 1, 0 })
vim.api.nvim_set_current_win(fv.cur_layout.a.id)
vim.api.nvim_feedkeys(vim.keycode("<C-j>"), "mx", false)
check(vim.api.nvim_get_current_win() == S.chat_win and vim.fn.line(".") == vim.fn.line("$"),
  "Ctrl-J goes to the bottom of built-in chat")

-- <leader>rr adds the line reference to the chat input and stays in the diff.
vim.api.nvim_set_current_win(fv.cur_layout.b.id)
vim.api.nvim_win_set_cursor(0, { 3, 0 })
local here = vim.api.nvim_get_current_win()
session.ref_to_chat(false)
check(wait(function()
  return vim.api.nvim_buf_get_lines(S.chat_buf, -2, -1, false)[1]:find(":3`", 1, true) ~= nil
end) and vim.api.nvim_get_current_win() == here, "line reference added to the chat, cursor stays")
check(S.ref_code and S.ref_code[1] and S.ref_code[1].code ~= "", "referenced code kept for the question")
vim.api.nvim_buf_set_lines(S.chat_buf, -2, -1, false, { "" })
S.ref_code = nil

-- Asking from a diff line goes to the chat input; Enter sends what's typed there.
vim.api.nvim_set_current_win(fv.cur_layout.b.id)
vim.api.nvim_win_set_cursor(0, { 2, 0 })
session.ask()
check(wait(function()
  return vim.api.nvim_get_current_win() == S.chat_win
end), "ask moves to the chat input")
vim.cmd("stopinsert")
local chat_lines = vim.api.nvim_buf_get_lines(S.chat_buf, 0, -1, false)
check(table.concat(chat_lines, "\n"):find("What happens after expiry?", 1, true), "chat shows the earlier question")
check(table.concat(chat_lines, "\n"):find(":2 ·", 1, true), "chat input says which line it's about")
vim.api.nvim_buf_set_lines(S.chat_buf, -2, -1, false, { "Why a TTL here?" })
session.send_chat()
check(S.chat[2] and S.chat[2].q == "Why a TTL here?" and S.chat[2].where and S.chat[2].where:find(":2$"), "chat question sent with its line")
check(wait(function()
  return S.chat[2].a ~= nil
end), "chat question answered")
check(vim.api.nvim_buf_get_lines(S.chat_buf, -2, -1, false)[1] == "", "chat input cleared after sending")

-- Explaining a file without notes adds a note only.
require("diffview.lib").get_current_view():set_file_by_path("src/cache.test.ts", true)
check(wait(function()
  return S.cur_file == "src/cache.test.ts"
end), "opening another file updates the file section")
session.explain_file()
check(wait(function()
  return S.tour.files["src/cache.test.ts"] ~= nil
end), "file explanation generated")
check(vim.json.encode(S.tour.steps) == before, "explaining leaves the steps unchanged")
check(wait(function()
  local f = S.tour.files["src/cache.test.ts"]
  return f and f.purpose == "Unit tests for the cache module." and not S.explaining["src/cache.test.ts"]
end), "file purpose recorded")
local tt = table.concat(vim.api.nvim_buf_get_lines(S.buf, 0, -1, false), "\n"):gsub("%s+", " ")
check(tt:find("## This file", 1, true) and tt:find("**The file:** Unit tests for the cache module.", 1, true)
  and tt:find("**What changed:** The test covers expiry", 1, true), "tour pane says what the file is, then what changed")
check(tt:find("**Terms:** - `TTL`: how long an entry stays valid", 1, true), "glossary of unclear terms shown")
check(tt:find("## This file", 1, true) < tt:find("## All steps", 1, true), "file section near the top")
-- Files from the tour without a purpose get one in the background when shown.
check(wait(function()
  local f = S.tour.files["src/cache.ts"]
  return f and f.purpose ~= nil and f.summary == "Cache entries now expire."
end), "missing purpose filled in automatically, tour's own note kept")

-- A PR that isn't checked out is reviewed from a worktree at its head (LSP works there).
local gitm = require("pr_tour.git")
local base_sha = vim.trim(vim.fn.system({ "git", "rev-parse", "main" }))
local wctx = { root = repo, head_sha = base_sha, head_ref = "main", number = 7 }
local wdir, created = gitm.review_worktree(wctx)
local expect_dir = vim.fn.fnamemodify(repo, ":h") .. "/.worktrees/" .. vim.fn.fnamemodify(repo, ":t") .. "-pr-7"
check(created and wdir == expect_dir and vim.trim(vim.fn.system({ "git", "-C", wdir, "rev-parse", "HEAD" })) == base_sha,
  "review worktree made at the PR head")
local wdir2, created2 = gitm.review_worktree(wctx)
check(wdir2 == wdir and not created2, "review worktree reused")
local feature_sha = vim.trim(vim.fn.system({ "git", "rev-parse", "feature" }))
check(gitm.review_worktree({ root = repo, head_sha = feature_sha, head_ref = "feature", number = 8 }) == repo,
  "an existing checkout of the head is used as is")
vim.fn.system({ "git", "worktree", "remove", "--force", wdir })
vim.fn.delete(vim.fn.fnamemodify(wdir, ":h"), "d")

-- Reopen: stored tour is reused, no model call.
session.close()
check(session._state() == nil, "closed")
check(vim.b[save_buf].autoformat and vim.bo[save_buf].fixendofline
  and #vim.api.nvim_get_autocmds({ buffer = save_buf, event = "BufWritePre" }) == 3,
  "closing review restores formatting and pre-save hooks")
vim.api.nvim_buf_delete(save_buf, { force = true })
vim.api.nvim_buf_delete(outside, { force = true })
os.remove(save_file)
do
  local previous = tour.load(S.ctx)
  local fresh = vim.deepcopy(previous)
  fresh.summary = "Regenerated version"
  tour.save(S.ctx, fresh, true)
  check(#tour.history(repo) == 2 and tour.load(S.ctx).summary == fresh.summary, "regeneration preserves older tours")
  local select = vim.ui.select
  vim.ui.select = function(items, _, cb)
    for _, item in ipairs(items) do
      if item.tour.summary == previous.summary then
        return cb(item)
      end
    end
  end
  vim.cmd("PrTour history")
  vim.ui.select = select
  vim.cmd.edit()
  check(table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n"):find(previous.steps[1].title, 1, true),
    "saved steps readable outside a review")
  vim.cmd.tabclose()
  tour.save(S.ctx, previous, true)
end
session.start({})
S = session._state()
check(S.tour ~= nil and S.job == nil, "stored tour loaded without calling a model")
dismiss_overview()
require("pr_tour.config").options.overview_on_start = false
check(S.tour.files["src/cache.test.ts"] ~= nil, "added file note was persisted")
-- Regression: with a ready tour, step 1 used to fire before diffview listed the files,
-- and diffview's first file (src/api.ts) stayed on screen instead of step 1's.
check(wait(function()
  return vim.api.nvim_buf_get_name(0):find("src/cache.ts", 1, true) ~= nil and vim.api.nvim_win_get_cursor(0)[1] == 3
end), "ready tour opens on step 1's file and line")
session.toggle_diff_only()
session.generate({ provider = "fake", model = "m1" })
check(not S.diff_only and S.win and S.chat_win and vim.api.nvim_win_get_height(S.win) > 2
  and vim.api.nvim_win_get_height(S.chat_win) > 2, "new tour opens the bottom row from diff-only mode")
check(wait(function() return not S.job end), "rebuild completes with the bottom row open")
session.close()

-- With an explorer mapping, the review opens with the explorer instead of the file list.
local start_explorer
vim.keymap.set("n", "<leader>e", function()
  vim.cmd("topleft vsplit")
  start_explorer = vim.api.nvim_get_current_win()
  local b = vim.api.nvim_create_buf(false, true)
  vim.bo[b].filetype = "snacks_picker_list"
  vim.api.nvim_win_set_buf(start_explorer, b)
end)
session.start({})
check(wait(function()
  local v = require("diffview.lib").get_current_view()
  return start_explorer and vim.api.nvim_win_is_valid(start_explorer) and v and not v.panel:is_open()
end), "review opens with the explorer")
check(wait(function()
  return vim.api.nvim_buf_get_name(0):find("src/cache.ts", 1, true) ~= nil
end), "focus goes back to the diff")
session.close()

-- The initial model picker must survive Diffview opening its first file and
-- the explorer's delayed focus changes. A real UI cancels on focus loss.
do
  os.remove(tour.path(S.ctx))
  start_explorer = nil
  local providers = require("pr_tour.providers")
  local select, models = vim.ui.select, providers.models
  local popup, choose
  providers.models = function(_, cb) cb(nil, { "m1" }) end
  vim.ui.select = function(items, _, cb)
    if type(items[1]) == "table" then
      return cb(providers.get("fake"))
    end
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "wipe"
    popup = vim.api.nvim_open_win(buf, true, {
      relative = "editor", row = 1, col = 1, width = 20, height = 3,
    })
    choose = cb
  end
  session.start({})
  S = session._state()
  check(wait(function() return popup ~= nil end), "startup picker opens")
  vim.wait(350, function() return start_explorer ~= nil end, 10)
  local focused = vim.api.nvim_get_current_win() == popup
  check(focused and not start_explorer, "startup picker keeps focus until model selection")
  vim.api.nvim_win_close(popup, true)
  vim.ui.select, providers.models = select, models
  choose(focused and "m1" or nil)
  check(not S.error and wait(function()
    return S.tour and start_explorer and S.cur_file == "src/cache.ts"
      and vim.api.nvim_win_get_cursor(0)[1] == 3
  end),
    "first model selection generates the summary and opens the explorer")
  session.close()
end
vim.keymap.del("n", "<leader>e")

-- Tour handed over by an agent; a stale one is flagged and not stored.
local handed = vim.fn.tempname() .. ".json"
vim.fn.writefile({ vim.json.encode({ head_sha = "deadbeef", summary = "From T3.", steps = { { title = "x", file = "src/api.ts", line = 1 } } }) }, handed)
session.start({ tour_file = handed })
S = session._state()
check(S.tour and S.tour.summary == "From T3.", "agent-written tour loaded")
check(S.stale == "deadbeef", "tour for another commit is flagged stale")
session.close()

local bad = vim.fn.tempname() .. ".json"
vim.fn.writefile({ '{"summary": "no steps"}' }, bad)
session.start({ tour_file = bad, provider = "fake", model = "m1" })
S = session._state()
check(S.error and S.error:find("missing steps"), "invalid tour file reports why")
wait(function()
  return S.tour ~= nil
end)
session.close()

-- A giant first file must never reach Diffview, even via a handed-over tour.
do
  local sample = repo .. "/.xdg-data/large-review"
  vim.fn.mkdir(sample .. "/src", "p")
  local function git(...)
    local r = vim.system({ "git", "-c", "user.name=Test", "-c", "user.email=test@example.com", ... },
      { cwd = sample, text = true }):wait()
    assert(r.code == 0, r.stderr)
    return vim.trim(r.stdout)
  end
  git("init", "-qb", "main")
  git("commit", "-qm", "Base", "--allow-empty")
  git("checkout", "-qb", "feature")
  vim.fn.writefile({ "before", "after" }, sample .. "/src/api.ts")
  vim.fn.writefile({ "small" }, sample .. "/src/cache.test.ts")
  git("add", "src")
  git("commit", "-qm", "Small files")
  local small = git("rev-parse", "HEAD")
  local big = "000 large [1].txt"
  local content = "LARGE_SENTINEL" .. string.rep("x", 600000)
  vim.fn.writefile({ content }, sample .. "/" .. big)
  git("add", "--", ":(literal)" .. big)
  git("commit", "-qm", "Add large fixture")
  local reverse = { root = sample, merge_base = git("rev-parse", "HEAD"), head_sha = small, worktree = false }
  check(not gitm.scan_sizes(reverse, 512 * 1024) and reverse.skipped[big],
    "large deletion is caught from the old blob alone")
  vim.fn.writefile({ "small" }, sample .. "/" .. big)
  vim.fn.writefile({ content }, sample .. "/src/cache.test.ts")
  vim.fn.writefile({ vim.json.encode({
    summary = "Mixed sizes",
    steps = {
      { title = "Large", file = big, line = 1 },
      { title = "Small", file = "src/api.ts", line = 2 },
    },
  }) }, handed)
  session.start({ cwd = sample, tour_file = handed, provider = "fake", model = "m1" })
  S = session._state()
  check(S.ctx.skipped[big] and S.ctx.skipped["src/cache.test.ts"], "large committed and local files skipped")
  check(wait(function()
    local v = require("diffview.lib").get_current_view()
    return v and v.cur_entry and v.cur_entry.path == "src/api.ts" and v.files:len() == 1
      and v.cur_layout:is_files_loaded() and vim.api.nvim_buf_get_name(0):find("src/api.ts", 1, true)
  end), "oversized first step skipped before opening the diff")
  check(vim.fn.bufnr(sample .. "/" .. big) == -1, "large file never opened as a buffer")
  check(gitm.file_diff(S.ctx, big) == "" and not gitm.show_base(reverse, big)
    and not tour.tour_prompt(S.ctx):find("LARGE_SENTINEL", 1, true), "large contents excluded from prompts")
  check(table.concat(vim.api.nvim_buf_get_lines(S.buf, 0, -1, false), "\n"):gsub("%s+", " "):find(big, 1, true),
    "tour identifies skipped large files")
  check(tour.load(S.ctx) and not tour.load({ root = sample, head_sha = S.ctx.head_sha }),
    "size-filtered tours have their own cache")
  session.close()
  local settings = require("pr_tour.config").options
  local limit = settings.max_file_bytes
  settings.max_file_bytes = 1
  session.start({ cwd = sample, provider = "fake", model = "m1" })
  check(session._state() == nil, "all oversized changes leave the diff closed")
  settings.max_file_bytes = limit
  vim.cmd.cd(repo)
end

-- Scope Roslyn analysis to open documents only for review clients.
do
  local lspm = require("pr_tour.lsp")
  local original, seen = vim.lsp.start, {}
  vim.lsp.start = function(config) table.insert(seen, config) end
  local section = "csharp|background_analysis"
  local config = { name = "roslyn_ls", settings = { [section] = {
    dotnet_analyzer_diagnostics_scope = "fullSolution",
    dotnet_compiler_diagnostics_scope = "fullSolution",
  } } }
  vim.cmd("tabnew " .. vim.fn.fnameescape(repo .. "/Example.cs"))
  lspm.defer(repo, function() end)
  vim.lsp.start(config)
  lspm.start()
  vim.lsp.start(config)
  lspm.release()
  vim.lsp.start = original
  check(#seen == 2 and seen[1].settings[section].dotnet_analyzer_diagnostics_scope == "openFiles"
    and seen[2].settings[section].dotnet_compiler_diagnostics_scope == "openFiles",
    "Roslyn checks open files on startup and subsequent attachments")
  check(config.settings[section].dotnet_analyzer_diagnostics_scope == "fullSolution",
    "normal Roslyn configuration is unchanged")
  vim.cmd.tabclose()
end

-- Language servers in a review start on first use, not when a file opens.
do
  local lspm = require("pr_tour.lsp")
  local started, ready_sent = 0, false
  local function fake(dispatchers)
    started = started + 1
    local closing = false
    return {
      request = function(method, _, cb)
        if method == "initialize" then
          cb(nil, { capabilities = { hoverProvider = true } })
          vim.defer_fn(function()
            ready_sent = true
            dispatchers.server_request("workspace/projectInitializationComplete", {})
          end, 200)
        elseif method == "shutdown" then
          cb(nil, nil)
        end
        return true, 1
      end,
      notify = function(method)
        if method == "exit" and not closing then
          closing = true
          vim.schedule(function() dispatchers.on_exit(0, 0) end)
        end
        return true
      end,
      is_closing = function() return closing end,
      terminate = function()
        if not closing then
          closing = true
          dispatchers.on_exit(0, 15)
        end
      end,
    }
  end
  local ran_after_ready
  vim.lsp.config("pr_tour_fake", {
    cmd = fake,
    filetypes = { "pr_tour_fake" },
    root_dir = function(_, on_dir) on_dir(repo) end,
    handlers = { ["workspace/projectInitializationComplete"] = function() return vim.NIL end },
  })
  vim.api.nvim_create_autocmd("LspAttach", {
    callback = function(a)
      vim.keymap.set("n", "K", function() ran_after_ready = ready_sent end, { buffer = a.buf })
    end,
  })
  lspm.defer(repo, function() end)
  vim.lsp.enable("pr_tour_fake")
  vim.cmd("tabnew " .. vim.fn.fnameescape(repo .. "/lazy.txt"))
  vim.bo.filetype = "pr_tour_fake"
  local b = vim.api.nvim_get_current_buf()
  check(started == 0 and #vim.lsp.get_clients({ bufnr = b }) == 0, "no language server when a review file opens")
  check(wait(function()
    return (vim.fn.maparg("K", "n", false, true).desc or ""):find("start the language server", 1, true)
  end), "K is set to start it")
  check(started == 0, "still no language server")
  vim.api.nvim_feedkeys("K", "x", false)
  check(wait(function() return #vim.lsp.get_clients({ bufnr = b }) > 0 end), "K starts the server")
  wait(function()
    vim.api.nvim_feedkeys("", "x", false) -- run keys queued by the replay
    return ran_after_ready ~= nil
  end)
  check(ran_after_ready, "K runs once the project has loaded")
  vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/lazy2.txt"))
  vim.bo.filetype = "pr_tour_fake"
  check(wait(function() return #vim.lsp.get_clients({ bufnr = 0 }) > 0 end), "later files attach normally")
  check(vim.deep_equal(lspm.running(), { "pr_tour_fake" }), "running servers listed")
  lspm.toggle()
  check(wait(function() return #vim.lsp.get_clients({ name = "pr_tour_fake" }) == 0 end), "toggle stops the server")
  check((vim.fn.maparg("K", "n", false, true).desc or ""):find("start the language server", 1, true),
    "K starts it again after stopping")
  local n_before = started
  lspm.toggle()
  check(wait(function() return #vim.lsp.get_clients({ bufnr = 0 }) > 0 end) and started == n_before + 1,
    "toggle starts it again")
  lspm.release()

  -- A definition jump replaces the visible buffer without changing Diffview's entry.
  local target = vim.api.nvim_get_current_buf()
  session.start({ provider = "fake", model = "m1" })
  S = session._state()
  check(wait(function()
    return S.step == 1 and vim.api.nvim_buf_get_name(0):find("src/cache.ts", 1, true)
  end), "review ready for a definition jump")
  local after = vim.api.nvim_get_current_win()
  vim.lsp.util.show_document({ uri = vim.uri_from_bufnr(target) }, "utf-16", { focus = true })
  check(vim.api.nvim_get_current_win() == after and vim.api.nvim_get_current_buf() == target
    and #vim.lsp.get_clients({ bufnr = target }) > 0, "LSP jump opens an attached file in the after pane")
  local function mapped(lhs, mode)
    return (vim.fn.maparg(lhs, mode, false, true).desc or ""):find("pr-tour:", 1, true)
  end
  check(mapped("<leader>rL", "n") and mapped("<leader>rr", "x"), "review shortcuts follow the definition")
  session.ref_to_chat(false)
  check(S.ref_code and S.ref_code[1].ref == "lazy2.txt:1", "reference uses the visible definition")
  local layout = require("diffview.lib").get_current_view().cur_layout
  vim.api.nvim_win_set_buf(after, layout.b.file.bufnr)
  check(wait(function() return aligned(layout) end), "returning from a definition restores diff alignment")
  vim.lsp.util.show_document({ uri = vim.uri_from_bufnr(target) }, "utf-16", { focus = true })
  session.goto_step(1)
  check(wait(function()
    local buf = vim.api.nvim_win_get_buf(after)
    return vim.api.nvim_buf_get_name(buf):find("src/cache.ts", 1, true)
  end), "revisiting the step restores the after pane")
  local function recovered()
    return layout.a:is_file_open() and layout.b:is_file_open() and aligned(layout)
      and vim.api.nvim_get_current_win() == layout.b.id and vim.fn.line(".") == 3
  end
  vim.lsp.util.show_document({ uri = vim.uri_from_bufnr(target) }, "utf-16", { focus = true })
  vim.api.nvim_feedkeys((vim.g.mapleader or "\\") .. "rz", "x", false)
  check(wait(recovered), "reset shortcut recovers the step after gd")
  local scratch = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_lines(scratch, 0, -1, false, { "unsaved" })
  vim.api.nvim_win_set_buf(layout.a.id, scratch)
  vim.cmd("tabnew")
  local other = vim.api.nvim_get_current_tabpage()
  vim.cmd("TourBack")
  check(wait(recovered) and vim.bo[scratch].modified and vim.api.nvim_tabpage_is_valid(other),
    "recover from another tab without losing edits in a replaced before pane")
  vim.api.nvim_buf_delete(scratch, { force = true })
  vim.api.nvim_win_close(layout.b.id, true)
  session.goto_step(1)
  check(wait(recovered), "step navigation recovers a closed after pane")
  vim.cmd("only")
  vim.cmd("TourBack")
  check(wait(recovered) and S.win and vim.api.nvim_win_is_valid(S.win), "recover diff and bottom after :only")
  if S.floating then session.toggle_floating() end
  vim.api.nvim_set_current_win(S.win or S.chat_win)
  vim.cmd("only")
  vim.cmd("TourBack")
  check(wait(recovered), "recover when only the dock survives")
  vim.cmd("bdelete")
  vim.cmd("TourBack")
  check(wait(recovered), "recover after deleting the working buffer")
  vim.cmd("bwipeout")
  vim.cmd("TourBack")
  check(wait(recovered), "recover after wiping the working buffer")
  vim.api.nvim_win_close(layout.a.id, true)
  session.goto_step(3)
  check(wait(function()
    return layout.a:is_file_open() and layout.b:is_file_open() and aligned(layout)
      and vim.api.nvim_buf_get_name(0):find("src/api.ts", 1, true)
  end), "recover a closed before pane while changing steps")
  session.close()
  vim.lsp.enable("pr_tour_fake", false)
  for _, c in ipairs(vim.lsp.get_clients({ name = "pr_tour_fake" })) do
    c:stop(true)
  end
  vim.cmd("tabclose")
end

-- JSON extraction from chatty replies.
check(tour.extract_json('Sure!\n```json\n{"a":1}\n```\nDone') ~= nil, "extracts fenced JSON")
check(tour.extract_json('prefix {"a":"}"} suffix') ~= nil, "extracts JSON with braces in strings")

io.stdout:write(failures == 0 and "\nall passed\n" or ("\n%d failed\n"):format(failures))
vim.cmd(failures == 0 and "qa!" or "cq!")
