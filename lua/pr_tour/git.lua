-- Resolves what is being reviewed: a GitHub PR (via gh) or the current branch
-- against the default branch.
local M = {}

local function run(cmd, cwd)
  local res = vim.system(cmd, { cwd = cwd, text = true }):wait()
  return res.code == 0, vim.trim(res.stdout or ""), vim.trim(res.stderr or "")
end

local function must(cmd, cwd)
  local ok, out, err = run(cmd, cwd)
  if not ok then
    error(("pr-tour: `%s` failed: %s"):format(table.concat(cmd, " "), err ~= "" and err or out))
  end
  return out
end

---@class PrTourContext
---@field codebase? boolean
---@field root string
---@field number integer|nil
---@field title string
---@field body string
---@field url string|nil
---@field base_ref string
---@field head_ref string
---@field head_sha string
---@field pushed_sha? string Last published head for inline comments after local commits
---@field committing? boolean
---@field on_commit? fun(files: string[])
---@field merge_base string
---@field skipped? table<string, boolean> Files over the review size limit
---@field on_edit? fun(files: string[])
---@field edited? table<string, boolean> Files changed by the review chat
---@field worktree boolean  true when the PR head is checked out here (right side = real files)
---@field cross_repo? boolean  true when the PR comes from a fork

-- Serialize index updates. Only stage exact paths, including deletions. Ignore
-- paths already removed from the index and never expand a directory pathspec.
local queues = {}
---@param ctx PrTourContext
---@param files string[]
---@param callback? fun(err?: string)
function M.stage(ctx, files, callback)
  local root = ctx.root
  local queue = queues[root] or {}
  queues[root] = queue
  local function finish(err)
    table.remove(queue, 1)
    if queue[1] then
      queue[1]()
    else
      queues[root] = nil
    end
    if callback then
      callback(err)
    elseif err then
      vim.notify("pr-tour: could not stage agent changes: " .. err, vim.log.levels.ERROR)
    end
  end
  local function run(args, stdin, next_step)
    local ok, err = pcall(
      vim.system,
      vim.list_extend({ "git", "--literal-pathspecs" }, args),
      { cwd = root, stdin = stdin, timeout = 30000 },
      vim.schedule_wrap(function(r)
        if r.code ~= 0 then
          return finish(vim.trim(r.stderr or "git failed"))
        end
        next_step(r.stdout)
      end)
    )
    if not ok then
      finish(tostring(err))
    end
  end
  table.insert(queue, function()
    if #files == 0 then
      return finish()
    end
    local wanted = {}
    for _, path in ipairs(files) do
      wanted[path] = true
    end
    local args = { "ls-files", "--cached", "--others", "--exclude-standard", "-z", "--" }
    run(vim.list_extend(args, files), nil, function(list)
      local paths = {}
      for path in list:gmatch("[^%z]+") do
        if wanted[path] then
          table.insert(paths, path)
          wanted[path] = nil
        end
      end
      if #paths == 0 then
        return finish()
      end
      run(
        { "add", "-A", "--pathspec-from-file=-", "--pathspec-file-nul" },
        table.concat(paths, "\0") .. "\0",
        function()
          finish()
        end
      )
    end)
  end)
  if #queue == 1 then
    queue[1]()
  end
end

---@param ctx PrTourContext
---@param cb fun()
function M.after_stage(ctx, cb)
  if queues[ctx.root] then
    M.stage(ctx, {}, cb)
  else
    cb()
  end
end

-- Keep normal Git pushes from project commands on the dedicated approval path.
function M.command_env()
  local n = tonumber(vim.env.GIT_CONFIG_COUNT) or 0
  return {
    GIT_CONFIG_COUNT = tostring(n + 1),
    ["GIT_CONFIG_KEY_" .. n] = "url.pr-tour-blocked://.pushInsteadOf",
    ["GIT_CONFIG_VALUE_" .. n] = "",
    GIT_TERMINAL_PROMPT = "0",
  }
