-- PR review tools for CodeCompanion. Only pushes require a second confirmation.
local M = {}

---@type PrTourContext|nil set by the session
M.ctx = nil

---"owner/repo" of the PR under review, or nil when it isn't a GitHub PR.
function M.repo()
  local url = M.ctx and M.ctx.url
  return url and url:match("github%.com/([^/]+/[^/]+)/pull/%d+")
end

function M.available()
  return M.ctx ~= nil and M.ctx.number ~= nil and M.repo() ~= nil and vim.fn.executable("gh") == 1
end

---Run `gh api`, decoding JSON output.
---@param args string[]
---@param body table|nil sent as the JSON request body
---@param cb fun(err: string|nil, data: any)
function M.api(args, body, cb)
  local cmd = vim.list_extend({ "gh", "api" }, args)
  if body then
    vim.list_extend(cmd, { "--input", "-" })
  end
  vim.system(cmd, { cwd = M.ctx.root, stdin = body and vim.json.encode(body) or nil, text = true }, function(r)
    if r.code ~= 0 then
      return cb(vim.trim(r.stderr ~= "" and r.stderr or r.stdout or "gh failed"))
    end
    local ok, data = pcall(vim.json.decode, r.stdout ~= "" and r.stdout or "null", { luanil = { object = true } })
    cb(nil, ok and data or r.stdout)
  end)
end

local function base()
  return ("repos/%s"):format(M.repo())
end

---What a comment call will do, in words (for the approval prompt and the model).
function M.describe(args)
  local where
  if args.reply_to then
    where = "as a reply to comment " .. tostring(args.reply_to)
  elseif args.path and args.line then
    local lines = args.start_line and args.start_line < args.line and (args.start_line .. "-" .. args.line) or args.line
    where = ("on `%s:%s`%s"):format(args.path, lines, args.side == "old" and " (old side)" or "")
  else
    where = "on the PR conversation"
  end
  return ("Post a comment on PR #%d %s"):format(M.ctx.number, where)
end

---The GitHub request for a comment call: path and JSON body.
function M.request(args)
  local n = M.ctx.number
  if args.reply_to then
    return ("%s/pulls/%d/comments/%s/replies"):format(base(), n, tostring(args.reply_to)), { body = args.body }
  end
  if args.path and args.line then
    local req = {
      body = args.body,
      commit_id = M.ctx.pushed_sha or M.ctx.head_sha,
      path = args.path,
      line = args.line,
      side = args.side == "old" and "LEFT" or "RIGHT",
    }
    if args.start_line and args.start_line < args.line then
      req.start_line = args.start_line
      req.start_side = req.side
    end
    return ("%s/pulls/%d/comments"):format(base(), n), req
  end
  return ("%s/issues/%d/comments"):format(base(), n), { body = args.body }
end

local function fail(msg)
  return { status = "error", data = msg }
end

local function done(text)
  return { status = "success", data = { for_llm = text } }
end

