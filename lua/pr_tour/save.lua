-- Review saves should preserve the file's existing whitespace. Keep ordinary
-- writes (and BufWritePost, including LSP didSave and Diffview) working.
local M = {}
local api = vim.api

---Suspend automatic formatting in this checkout until the review closes.
---@param root string
---@param group integer
---@return fun()
function M.protect(root, group)
  local saved = {}
  local function protect(buf)
    if not api.nvim_buf_is_loaded(buf) or vim.bo[buf].buftype ~= "" then
      return
    end
    local name = api.nvim_buf_get_name(buf)
    if name == "" or not vim.fs.relpath(root, name) then
      return
    end

    local b, bo = vim.b[buf], vim.bo[buf]
    saved[buf] = saved[buf]
      or {
        autoformat = b.autoformat,
        fixendofline = bo.fixendofline,
        hooks = {},
      }
    b.autoformat = false -- LazyVim, including Conform and LSP fallback
    bo.fixendofline = false

    -- EditorConfig can trim every line independently of LazyVim. Neovim's
    -- LSP pre-save hook can also apply edits returned by willSaveWaitUntil.
    local hooks = saved[buf].hooks
    for _, hook in ipairs(api.nvim_get_autocmds({ event = "BufWritePre", buffer = buf })) do
      local lsp_save = hook.group_name == "nvim.lsp.b_" .. buf .. "_save"
        and hook.desc == "vim.lsp: textDocument/willSave"
      if hook.group_name == "nvim.editorconfig" or lsp_save then
        -- EditorConfig has separate recurring trim and one-shot newline hooks.
        hooks[hook.group_name .. tostring(hook.once)] = hook
        api.nvim_del_autocmd(hook.id)
      end
    end
  end

  -- Chat can write already-loaded buffers without ever displaying them.
  for _, buf in ipairs(api.nvim_list_bufs()) do
    protect(buf)
  end
  api.nvim_create_autocmd({ "BufReadPost", "BufNewFile", "BufFilePost", "LspAttach" }, {
    group = group,
    callback = function(ev)
      protect(ev.buf)
    end,
  })

  local function restore(buf)
    local state = saved[buf]
    saved[buf] = nil
    if not state or not api.nvim_buf_is_valid(buf) then
      return
    end
    vim.b[buf].autoformat = state.autoformat
    vim.bo[buf].fixendofline = state.fixendofline
    for _, hook in pairs(state.hooks) do
      if api.nvim_buf_is_loaded(buf) and vim.fn.exists("#" .. hook.group_name) == 1 then
        api.nvim_create_autocmd("BufWritePre", {
          buffer = buf,
          group = hook.group_name,
          callback = hook.callback,
          desc = hook.desc,
          once = hook.once,
        })
      end
    end
  end

  api.nvim_create_autocmd("BufFilePre", {
    group = group,
    callback = function(ev)
      restore(ev.buf)
    end,
  })
  return function()
    for buf in pairs(saved) do
      restore(buf)
    end
  end
end

return M
