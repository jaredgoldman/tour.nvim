-- Fixed Git operations for CodeCompanion. The review owns the checkout,
-- remote and branch. No model input is interpreted as flags or shell code.
local M = {}

local reads = {
  status = { "status", "--short", "--branch" },
  branches = { "branch", "--all", "--verbose", "--no-abbrev", "--no-color" },
  worktrees = { "worktree", "list", "--porcelain" },
  log = { "log", "-30", "--oneline", "--decorate", "--no-color" },
  reflog = { "reflog", "-20", "--oneline", "--no-color" },
  stashes = { "stash", "list", "-20" },
  diff = { "diff", "--no-ext-diff", "--no-textconv", "--no-color" },
  staged = { "diff", "--cached", "--no-ext-diff", "--no-textconv", "--no-color" },
  stat = { "diff", "--stat", "--no-color", "--no-ext-diff", "--no-textconv", "HEAD" },
  pr_diff = { "diff", "--no-ext-diff", "--no-textconv", "--no-color" },
}

local changes = {
  fetch = "Fetch the reviewed branch from origin",
  switch = "Switch to the local review branch, tracking origin if missing",
  pull_ff = "Fetch, switch to the review branch and fast-forward only",
  reset_to_origin = "Fetch, switch to the review branch and HARD RESET it to origin",
  push = "Push HEAD to the reviewed branch on origin without force",
}

local function check_buffers(root)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].buftype == "" and vim.bo[buf].modified then
      local path = vim.fs.relpath(root, vim.api.nvim_buf_get_name(buf))
      if path then
        error("Unsaved buffer: " .. path .. ". Save it or resolve the edit first.", 0)
      end
    end
  end
end

local function inspect(git, ctx, args)
  local cmd = vim.deepcopy(reads[args.action])
  if not cmd then
    error("Unknown Git inspection action.", 0)
  end
  if args.action == "pr_diff" then
    vim.list_extend(cmd, { ctx.merge_base, "HEAD" })
  end
  if cmd[1] == "diff" then
    table.insert(cmd, "--")
    require("pr_tour.git").exclude_large(ctx, cmd)
  end
  if args.path then
    local path = args.path
    if
      type(path) ~= "string"
      or path == ""
      or path:find("%c")
      or path:sub(1, 1) == "/"
      or ("/" .. path .. "/"):find("/../", 1, true)
    then
      error("Use a repo-relative file path.", 0)
    end
    if cmd[1] ~= "diff" and cmd[1] ~= "log" and cmd[1] ~= "status" then
      error("This action does not accept a path.", 0)
    end
    if not vim.tbl_contains(cmd, "--") then
      table.insert(cmd, "--")
    end
    table.insert(cmd, ":(literal)" .. path)
  end
  return git(cmd)
end

-- A hard reset can silently overwrite untracked (even ignored) files.
-- Only check paths the target would add to the current index.
local function check_collisions(git, root, target)
  local added = git({
    "diff",
    "--cached",
    "--no-renames",
    "--diff-filter=D",
    "--name-only",
    "-z",
    target,
    "--",
  })
  for path in added:gmatch("[^%z]+") do
    local stat, _, code = vim.uv.fs_lstat(root .. "/" .. path)
    if stat or code ~= "ENOENT" then
      error("Reset blocked by a local path. Inspect " .. path .. " first.", 0)
    end
    -- A dangling symlink in a parent directory also looks like ENOENT.
    local parent = vim.fs.dirname(path)
    while parent and parent ~= "." and parent ~= "" do
      local dir = vim.uv.fs_lstat(root .. "/" .. parent)
      if dir and dir.type ~= "directory" then
        error("Reset blocked by " .. parent, 0)
      end
      parent = vim.fs.dirname(parent)
    end
  end
end

