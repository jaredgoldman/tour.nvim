-- Draw before loading Diffview. Yield during network calls so the UI can repaint.
local M = {}
local current

function M.cancel()
  local job = current
  current = nil
  if not job then
    return
  end
  if job.process then
    pcall(job.process.kill, job.process, 15)
  end
  if vim.api.nvim_win_is_valid(job.win) then
    vim.api.nvim_win_close(job.win, true)
  end
end

---@param opts PrTourStartOpts
function M.open(opts)
  M.cancel()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  local width = math.max(1, math.min(44, vim.o.columns - 4))
  local job = {
    win = vim.api.nvim_open_win(buf, false, {
      relative = "editor",
      style = "minimal",
      border = "rounded",
      focusable = false,
      width = width,
      height = 1,
      row = math.max(0, math.floor((vim.o.lines - 4) / 2)),
      col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
      zindex = 200,
    }),
  }
  current = job
  local started = vim.uv.hrtime()
  local stage = opts.codebase and "Reading repository" or "Opening PR tour"
  local function draw(message)
    if current ~= job or not vim.api.nvim_win_is_valid(job.win) then
      return
    end
    stage = message or stage
    local elapsed = (vim.uv.hrtime() - started) / 1e9
    local line = ("  Tour · %s…  %ds"):format(stage, math.floor(elapsed))
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line })
    vim.cmd.redraw()
  end
  local function tick()
    if current ~= job then
      return
    end
    draw()
    vim.defer_fn(tick, 500)
  end
  tick()

  local function network(cmd, cwd)
    draw(cmd[1] == "gh" and "Looking up pull request" or "Fetching revisions")
    local thread = coroutine.running()
    job.process = vim.system(
      cmd,
      { cwd = cwd, text = true, timeout = 120000 },
      vim.schedule_wrap(function(result)
        if current ~= job then
          return
        end
        job.process = nil
        local ok, err = coroutine.resume(thread, result)
        if not ok then
          M.cancel()
          error(err)
        end
      end)
    )
    local result = coroutine.yield()
    return result.code == 0, vim.trim(result.stdout or ""), vim.trim(result.stderr or "")
  end

  coroutine.wrap(function()
    local ok, err = pcall(function()
      require("pr_tour.session").start(opts, network, draw)
    end)
    if current == job then
      M.cancel()
    end
    if not ok then
      error(err)
    end
  end)()
end

return M
