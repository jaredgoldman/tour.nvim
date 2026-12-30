if vim.g.loaded_pr_tour then
  return
end
vim.g.loaded_pr_tour = true

vim.api.nvim_create_user_command("PrTour", function(o)
  require("pr_tour").command(o.fargs)
end, {
  nargs = "*",
  desc = "Review a PR (or the current branch) with an AI-guided tour",
  complete = function()
    return { "codebase", "openapi", "bruno", "history", "tour=", "provider=", "model=", "thinking=" }
  end,
})

for _, command in ipairs({ "TourBack", "PrTourReset" }) do
  vim.api.nvim_create_user_command(command, function()
    require("pr_tour.session").reset_panes()
  end, { desc = "Return to the active tour and restore its panes" })
end

vim.api.nvim_create_user_command("PrTourClose", function()
  require("pr_tour").close()
end, { desc = "Close the PR review" })

vim.api.nvim_create_user_command("PrTourAsk", function(o)
  require("pr_tour.session").ask(o.args ~= "" and o.args or nil)
end, { nargs = "*", desc = "Ask about the change under the cursor" })

vim.api.nvim_create_user_command("Tour", function(o)
  local args = o.fargs
  if args[1] == "pr" then
    table.remove(args, 1)
  elseif args[1] ~= "openapi" and args[1] ~= "bruno" and args[1] ~= "codebase" and not (args[1] or ""):match("^#?%d+$") then
    table.insert(args, 1, "auto")
  end
  require("pr_tour").command(args)
end, { nargs = "*", desc = "Review the open PR or explore this codebase" })