local function change(git, ctx, action, progress)
  local branch = ctx.head_ref
  if
    not changes[action]
    or ctx.cross_repo
    or not branch
    or branch == ""
    or branch:sub(1, 1) == "-"
  then
    error("This operation requires a review branch on origin.", 0)
  end
  local ref = "refs/heads/" .. branch
  local remote = "refs/remotes/origin/" .. branch
  git({ "check-ref-format", ref })
  if action == "push" then
    local current = git({ "branch", "--show-current" })
    if current ~= branch and current ~= "" then
      error("Not on the review branch. Check status first.", 0)
    end
    local sha = git({ "rev-parse", "HEAD" })
    git({ "push", "origin", sha .. ":" .. ref })
    return "Pushed " .. sha .. " to origin/" .. branch
  end

  local local_ref = git({ "for-each-ref", "--count=1", "--format=%(refname)", ref })
  local target
  if action ~= "switch" or local_ref ~= ref then
    git({
      "fetch",
      "--no-prune",
      "--no-tags",
      "--no-recurse-submodules",
      "origin",
      "+" .. ref .. ":" .. remote,
    })
    target = git({ "rev-parse", "--verify", remote .. "^{commit}" })
    table.insert(progress, "Fetched origin/" .. branch .. " at " .. target)
    if action == "fetch" then
      return
    end
  end
  check_buffers(ctx.root)
  if local_ref == ref then
    git({ "switch", "--no-overwrite-ignore", "--no-guess", branch })
  else
    git({ "switch", "--no-overwrite-ignore", "--track", "-c", branch, remote })
  end
  progress.changed = true
  table.insert(progress, "Switched to " .. branch)
  if action == "pull_ff" then
    git({ "merge", "--ff-only", "--no-overwrite-ignore", target })
  elseif action == "reset_to_origin" then
    check_collisions(git, ctx.root, target)
    -- Keep both the previous tip and staged/unstaged tracked contents reachable.
    -- stash create leaves the index, files and user's stash stack untouched.
    local snapshot = git({ "stash", "create", "pr-tour before reset" })
    if snapshot == "" then
      snapshot = git({ "rev-parse", "HEAD" })
    end
    local backup = "refs/pr-tour/backups/" .. snapshot
    git({ "update-ref", backup, snapshot })
    table.insert(progress, "Pre-reset recovery ref: " .. backup)
    if git({ "symbolic-ref", "HEAD" }) ~= ref then
      error("Branch changed during reset. Stopped before discarding changes.", 0)
    end
    check_buffers(ctx.root)
    git({ "reset", "--hard", "--no-recurse-submodules", target })
    table.insert(progress, "Reset to " .. target)
  end
  return git(reads.status)
end