local function add_output(self, stdout, meta)
  local out = stdout[#stdout]
  local text = type(out) == "table" and (out.for_llm or vim.inspect(out)) or tostring(out)
  meta.tools.chat:add_tool_output(self, { content = text })
end

local function add_error(self, stderr, meta)
  meta.tools.chat:add_tool_output(self, { content = vim.iter(stderr):flatten():join("\n") })
end

-- Read the PR's existing comments: line comments with their ids (for replies) and the
-- conversation.
M.comments_tool = {
  name = "pr_comments",
  kind = "read",
  cmds = {
    function(_, args, opts)
      local cb = vim.schedule_wrap(opts.output_cb)
      local which = type(args) == "table" and args.which or "all"
      if not M.available() then
        return cb(fail("This review isn't a GitHub PR, or `gh` isn't installed."))
      end
      local n = M.ctx.number
      M.api({ "--paginate", ("%s/pulls/%d/comments?per_page=100"):format(base(), n) }, nil, function(err, line_comments)
        if err then
          return cb(fail("gh: " .. err))
        end
        M.api({ "--paginate", ("%s/issues/%d/comments?per_page=100"):format(base(), n) }, nil, function(err2, talk)
          if err2 then
            return cb(fail("gh: " .. err2))
          end
          local out = {}
          if which == "conversation" then
            line_comments = {}
          elseif which == "line" then
            talk = {}
          end
          for _, c in ipairs(type(line_comments) == "table" and line_comments or {}) do
            table.insert(out, ("[id %s]%s %s on %s:%s\n%s"):format(
              c.id,
              c.in_reply_to_id and (" reply to " .. c.in_reply_to_id) or "",
              c.user and c.user.login or "?",
              c.path,
              c.line or c.original_line or "?",
              c.body
            ))
          end
          for _, c in ipairs(type(talk) == "table" and talk or {}) do
            table.insert(out, ("[conversation] %s\n%s"):format(c.user and c.user.login or "?", c.body))
          end
          cb(done(#out == 0 and "No comments on this PR yet." or table.concat(out, "\n\n")))
        end)
      end)
    end,
  },
  schema = {
    type = "function",
    ["function"] = {
      name = "pr_comments",
      description = "List the comments already on the pull request under review: line comments "
        .. "(with ids, for replying) and the conversation.",
      -- At least one property: an empty table is sent as a JSON array, which models reject.
      parameters = {
        type = "object",
        properties = {
          which = {
            type = "string",
            enum = { "all", "line", "conversation" },
            description = "Which comments: all (default), line comments only, or the conversation only.",
          },
        },
      },
    },
  },
  output = {
    cmd_string = function()
      return "pr_comments"
    end,
    success = add_output,
    error = add_error,
  },
}

-- Post a comment as the user: on a line or range of a changed file, as a reply to a line
-- comment, or on the PR conversation.
M.comment_tool = {
  name = "pr_comment",
  opts = {},
  cmds = {
    function(self, args, opts)
      local cb = vim.schedule_wrap(opts.output_cb)
      if not M.available() then
        return cb(fail("This review isn't a GitHub PR, or `gh` isn't installed."))
      end
      if type(args.body) ~= "string" or vim.trim(args.body) == "" then
        return cb(fail("The comment needs a body."))
      end
      local path, req = M.request(args)
      M.api({ "-X", "POST", path }, req, function(err, data)
        if err then
          return cb(fail("GitHub refused the comment: " .. err))
        end
        cb(done(("Posted. %s"):format(type(data) == "table" and data.html_url or "")))
      end)
    end,
  },
  schema = {
    type = "function",
    ["function"] = {
      name = "pr_comment",
      description = "Post a review comment on the pull request under review, as the user. "
        .. "Give path and line to comment on a line of a changed file (side 'new' for the "
        .. "changed file, 'old' for removed lines; start_line for a range), reply_to to answer "
        .. "an existing line comment (ids from pr_comments), or neither for the PR conversation. "
        .. "Post only when explicitly requested. Write it the way they would: short, "
        .. "specific and polite.",
      parameters = {
        type = "object",
        properties = {
          body = { type = "string", description = "The comment, in Markdown." },
          path = { type = "string", description = "Repo-relative path of a changed file." },
          line = { type = "integer", description = "Line to comment on (1-based, in that side's file)." },
          start_line = { type = "integer", description = "First line, for a multi-line comment." },
          side = { type = "string", enum = { "new", "old" }, description = "new (default) or old." },
          reply_to = { type = "integer", description = "Id of a line comment to reply to." },
        },
        required = { "body" },
      },
    },
  },
  output = {
    prompt = function(self)
      local args = self.args or {}
      local quoted = ("> " .. (args.body or "")):gsub("\n", "\n> ")
      return ("%s?\n\n%s"):format(M.describe(args), quoted)
    end,
    cmd_string = function(self)
      return M.describe(self.args or {})
    end,
    success = add_output,
    error = add_error,
    rejected = function(self, meta)
      require("codecompanion.interactions.chat.tools.builtin.helpers").rejected(
        self,
        vim.tbl_extend("force", { message = "The user didn't approve this comment; it wasn't posted" }, meta or {})
      )
    end,
  },
}

-- Editing and committing. The chat edits the review checkout directly (you see it live in
-- the diff). Bind each Git operation to the checkout that started it.

---Can the chat change files? Only when the review's right side is real files.
function M.can_edit()
  return M.ctx ~= nil and M.ctx.worktree == true
end

---Can the chat commit and push? Needs real files and a branch on origin we can push to
---(not a fork's).
function M.can_commit()
  return M.can_edit() and (M.ctx.head_ref or "") ~= "" and not M.ctx.cross_repo
end

local function git(ctx, args, cb)
  local cmd = vim.list_extend({ "git", "--literal-pathspecs" }, args)
  vim.system(
    cmd,
    { cwd = ctx.root, text = true },
    vim.schedule_wrap(function(r)
      if r.code ~= 0 then
        return cb(vim.trim(r.stderr ~= "" and r.stderr or r.stdout or "git failed"))
      end
      cb(nil, vim.trim(r.stdout or ""))
    end)
  )
end

-- Reject directories and paths outside the checkout. Git treats even a literal
-- directory as a request to commit everything below it.
local function commit_files(ctx, files)
  if type(files) ~= "table" or not vim.islist(files) then
    return
  end
  local out, missing = {}, {}
  for _, file in ipairs(files) do
    if type(file) ~= "string" or file == "" or file:find("%z") then
      return
    end
    local path = file:sub(1, 1) == "/" and file or ctx.root .. "/" .. file
    local relative = vim.fs.relpath(ctx.root, vim.fs.normalize(path, { expand_env = false }))
    local stat = vim.uv.fs_lstat(path)
    if
      not relative
      or relative == "."
      or (stat and stat.type ~= "file" and stat.type ~= "link")
    then
      return
    end
    if not stat then missing[relative] = true end
    table.insert(out, relative)
  end
  return out, missing
end

local function push(ctx, sha, cb)
  git(ctx, { "push", "-q", "origin", sha .. ":refs/heads/" .. ctx.head_ref }, function(err)
    if err then
      return cb(
        fail(("Committed %s, but the push failed (nothing was forced): %s"):format(sha, err))
      )
    end
    ctx.pushed_sha = sha
    cb(done(("Committed %s and pushed to %s."):format(sha, ctx.head_ref)))
  end)
end

local function commit(runtime, args, opts)
  local ctx, cb = M.ctx, vim.schedule_wrap(opts.output_cb)
  if not M.can_commit() then
    return cb(
      fail("Can't commit here: the review isn't on real files, or the PR comes from a fork.")
    )
  end
  if args.push == true and not M.consume_push(runtime, args) then
    return cb(fail("A fresh push approval is required."))
  end
  local files, missing = commit_files(ctx, args.files)
  local msg = type(args.message) == "string" and vim.trim(args.message) or ""
  if not files or #files == 0 or msg == "" then
    return cb(fail("A commit needs a message and exact file paths inside the review checkout."))
  end
  if ctx.committing then
    return cb(fail("Another commit is in progress."))
  end
  ctx.committing = true
  local function finish(result)
    ctx.committing = nil
    cb(result)
  end
  local steps = {
    { "rev-parse", "HEAD" },
    { "branch", "--show-current" },
    vim.list_extend({ "commit", "-q", "-m", msg, "--" }, files),
    { "rev-parse", "HEAD" },
  }
  local function run(i)
    git(ctx, steps[i], function(err, out)
      if err then
        return finish(fail("The commit failed: " .. err))
      end
      if (i == 1 and out ~= ctx.head_sha) or (i == 2 and out ~= "" and out ~= ctx.head_ref) then
        return finish(fail("The checkout changed. Reopen the review before committing."))
      end
      if i == 2 then
        return require("pr_tour.git").stage(ctx, files, function(stage_err)
          if stage_err then return finish(fail("Could not stage files: " .. stage_err)) end
          run(i + 1)
        end)
      end
      if i < #steps then
        return run(i + 1)
      end
      ctx.pushed_sha = ctx.pushed_sha or ctx.head_sha
      ctx.head_sha = out
      if ctx.on_commit then
        local ok, refresh_err = pcall(ctx.on_commit, files)
        if not ok then
          vim.notify("pr-tour: refresh failed: " .. tostring(refresh_err), vim.log.levels.WARN)
        end
      end
      if args.push ~= true then
        return finish(done(("Committed %s (not pushed)."):format(out)))
      end
      push(ctx, out, finish)
    end)
  end
  if not next(missing) then return run(1) end
  -- A missing directory pathspec would stage every deletion below it.
  local cmd = vim.list_extend({ "ls-tree", "-z", "HEAD", "--" }, vim.tbl_keys(missing))
  git(ctx, cmd, function(err, listing)
    if err then return finish(fail(err)) end
    for entry in listing:gmatch("[^%z]+") do
      local path = entry:match("^%d+ blob %x+\t(.+)$")
      if path then missing[path] = nil end
    end
    if next(missing) then return finish(fail("Only exact tracked file deletions can be committed.")) end
    run(1)
  end)
end

-- Reject pushes if a cached permission or a chat mode skipped the prompt.
function M.mark_push(tool)
  tool.push_request = { ctx = M.ctx, head = M.ctx.head_sha, args = vim.deepcopy(tool.args) }
end

function M.consume_push(runtime, args)
  local tool = runtime and runtime.tool
  local pending = tool and tool.push_request
  if not pending then return false end
  tool.push_request = nil
  return pending.ctx == M.ctx and pending.head == M.ctx.head_sha and vim.deep_equal(pending.args, args)
end

local function push_id(self)
  return self.name .. " " .. (self.function_call and self.function_call.id or "") .. " " .. vim.json.encode(self.args)
end

M.commit_tool = {
  name = "pr_commit",
  opts = { require_approval_before = function(tool) return tool.args.push == true end, require_cmd_approval = true, protect = true },
  cmds = { commit },
  schema = {
    type = "function",
    ["function"] = {
      name = "pr_commit",
      description = "Only on explicit reviewer request, commit exactly the listed files. "
        .. "Set push=true only if the reviewer asked to push to the PR branch. Never force-pushes.",
      parameters = {
        type = "object",
        properties = {
          message = {
            type = "string",
            description = "Commit message: a short imperative summary line.",
          },
          files = {
            type = "array",
            items = { type = "string" },
            description = "Repo-relative paths to commit.",
          },
          push = { type = "boolean", description = "Push after committing (default false)." },
        },
        required = { "message", "files" },
      },
    },
  },
  output = {
    success = add_output,
    error = add_error,
    cmd_string = push_id,
    prompt = function(self)
      local args = self.args
      if args.push == true then M.mark_push(self) end
      return ("Commit%s on %s?\n%s\n%s"):format(args.push and " and push" or "",
        M.ctx.head_ref, args.message, table.concat(args.files, "\n"))
    end,
  },
}

-- A later push sends only the commit created by this review, even if HEAD moved.
M.push_tool = {
  name = "pr_push",
  opts = { require_approval_before = true, require_cmd_approval = true, protect = true },
  cmds = {
    function(runtime, args, opts)
      local ctx, cb = M.ctx, vim.schedule_wrap(opts.output_cb)
      if not M.consume_push(runtime, args) then
        return cb(fail("A fresh push approval is required."))
      end
      if
        not M.can_commit()
        or ctx.committing
        or not ctx.pushed_sha
        or ctx.pushed_sha == ctx.head_sha
      then
        return cb(fail("No pending review commit is ready to push."))
      end
      ctx.committing = true
      push(ctx, ctx.head_sha, function(result)
        ctx.committing = nil
        cb(result)
      end)
    end,
  },
  schema = {
    type = "function",
    ["function"] = {
      name = "pr_push",
      description = "On explicit reviewer request, push a previously committed review change to the PR branch.",
      parameters = { type = "object", properties = vim.empty_dict() },
    },
  },
  output = {
    success = add_output,
    error = add_error,
    cmd_string = push_id,
    prompt = function(self)
      M.mark_push(self)
      return ("Push %s to origin/%s?"):format(M.ctx.head_sha, M.ctx.head_ref)
    end,
  },
}

-- Keep the focused test tool restricted to known runners.
local function is_test(argv)
  local runner, sub = argv[1], argv[2]
  if runner == "pnpm" or runner == "npm" or runner == "yarn" or runner == "bun" then
    local script = sub == "run" and argv[3] or sub
    return script and (script == "test" or script:match("^test:"))
  end
  if runner == "go" or runner == "cargo" or runner == "dotnet" or runner == "deno" then
    return sub == "test"
  end
  return (runner == "node" and sub == "--test")
    or runner == "pytest" or runner == "vitest" or runner == "jest"
    or ((runner == "python" or runner == "python3") and sub == "-m" and argv[3] == "pytest")
    or runner == "tests/run.sh" or runner == "./tests/run.sh"
end

local function checkout_command(args, general)
  if not M.can_edit() then
    return nil, "Commands require a review checkout."
  end
  local argv = args.argv
  if type(argv) ~= "table" or not vim.islist(argv) or #argv == 0 then
    return nil, "Provide the command as an argument list."
  end
  for _, arg in ipairs(argv) do
    if type(arg) ~= "string" or arg:find("%c") then
      return nil, "Invalid command argument."
    end
  end
  if not general and not is_test(argv) then
    return nil, "Use a test runner or package test script, e.g. pnpm test in the package directory."
  end
  local dir = args.directory or "."
  if type(dir) ~= "string" or dir:find("%c") or dir:sub(1, 1) == "/" then
    return nil, "Provide a repo-relative command directory."
  end
  local cwd = vim.uv.fs_realpath(vim.fs.joinpath(M.ctx.root, dir))
  local root = vim.uv.fs_realpath(M.ctx.root)
  if not cwd or not root or not vim.fs.relpath(root, cwd) or vim.fn.isdirectory(cwd) == 0 then
    return nil, "Choose a directory inside the review checkout."
  end
  if general and table.concat(argv, " "):match("%f[%w]git%f[%W].-%f[%w]push%f[%W]") then
    return nil, "Use pr_push or pr_git_change for pushes. Approval is required."
  end
  return { argv = argv, cwd = cwd }
end

M.test_tool = {
  name = "pr_test",
  opts = {},
  schema = {
    type = "function",
    ["function"] = {
      name = "pr_test",
      description = "Run a focused test command in the review checkout. Only for tests. No shell or pipelines.",
      parameters = {
        type = "object",
        properties = {
          argv = { type = "array", items = { type = "string" }, description = 'Example: ["pnpm", "test"]' },
          directory = { type = "string", description = "Package directory relative to the checkout, default ." },
        },
        required = { "argv" },
      },
    },
  },
  cmds = {
    function(_, args, opts)
      local cb = vim.schedule_wrap(opts.output_cb)
      local cmd, err = checkout_command(args)
      if not cmd then
        return cb(fail(err))
      end
      require("pr_tour.checkout_tools").run(M, cmd, cb)
    end,
  },
  output = {
    prompt = function(self)
      local cmd, err = checkout_command(self.args)
      if not cmd then
        return err
      end
      return ("Run tests in %s?\n\n%s"):format(cmd.cwd, vim.json.encode(cmd.argv))
    end,
    cmd_string = function(self)
      return vim.json.encode(self.args)
    end,
    success = add_output,
    error = add_error,
    rejected = function(self, meta)
      meta.tools.chat:add_tool_output(self, { content = "The reviewer declined the test command." })
    end,
  },
}

-- Use CodeCompanion's DuckDuckGo parser with a cancellable, bounded request.
-- Only the public query goes to the fixed endpoint. Never follow result URLs.
local function search_docs(self, args, opts)
  local query = args.query
  if type(query) ~= "string" or not query:match("%S") or query:find("%c") or #query > 500 then
    return fail("Use a single public documentation query of at most 500 bytes.")
  end
  local adapter = require("codecompanion.adapters.http.duckduckgo")
  local cmd = {
    "curl", "--disable", "--silent", "--show-error", "--fail", "--max-time", "15",
    "--max-filesize", "1048576", "--get", "--data-urlencode", "q@-",
    "--user-agent", adapter.headers["User-Agent"], "https://html.duckduckgo.com/html/",
  }
  local ok, job = pcall(vim.system, cmd, { stdin = query, text = true }, vim.schedule_wrap(function(r)
    if r.code ~= 0 then
      return opts.output_cb(fail("DuckDuckGo search failed: " .. vim.trim(r.stderr or "")))
    end
    local parsed, result = pcall(adapter.methods.tools.web_search.callback, adapter, {
      status = 200, body = r.stdout,
    })
    if not parsed or result.status ~= "success" then
      return opts.output_cb(fail("DuckDuckGo did not return usable results."))
    end
    local results = {}
    for _, item in ipairs(result.content) do
      local url = item.url:gsub("&amp;", "&")
      local target = url:match("[?&]uddg=([^&]+)")
      if target then url = vim.uri_decode(target) end
      if url:match("^https?://") then
        table.insert(results, { title = item.title, url = url, snippet = item.content })
      end
      if #results == 5 then break end
    end
    opts.output_cb(done(#results == 0 and "No search results." or vim.json.encode(results)))
  end))
  if not ok then return fail("Could not start curl for documentation search.") end
  opts.register_job(job)
end

local web_search = {
  name = "pr_web_search",
  kind = "search",
  opts = {},
  cmds = { search_docs },
  schema = {
    type = "function",
    ["function"] = {
      name = "pr_web_search",
      description = "Search DuckDuckGo for public documentation. Returns links and snippets.",
      parameters = {
        type = "object",
        properties = { query = { type = "string", description = "Public search terms only." } },
        required = { "query" },
      },
    },
  },
  output = {
    prompt = function(self)
      return "Send this documentation search to DuckDuckGo?\n\n" .. vim.json.encode(self.args.query)
    end,
    cmd_string = function(self) return vim.json.encode(self.args.query) end,
    success = add_output,
    error = add_error,
    rejected = function(self, meta)
      meta.tools.chat:add_tool_output(self, { content = "Search declined. Do not retry." })
    end,
  },
}

-- CodeCompanion's default file_search walks every directory synchronously.
-- Let Git enumerate the checkout, then yield between batches of glob matches.
local function search_files(self, args, opts)
  if type(args.query) ~= "string" or args.query == "" then
    return fail("A file glob is required.")
  end
  local ok, pattern = pcall(vim.glob.to_lpeg, args.query)
  if not ok then
    return fail("Invalid file glob: " .. args.query)
  end
  local root = M.ctx.root
  local orchestrator = self.chat.tool_orchestrator
  local limit = math.min(500, math.max(1, tonumber(args.max_results) or 500))
  local cmd = { "git", "ls-files", "-z", "--cached", "--others", "--exclude-standard" }
  opts.register_job(vim.system(cmd, { cwd = root, timeout = 30000 }, vim.schedule_wrap(function(result)
    if result.code ~= 0 then
      return opts.output_cb(fail(result.stderr or "File search failed"))
    end
    local paths = result.stdout:gmatch("([^%z]+)%z")
    local matches = {}
    local function batch()
      if orchestrator and orchestrator.cancelled then
        return
      end
      for _ = 1, 512 do
        local path = paths()
        if not path or #matches >= limit then
          local data = #matches > 0 and matches or "No matching files"
          return opts.output_cb({ status = "success", data = data })
        end
        if pattern:match(path) then
          table.insert(matches, vim.fs.joinpath(root, path))
        end
      end
      vim.schedule(batch)
    end
    batch()
  end)))
end

---Make the tools known to CodeCompanion.
function M.register()
  local tools = require("codecompanion.config").interactions.chat.tools
  require("pr_tour.checkout_tools").register(tools, M, checkout_command, add_output, add_error)
  require("pr_tour.git_tools").register(tools, add_output, add_error)
  require("pr_tour.bruno_tools").register(tools, add_output, add_error)
  tools.pr_web_search = {
    description = "Search public documentation",
    callback = function() return vim.deepcopy(web_search) end,
    opts = vim.deepcopy(web_search.opts),
  }
  tools.pr_file_search = {
    description = "Search tracked and non-ignored files in the review checkout by glob",
    callback = function()
      local tool = vim.deepcopy(require("codecompanion.interactions.chat.tools.builtin.file_search"))
      tool.name = "pr_file_search"
      tool.schema["function"].name = tool.name
      tool.cmds = { search_files }
      return tool
    end,
  }
  tools.pr_comments = {
    description = "List the PR's existing comments",
    callback = function()
      return vim.deepcopy(M.comments_tool)
    end,
  }
  tools.pr_comment = {
    description = "Post a comment on the PR",
    callback = function()
      return vim.deepcopy(M.comment_tool)
    end,
    opts = {},
  }
  tools.pr_test = {
    description = "Run focused tests in the review checkout",
    callback = function()
      return vim.deepcopy(M.test_tool)
    end,
    opts = vim.deepcopy(M.test_tool.opts),
  }
  tools.pr_push = {
    description = "Push a pending review commit",
    callback = function()
      return vim.deepcopy(M.push_tool)
    end,
    opts = vim.deepcopy(M.push_tool.opts),
  }
  tools.pr_commit = {
    description = "Commit and optionally push to the PR's branch",
    callback = function()
      return vim.deepcopy(M.commit_tool)
    end,
    opts = vim.deepcopy(M.commit_tool.opts),
  }
end

return M
