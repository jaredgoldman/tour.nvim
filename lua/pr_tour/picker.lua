-- Provider -> model -> thinking picker, shown before the tour is generated.
local providers = require("pr_tour.providers")

local M = {}

local function last_path()
  local d = vim.fn.stdpath("data") .. "/pr-tour"
  vim.fn.mkdir(d, "p")
  return d .. "/last.json"
end

---@return PrTourChoice|nil
function M.last()
  local f = io.open(last_path(), "r")
  if not f then
    return nil
  end
  local ok, t = pcall(vim.json.decode, f:read("*a"))
  f:close()
  local p = ok and type(t) == "table" and providers.get(t.provider)
  if
    not p
    or type(t.model) ~= "string"
    or (p.models and not vim.tbl_contains(p.models, t.model))
  then
    return
  end
  if t.thinking and not vim.tbl_contains(providers.thinking_levels(p) or {}, t.thinking) then
    t.thinking = nil
  end
  return t
end

function M.remember(choice)
  local f = io.open(last_path(), "w")
  if f then
    f:write(vim.json.encode(choice))
    f:close()
  end
end

local function move_first(list, value)
  for i, v in ipairs(list) do
    if v == value then
      table.remove(list, i)
      table.insert(list, 1, v)
      return
    end
  end
end

---@param opts {prompt?: string}
---@param cb fun(choice: PrTourChoice|nil, err?: string)
function M.choose(opts, cb)
  local last = M.last() or {}
  local list = vim.deepcopy(providers.list())
  if #list == 0 then
    return cb(nil, "Install Claude Code, Codex or Gemini CLI, or configure providers")
  end
  for _, provider in ipairs(list) do
    if provider.name == last.provider then
      move_first(list, provider)
      break
    end
  end

  vim.ui.select(list, {
    prompt = (opts.prompt or "Review with") .. " — provider",
    format_item = function(p)
      return p.label .. (p.name == last.provider and "  (last used)" or "")
    end,
  }, function(p)
    if not p then
      return cb(nil)
    end
    if not p.models then
      vim.notify("pr-tour: loading models for " .. p.label .. "…")
    end
    providers.models(p, function(err, models)
      if err or not models or #models == 0 then
        local message = err or ("no models offered by " .. p.label)
        vim.notify("pr-tour: " .. message, vim.log.levels.ERROR)
        return cb(nil, message)
      end
      if p.name == last.provider and last.model then
        move_first(models, last.model)
      end
      vim.ui.select(models, { prompt = p.label .. " — model" }, function(model)
        if not model then
          return cb(nil)
        end
        local levels = providers.thinking_levels(p)
        if not levels then
          local choice = { provider = p.name, model = model }
          M.remember(choice)
          return cb(choice)
        end
        local items = vim.deepcopy(levels)
        table.insert(items, 1, "default")
        move_first(items, p.name == last.provider and last.thinking or nil)
        vim.ui.select(items, { prompt = model .. " — thinking" }, function(level)
          if not level then
            return cb(nil)
          end
          local choice =
            { provider = p.name, model = model, thinking = level ~= "default" and level or nil }
          M.remember(choice)
          cb(choice)
        end)
      end)
    end)
  end)
end

return M