end

local function default_branch(root)
  local ok, ref = run({ "git", "symbolic-ref", "--short", "refs/remotes/origin/HEAD" }, root)
  if ok and ref ~= "" then
    return ref
  end
  for _, b in ipairs({ "origin/main", "origin/master", "main", "master" }) do
    if run({ "git", "rev-parse", "--verify", "-q", b }, root) then
      return b
    end
  end
  error("pr-tour: can't find a default branch to compare against")
end

-- Repository tours work on the default branch and without a remote.
function M.codebase(cwd)
  local root = must({ "git", "rev-parse", "--show-toplevel" }, cwd or vim.fn.getcwd())
  local head = must({ "git", "rev-parse", "HEAD" }, root)
  return {
    codebase = true, root = root, title = vim.fs.basename(root), body = "",
    head_ref = must({ "git", "branch", "--show-current" }, root),
    head_sha = head, merge_base = head, base_ref = "HEAD", worktree = true, skipped = {},
    inventory = must({ "git", "ls-tree", "--name-only", "HEAD" }, root):sub(1, 4096),
  }
end

---@param pr string|integer|nil PR number, or nil for the current branch's PR
---@param network? fun(cmd: string[], cwd: string): boolean, string, string
---@param cwd? string
---@return PrTourContext
function M.resolve(pr, cwd, network)
  network = network or run
  local root = must({ "git", "rev-parse", "--show-toplevel" }, cwd or vim.fn.getcwd())
  local head_now = must({ "git", "rev-parse", "HEAD" }, root)
  local has_gh = vim.fn.executable("gh") == 1
  local has_remote = run({ "git", "remote", "get-url", "origin" }, root)

  local info
  if has_gh and has_remote then
    local cmd = { "gh", "pr", "view", "--json", "number,title,body,baseRefName,headRefName,headRefOid,url,isCrossRepository" }
    if pr then
      table.insert(cmd, 4, tostring(pr))
    end
    local ok, out, err = network(cmd, root)
    if ok then
      info = vim.json.decode(out)
    elseif pr then
      error("pr-tour: gh pr view " .. pr .. " failed: " .. err)
    end
  elseif pr then
    error("pr-tour: reviewing PR #" .. pr .. " needs `gh` and an `origin` remote")
  end

  if not info then
    -- No PR: review the current branch against the default branch.
    local base = default_branch(root)
    local branch = select(2, run({ "git", "branch", "--show-current" }, root))
    return {
      root = root,
      number = nil,
      title = branch ~= "" and branch or "current changes",
      body = "",
      url = nil,
      base_ref = base,
      head_ref = branch,
      head_sha = head_now,
      merge_base = must({ "git", "merge-base", base, "HEAD" }, root),
      worktree = true,
    }
  end

  network({ "git", "fetch", "-q", "origin", info.baseRefName }, root)
  local head_sha = info.headRefOid
  local worktree = head_now == head_sha
  if not worktree and not run({ "git", "cat-file", "-e", head_sha .. "^{commit}" }, root) then
    local ref = ("pull/%d/head:refs/pr-tour/%d"):format(info.number, info.number)
    local ok, _, err = network({ "git", "fetch", "-q", "origin", ref }, root)
    if not ok then error("pr-tour: failed to fetch PR head: " .. err) end
  end
  local base = "origin/" .. info.baseRefName
  return {
    root = root,
    number = info.number,
    title = info.title,
    body = info.body or "",
    url = info.url,
    base_ref = base,
    head_ref = info.headRefName,
    head_sha = head_sha,
    merge_base = must({ "git", "merge-base", base, head_sha }, root),
    worktree = worktree,
    cross_repo = info.isCrossRepository == true,
  }
end

