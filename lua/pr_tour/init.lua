local config = require("pr_tour.config")

local M = {}

---@param opts? table see pr_tour.config defaults
function M.setup(opts)
  config.setup(opts)
end

local startup = require("pr_tour.startup")
local launch = 0

---@param opts? PrTourStartOpts
function M.start(opts)
  launch = launch + 1
  startup.cancel()
  local request = launch
  opts = vim.tbl_extend("force", { cwd = vim.fn.getcwd() }, opts or {})
  if not opts.auto or opts.pr or opts.codebase or opts.tour_file then
    return startup.open(opts)
  end
  vim.ui.select({ "PR tour", "Repository tour" }, { prompt = "Choose a tour" }, function(_, index)
    if request ~= launch or not index then
      return
    end
    opts.auto = false
    opts.codebase = index == 2
    startup.open(opts)
  end)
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
  startup.cancel()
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
