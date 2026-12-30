-- Mutations outside CodeCompanion's editor must
-- report their paths to the same review session as ordinary buffer edits.
local M = {}

local function result(ok, text)
  if ok then
    return { status = "success", data = { for_llm = text } }
  end
  return { status = "error", data = text }
end

local function file_plan(ctx, args)
  local root = assert(vim.uv.fs_realpath(ctx.root))
  local function resolve(name)
    assert(type(name) == "string" and name ~= "" and not name:find("%c"), "Expected a file path")
    for part in name:gmatch("[^/]+") do
      assert(part ~= ".." and part ~= ".git", "Invalid checkout path")
    end
    local path = vim.fs.normalize(
      name:sub(1, 1) == "/" and name or root .. "/" .. name,
      { expand_env = false }
    )
    local relative = vim.fs.relpath(root, path)
    assert(
      relative
        and relative ~= "."
        and vim.uv.fs_realpath(vim.fs.dirname(path)) == vim.fs.dirname(path),
      "Use a path inside the checkout with an existing, non-symlink parent"
    )
    local buf = vim.fn.bufnr(path)
    assert(buf == -1 or not vim.bo[buf].modified, "Unsaved buffer: " .. path)
    return path, relative
  end
  local path, file = resolve(args.filepath)
  local stat = vim.uv.fs_lstat(path)
  assert(stat and stat.type == "file", "Expected an existing regular file")
  local plan = { path = path, file = file }
  if args.action == "move" then
    plan.target, plan.destination = resolve(args.destination)
    assert(not vim.uv.fs_lstat(plan.target), "Destination already exists")
  else
    assert(args.action == "delete" and not args.destination, "Expected delete or move")
  end
  return plan
end

-- Compare dirty paths and their metadata so a command changing an already
-- modified file is noticed without adding all pre-existing edits to the tour.
local function snapshot(ctx, cb)
  vim.system(
    { "git", "status", "--porcelain=v1", "--no-renames", "-z", "-uall" },
    { cwd = ctx.root, timeout = 15000 },
    vim.schedule_wrap(function(r)
      if r.code ~= 0 then
        return cb(nil)
      end
      local files = {}
      for entry in r.stdout:gmatch("[^%z]+") do
        local path = entry:sub(4)
        local stat = vim.uv.fs_lstat(ctx.root .. "/" .. path)
        files[path] = { entry:sub(1, 2), stat and stat.ctime, stat and stat.size }
      end
      cb(files)
    end)
  )
end

local function run(pr, ctx, cmd, cb)
  snapshot(ctx, function(before)
    if ctx ~= pr.ctx or not pr.can_edit() then
      return cb(result(false, "Review closed before launch."))
    end
    if not before then
      return cb(result(false, "Could not inspect the checkout. Command not run."))
    end
    local tail = ""
    local function capture(_, data)
      if data then
        tail = (tail .. data):sub(-12001)
      end
    end
    local ok, err = pcall(
      vim.system,
      cmd.argv,
      {
        cwd = cmd.cwd,
        env = require("pr_tour.git").command_env(),
        timeout = 300000,
        text = true,
        stdout = capture,
        stderr = capture,
      },
      vim.schedule_wrap(function(r)
        snapshot(ctx, function(after)
          if after and ctx.on_edit then
            local changed = {}
            for path in pairs(vim.tbl_extend("force", before, after)) do
              if not vim.deep_equal(before[path], after[path]) then
                table.insert(changed, path)
              end
            end
            if #changed > 0 then
              ctx.on_edit(changed)
            end
          end
          if #tail > 12000 then
            tail = "[showing last 12000 bytes]\n" .. tail:sub(-12000)
          end
          local msg = ("Exit %d, signal %d\n%s"):format(r.code, r.signal, tail)
          if not after then
            msg = msg .. "\nCould not refresh the checkout."
          end
          require("pr_tour.git").after_stage(ctx, function()
            cb(result(r.code == 0 and r.signal == 0, msg))
          end)
        end)
      end)
    )
    if not ok then
      cb(result(false, tostring(err)))
    end
  end)
end

function M.run(pr, cmd, cb)
  local ctx = pr.ctx
  require("pr_tour.git").after_stage(ctx, function()
    run(pr, ctx, cmd, cb)
  end)
end

function M.register(tools, pr, checkout_command, success, failure)
  local function register(name, description, properties, required, plan, execute)
    local opts = {}
    local function prepare(args)
      assert(pr.can_edit(), "Requires an editable checkout")
      return plan(pr.ctx, args)
    end
    local tool = {
      name = name,
      opts = opts,
      schema = {
        type = "function",
        ["function"] = {
          name = name,
          description = description,
          parameters = { type = "object", properties = properties, required = required },
        },
      },
      output = {
        success = success,
        error = failure,
        cmd_string = function(self)
          return name .. " " .. vim.json.encode(self.args)
        end,
      },
      cmds = {
        function(_, args, options)
          local ok, current = pcall(prepare, args)
          if not ok then
            return result(false, tostring(current))
          end
          return execute(pr.ctx, current, options)
        end,
      },
    }
    tools[name] = {
      description = description,
      opts = opts,
      callback = function()
        return vim.deepcopy(tool)
      end,
    }
  end

  register(
    "pr_file_change",
    "Delete or move/rename one file in the checkout. Use repo-relative paths.",
    {
      action = { type = "string", enum = { "delete", "move" } },
      filepath = { type = "string" },
      destination = {
        type = "string",
        description = "For move only. Existing parent, new file name.",
      },
    },
    { "action", "filepath" },
    file_plan,
    function(ctx, plan, options)
      local ok, err
      if plan.target then
        ok, err = vim.uv.fs_rename(plan.path, plan.target)
      else
        ok, err = vim.uv.fs_unlink(plan.path)
      end
      if not ok then
        return result(false, err)
      end
      if ctx.on_edit then
        ctx.on_edit({ plan.file, plan.destination })
      end
      local msg = plan.target and ("Moved " .. plan.file .. " to " .. plan.destination)
        or ("Deleted " .. plan.file)
      require("pr_tour.git").after_stage(ctx, function()
        options.output_cb(result(true, msg))
      end)
    end
  )

  register(
    "pr_run",
    "Run a project command, e.g. build, lint, typecheck, install or generate. Use dedicated tools for file changes, tests and Git.",
    {
      argv = {
        type = "array",
        items = { type = "string" },
        description = "Executable followed by arguments, no implicit shell",
      },
      directory = { type = "string", description = "Repo-relative directory, default ." },
    },
    { "argv" },
    function(_, args)
      return assert(checkout_command(args, true))
    end,
    function(_, cmd, options)
      M.run(pr, cmd, options.output_cb)
    end
  )
end

return M