---Inspect changed blob sizes in one batch, without reading file contents or
---asking Git to calculate similarity between large files during rename detection.
---@param ctx PrTourContext
---@param limit integer
---@return boolean has_reviewable_files
function M.scan_sizes(ctx, limit)
  local paths, objects, owners = {}, {}, {}
  ctx.skipped = {}
  local function collect(rev)
    local args = { "git", "diff", "--raw", "--no-renames", "--no-abbrev", "-z", ctx.merge_base, rev }
    local raw = must(args, ctx.root)
    for before, after, path in raw:gmatch(":%d+ %d+ (%x+) (%x+) %u%z([^%z]+)%z") do
      paths[path] = true
      for _, oid in ipairs({ before, after }) do
        if not oid:match("^0+$") then
          table.insert(objects, oid)
          table.insert(owners, path)
        end
      end
    end
  end
  collect(ctx.head_sha)
  if ctx.worktree then
    collect(nil)
    for path in pairs(paths) do
      local stat = vim.uv.fs_stat(ctx.root .. "/" .. path)
      if stat and stat.type == "file" and stat.size > limit then
        ctx.skipped[path] = true
      end
    end
  end
  if #objects > 0 then
    local result = vim.system({ "git", "cat-file", "--batch-check=%(objectsize)" }, {
      cwd = ctx.root, stdin = table.concat(objects, "\n") .. "\n", text = true,
    }):wait()
    assert(result.code == 0, result.stderr)
    for i, size in ipairs(vim.split(result.stdout, "\n", { trimempty = true })) do
      if (tonumber(size) or 0) > limit then
        ctx.skipped[owners[i]] = true
      end
    end
  end
  return not next(ctx.skipped) or vim.tbl_count(paths) > vim.tbl_count(ctx.skipped)
end

---Exclude exact paths even when filenames contain Git glob characters.
---@param ctx PrTourContext
---@param args string[]
function M.exclude_large(ctx, args)
  for path in pairs(ctx.skipped or {}) do
    table.insert(args, ":(exclude,literal)" .. path)
  end
end

-- Keep unrelated local work out of the tour. Only substitute working copies
-- for files the review chat actually wrote, including newly created files.
local function review_diff(ctx, flag, path)
  local cmd = { "git", "diff", "--no-color", flag, ctx.merge_base, ctx.head_sha, "--" }
  if path then
    table.insert(cmd, ":(literal)" .. path)
  end
  local files = {}
  M.exclude_large(ctx, cmd)
  for file in pairs(ctx.edited or {}) do
    if (not path or path == file) and not (ctx.skipped and ctx.skipped[file]) then
      table.insert(files, file)
      table.insert(cmd, ":(exclude,literal)" .. file)
    end
  end
  local chunks = { must(cmd, ctx.root) }
  for _, file in ipairs(files) do
    local spec = ":(literal)" .. file
    local part = must({ "git", "diff", "--no-color", flag, ctx.merge_base, "--", spec }, ctx.root)
    if part == "" and vim.fn.filereadable(ctx.root .. "/" .. file) == 1
      and not run({ "git", "ls-files", "--error-unmatch", "--", spec }, ctx.root) then
      local _, out = run({ "git", "diff", "--no-index", flag, "--", "/dev/null", file }, ctx.root)
      part = out
    end
    table.insert(chunks, part)
  end
  return table.concat(chunks, "\n")
end

---@param ctx PrTourContext
function M.diff(ctx)
  return review_diff(ctx, "--patch")
end

---@param ctx PrTourContext
function M.stat(ctx)
  if ctx.codebase then return ctx.inventory end
  return review_diff(ctx, "--stat=120")
end

