local config = require("pr_tour.config")

local M = {}

---@param opts? table see pr_tour.config defaults
function M.setup(opts)
  config.setup(opts)
end

-- Only the unqualified Tour shortcut chooses a mode. Keep explicit launches
-- independent of the network, and ignore late results after another launch.
local launch = 0

---@param opts? PrTourStartOpts
function M.start(opts)
  launch = launch + 1
  local request = launch
  local session = require("pr_tour.session")
  opts = opts or {}
  if not opts.auto or opts.pr or opts.codebase then
    return session.start(opts)
  end
  local cwd = opts.cwd or vim.fn.getcwd()
  local function start(codebase, number)
    if request == launch then
      session.start(vim.tbl_extend("force", opts, { auto = false, cwd = cwd, codebase = codebase, pr = number }))
    end
  end
  local function choose()
    if request ~= launch then return end
    vim.ui.select({ "PR / branch review", "Codebase tour" }, {
      prompt = "Could not check for an open PR. Choose a tour",
    }, function(_, index)
      if index then start(index == 2) end
    end)
  end
  local origin = vim.system({ "git", "remote", "get-url", "origin" }, { cwd = cwd }):wait()
  if origin.code ~= 0 then return start(true) end
  if vim.fn.executable("gh") == 0 then return choose() end
  local cmd = { "gh", "pr", "view", "--json", "number,state" }
  vim.system(cmd, { cwd = cwd, text = true, timeout = 10000 }, vim.schedule_wrap(function(result)
    if result.code ~= 0 then
      if (result.stderr or ""):lower():find("no pull requests found for branch", 1, true) then
        return start(true)
      end
      return choose()
    end
    local ok, pr = pcall(vim.json.decode, result.stdout)
    if not ok or type(pr) ~= "table" then return choose() end
    if pr.state == "OPEN" and type(pr.number) == "number" then
      return start(false, pr.number)
    end
    if pr.state == "CLOSED" or pr.state == "MERGED" then return start(true) end
    choose()
  end))
end

-- Entry point for the `pr-review` launcher: arguments arrive as JSON in $PR_TOUR_ARGS.
-- Waits for startup to finish so dashboards and session plugins don't cover the review.
function M.start_from_env()
  local ok, opts = pcall(vim.json.decode, vim.env.PR_TOUR_ARGS or "{}")
  if not ok or type(opts) ~= "table" then
    opts = {}
  end
  vim.env.PR_TOUR_ARGS = nil
  local function go()
    vim.schedule(function()
      M.start(opts)
    end)
  end
  if vim.v.vim_did_enter == 1 then
    go()
  else
    vim.api.nvim_create_autocmd("VimEnter", { once = true, callback = go })
  end
end

M.close = function()
  launch = launch + 1
  require("pr_tour.session").close()
end

-- :PrTour [number] [tour=FILE] [provider=NAME] [model=ID] [thinking=LEVEL]
function M.command(args)
  if args[1] == "openapi" or args[1] == "bruno" then
    return require("pr_tour.session").bruno(args[2])
  end
  if args[1] == "history" then
    return require("pr_tour.session").history()
  end
  local opts = {}
  for _, a in ipairs(args) do
    local k, v = a:match("^(%w+)=(.+)$")
    if k then
      if k == "tour" then
        opts.tour_file = v
      else
        opts[k] = v
      end
    elseif a == "codebase" or a == "auto" then
      opts[a] = true
    elseif a:match("^#?%d+$") then
      opts.pr = a:gsub("#", "")
    else
      vim.notify("pr-tour: unknown argument " .. a, vim.log.levels.ERROR)
      return
    end
  end
  M.start(opts)
end

return M