-- Yield between subprocesses so the editor remains usable during fetches.
-- Pin this operation to its original chat even if another review opens.
local function execute(write, tools, args, opts)
  local pr = require("pr_tour.pr_tools")
  local ctx = pr.ctx
  local chat = tools and tools.chat
  local orchestrator = chat and chat.tool_orchestrator
  local progress = {}
  local function active()
    return ctx and ctx == pr.ctx and ctx.worktree and not (orchestrator and orchestrator.cancelled)
  end
  local resume
  local function git(argv)
    if not active() then
      error("Review ended or Git operation cancelled.", 0)
    end
    local cmd = vim.list_extend({ "git", "--no-pager", "--no-optional-locks" }, argv)
    local output = ""
    local job = vim.system(cmd, {
      cwd = ctx.root,
      text = true,
      timeout = 90000,
      -- A large patch must not accumulate in Neovim's process memory.
      stdout = not write and function(_, chunk)
        if chunk and #output < 16001 then
          output = output .. chunk:sub(1, 16001 - #output)
        end
      end or nil,
      env = { GIT_TERMINAL_PROMPT = "0" },
    }, vim.schedule_wrap(resume))
    if opts.register_job then
      opts.register_job(job)
    end
    local result = coroutine.yield()
    if result.code ~= 0 or result.signal ~= 0 then
      local detail = vim.trim((result.stderr or "") .. "\n" .. (result.stdout or ""))
      error(
        ("git %s failed (exit %d, signal %d) %s"):format(
          argv[1],
          result.code,
          result.signal,
          detail
        ),
        0
      )
    end
    if not write then
      return output
    end
    if vim.tbl_contains(argv, "-z") then
      return result.stdout
    end
    return vim.trim(result.stdout or "")
  end

  resume = coroutine.wrap(function()
    local ok, output = pcall(function()
      if not active() then
        error("No active review checkout.", 0)
      end
      if write then
        for key in pairs(args) do
          if key ~= "action" then
            error("Only action is allowed. The review determines the branch and remote.", 0)
          end
        end
        if args.action == "push" and not pr.consume_push(tools, args) then
          error("A fresh push approval is required.", 0)
        end
        return change(git, ctx, args.action, progress)
      end
      return inspect(git, ctx, args)
    end)
    if output and output ~= "" then
      table.insert(progress, tostring(output))
    end
    if progress.changed and active() then
      local refreshed, err = pcall(function()
        local sha = git({ "rev-parse", "HEAD" })
        if not active() then
          return
        end
        ctx.head_sha = sha
        table.insert(progress, "Current HEAD: " .. ctx.head_sha)
        if ctx.on_git_change then
          ctx.on_git_change()
        end
      end)
      if not refreshed then
        table.insert(progress, "Reopen the review to refresh it. " .. tostring(err))
      end
    end
    local text = #progress > 0 and table.concat(progress, "\n") or "No changes or matching entries."
    if #text > 16000 then
      text = text:sub(1, 16000):gsub("[\194-\244][\128-\191]*$", "") .. "\n[truncated]"
    end
    opts.output_cb(
      ok and { status = "success", data = { for_llm = text } } or { status = "error", data = text }
    )
  end)
  if ctx then
    require("pr_tour.git").after_stage(ctx, resume)
  else
    resume()
  end
end

---Register structured inspection and approval-gated operations with CodeCompanion.
---@param tools table
---@param success function
---@param failure function
function M.register(tools, success, failure)
  for _, write in ipairs({ false, true }) do
    local name = write and "pr_git_change" or "pr_git"
    local desc = write
        and "Change the reviewed branch on origin or locally. Only pushes require approval. reset_to_origin fetches, switches and hard resets. Only use when explicitly requested."
      or "Inspect Git in the review checkout. Use status, worktrees and log before changing branches. Use diff for unstaged edits, staged for the index and pr_diff for committed changes since the merge base."
    local opts = write
        and {
          require_approval_before = function(tool)
            return tool.args.action == "push"
          end,
          require_cmd_approval = true,
          protect = true,
        }
      or nil
    local properties =
      { action = { type = "string", enum = vim.tbl_keys(write and changes or reads) } }
    table.sort(properties.action.enum)
    if not write then
      properties.path = {
        type = "string",
        description = "Optional literal repo-relative path for status, log, diff, staged, pr_diff or stat.",
      }
    end
    tools[name] = {
      description = desc,
      opts = opts,
      callback = function()
        return {
          name = name,
          kind = not write and "read" or nil,
          opts = opts,
          schema = {
            type = "function",
            ["function"] = {
              name = name,
              description = desc,
              parameters = {
                type = "object",
                properties = properties,
                required = { "action" },
                additionalProperties = false,
              },
            },
          },
          cmds = {
            function(self, args, run)
              execute(write, self, args, run)
            end,
          },
          output = {
            success = success,
            error = failure,
            cmd_string = function(self)
              local call = self.function_call or {}
              return name
                .. " "
                .. vim.json.encode(self.args)
                .. (write and (" " .. (call.id or "")) or "")
            end,
            prompt = function(self)
              local ctx = require("pr_tour.pr_tools").ctx
              local action = self.args.action
              if not ctx or not changes[action] then
                return "Invalid Git operation."
              end
              if action == "push" then
                require("pr_tour.pr_tools").mark_push(self)
              end
              local warning = action == "reset_to_origin"
                  and "\n\nDiscards staged and unstaged tracked edits and drops local branch commits. Saves a recovery ref first. Stops for unsaved buffers and untracked files in the way."
                or ""
              return ("%s?\n\n%s\nBranch: %s\nRemote: origin/%s%s"):format(
                changes[action],
                ctx.root,
                ctx.head_ref,
                ctx.head_ref,
                warning
              )
            end,
            rejected = function(self, meta)
              meta.tools.chat:add_tool_output(
                self,
                { content = "Git operation declined. Nothing ran." }
              )
            end,
          },
        }
      end,
    }
  end
end

return M