---Resolve an unchanged caller to a checkout file or, without a checkout, its PR contents.
---@param ctx PrTourContext
---@param path string
---@param limit integer
---@return string|string[]|nil source, string? err
function M.caller_source(ctx, path, limit)
  local ok, entry =
    run({ "git", "ls-tree", "-l", ctx.head_sha, "--", ":(literal)" .. path }, ctx.root)
  local oid, size = entry:match("^100%d+ blob (%x+)%s+(%d+)")
  if not ok or not oid then
    return nil, "No review file at " .. path
  end
  if tonumber(size) > limit then
    return nil, "Skipped large file: " .. path
  end
  if ctx.worktree then
    local file = vim.uv.fs_realpath(ctx.root .. "/" .. path)
    local stat = file and vim.uv.fs_stat(file)
    if not stat or stat.type ~= "file" or vim.fs.relpath(ctx.root, file) ~= path then
      return nil, "No review file at " .. path
    end
    if stat.size > limit then
      return nil, "Skipped large file: " .. path
    end
    return file
  end
  -- Preserve leading blank lines so the line number still matches the commit.
  local result = vim
    .system({ "git", "cat-file", "blob", oid }, { cwd = ctx.root, text = true })
    :wait()
  if result.code ~= 0 then
    return nil, "Could not read " .. path
  end
  return vim.split(result.stdout:gsub("\n$", ""), "\n", { plain = true })
end

---Contents of a file at the merge base, or nil when it didn't exist.
---@return string[]|nil
function M.show_base(ctx, path)
  if ctx.skipped and ctx.skipped[path] then
    return nil
  end
  local ok, out = run({ "git", "show", ctx.merge_base .. ":" .. path }, ctx.root)
  if not ok then
    return nil
  end
  return vim.split(out, "\n", { plain = true })
end

---Unified diff of one file, for per-file prompts.
function M.file_diff(ctx, path)
  return review_diff(ctx, "--patch", path)
end

local function worktrees(root)
  local _, out = run({ "git", "worktree", "list", "--porcelain" }, root)
  local list, cur = {}, nil
  for line in (out .. "\n"):gmatch("(.-)\n") do
    local path = line:match("^worktree (.+)")
    if path then
      cur = { path = path }
      table.insert(list, cur)
    elseif cur and line:match("^HEAD ") then
      cur.head = line:sub(6)
    end
  end
  return list
end

---A checkout of the PR head to review from, so the after side is real files and LSPs
---work: a worktree already at that commit, or one made (or moved) for this review at
---<repo's parent>/.worktrees/<repo>-pr-<N>.
---@param ctx PrTourContext
---@param parent? string where review worktrees go (default: <repo's parent>/.worktrees)
---@return string dir, boolean created
function M.review_worktree(ctx, parent)
  for _, w in ipairs(worktrees(ctx.root)) do
    if w.head == ctx.head_sha and vim.fn.isdirectory(w.path) == 1 then
      return w.path, false
    end
  end
  local common = M.common_dir(ctx.root):gsub("/+$", "")
  local main = common:match("^(.*)/%.git$") or common
  local name = vim.fn.fnamemodify(main, ":t")
    .. "-"
    .. (ctx.number and ("pr-" .. ctx.number) or (ctx.head_ref ~= "" and ctx.head_ref or ctx.head_sha:sub(1, 12)):gsub("[^%w%-_.]", "-"))
  local dir = (parent or (vim.fn.fnamemodify(main, ":h") .. "/.worktrees")) .. "/" .. name
  if vim.fn.isdirectory(dir) == 1 then
    local _, head = run({ "git", "rev-parse", "HEAD" }, dir)
    if head ~= ctx.head_sha then
      local _, dirty = run({ "git", "status", "--porcelain", "--untracked-files=no" }, dir)
      if dirty ~= "" then
        error(("pr-tour: %s has uncommitted changes; not moving it to the PR head"):format(dir))
      end
      must({ "git", "checkout", "-q", "--detach", ctx.head_sha }, dir)
    end
    return dir, false
  end
  vim.fn.mkdir(vim.fn.fnamemodify(dir, ":h"), "p")
  must({ "git", "worktree", "add", "-q", "--detach", dir, ctx.head_sha }, ctx.root)
  return dir, true
end

function M.common_dir(root)
  local dir = must({ "git", "rev-parse", "--git-common-dir" }, root)
  if not dir:match("^/") then
    dir = root .. "/" .. dir
  end
  return dir
end

return M
