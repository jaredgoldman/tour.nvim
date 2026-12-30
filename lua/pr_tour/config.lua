local M = {}

local native = {
  { name = "claude", label = "Claude Code", kind = "claude" },
  { name = "codex", label = "Codex", kind = "codex" },
  { name = "gemini", label = "Gemini CLI", kind = "gemini" },
}

M.defaults = {
  proxy_token = "local-proxy",
  openapi_dir = vim.fn.stdpath("data") .. "/tour/openapi",
  bruno_read_collections = {},
  -- Where tours are kept, per repo: <git common dir>/pr-tour/<head sha>.json
  tour_dir_name = "pr-tour",
  -- Diffs larger than this are cut from the prompt; the agent reads the rest itself.
  max_diff_bytes = 120000,
  max_file_bytes = 512 * 1024, -- skip either side before Diffview or Git loads a patch
  -- Seconds before a tour or answer job is killed.
  timeout = 600,

  sidebar_width = 64, -- text width fallback for the tour pane
  floating = false, -- use a single collapsible panel below the diff
  bottom_height = 0.3, -- share of the screen for the tour and chat row under the diffs
  -- Open with your normal file explorer (the <leader>e mapping) on the far left.
  -- Diffview's changed-files list starts hidden (<leader>rf shows it).
  explorer_on_start = true,
  overview_on_start = true, -- open the general explanation before the first step
  -- Chat pane: "auto" uses CodeCompanion when it's installed, else a simple built-in chat.
  chat = "builtin", -- "auto" | "builtin"
  -- Explain a file's purpose in the background when it comes on screen without one.
  auto_explain = true,
  -- Color the diff like a GitHub PR: red before, green after.
  github_colors = true,
  -- When the PR isn't checked out, review from a worktree at its head so the after side
  -- is real files (LSP works). worktree_root: where to make them (default: a .worktrees
  -- folder next to the repo).
  review_worktree = true,
  -- Start language servers the first time you use one (K, gd, gr…) instead of when a
  -- file opens. Big projects (e.g. a C# solution under Roslyn) cost GBs and slow steps.
  lsp_on_use = true,
  worktree_root = nil,
  keys = {
    next_step = "]r",
    prev_step = "[r",
    toggle_side = "<leader>rb", -- single-pane view: switch between before and after
    toggle_layout = "<leader>rl", -- side by side <-> single pane
    ask = "<leader>ra",
    explain_file = "<leader>re",
    bruno = "<leader>rB", -- export OpenAPI for the ticket
    overview = "<leader>ro", -- reopen the overview
    toggle_tour = "<leader>rt", -- hide / show the review tour pane
    toggle_floating = "<leader>rm", -- dock / float both review panes
    reset_panes = "<leader>rz", -- return to the current step and restore panes
    regenerate = "<leader>rR",
    toggle_diff = "<leader>rd", -- diff highlighting off/on, to read the files plainly
    zoom = "<leader>wm", -- LazyVim's zoom key; diff highlighting stays on -- current pane fills the screen / restore
    zoom_width = "<leader>wM", -- expand within this row, preserving the other row
    review_local = "<leader>rv", -- compare edited files with the original PR head
    toggle_files = "<leader>rf", -- hide / show the changed-files list
    diff_only = "<leader>rh", -- hide the tour and file list: just the two diffs / bring them back
    toggle_chat = "<leader>rq",
    chat_older = "<leader>rp",
    chat_newer = "<leader>rn",
    toggle_lsp = "<leader>rL", -- toggle review language servers
    explorer = "<leader>e", -- your normal file explorer (diffview would otherwise take this key)
    copy_link = "<leader>ry", -- web link to the line(s), for PR comments
    copy_ref = "<leader>rc", -- path:line, for pasting into T3
    ref_to_chat = "<leader>rr", -- add path:line (or the selection) to the chat prompt
  },
}

---@param opts? table
function M.setup(opts)
  opts = opts or {}
  local options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), vim.deepcopy(opts))
  local list = options.providers
    or vim.tbl_filter(function(p)
      return vim.fn.executable(p.kind) == 1
    end, vim.deepcopy(native))
  assert(vim.islist(list), "tour: providers must be an ordered list")
  local seen = {}
  for _, p in ipairs(list) do
    assert(
      type(p.name) == "string" and p.name:match("^[%w_-]+$") and not seen[p.name],
      "tour: expected unique provider names"
    )
    seen[p.name] = true
    p.label = p.label or p.name
    assert(type(p.label) == "string" and p.label:match("%S"), "tour: invalid provider label")
    assert(
      vim.tbl_contains({ "claude", "codex", "gemini", "pi", "command" }, p.kind),
      "tour: unsupported provider kind for " .. p.name
    )
    if p.base_url then
      p.base_url = p.base_url:gsub("/+$", "")
      local host, tail = p.base_url:match("^https?://([%w._-]+)(.*)$")
      local port, path = (tail or ""):match("^:(%d+)(.*)$")
      path = path or tail
      assert(
        host
          and (path == "" or path:match("^/[/%w._%-]*$"))
          and (not port or (tonumber(port) > 0 and tonumber(port) <= 65535)),
        "tour: invalid proxy URL for " .. p.name
      )
    else
      assert(p.kind ~= "pi", "tour: pi requires a proxy URL")
      p.models = p.models or { "default" }
    end
    for _, key in ipairs({ "models", "thinking" }) do
      local values = p[key]
      if values ~= nil and not (key == "thinking" and values == false) then
        assert(vim.islist(values) and #values > 0, "tour: expected a nonempty list for " .. key)
        for _, value in ipairs(values) do
          assert(type(value) == "string" and value:match("%S"), "tour: invalid " .. key)
        end
      end
    end
  end
  options.providers = list
  M.options = options
end

M.setup()

return M
