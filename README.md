# tour.nvim

Explore a codebase or review a pull request in Neovim. Tour opens with a short
overview, then walks you through real files in reading order. Each step marks
the relevant lines and explains how they fit together. Press `Tab` to ask a
question without leaving the diff.

## Install with lazy.nvim

Use Neovim 0.12+, Git and at least one signed-in CLI from Claude Code, Codex
or Gemini CLI. For GitHub PRs, install `gh` and run `gh auth login`.

```lua
return {
  "jaredgoldman/tour.nvim",
  main = "pr_tour",
  cmd = { "Tour", "PrTour" },
  dependencies = { "sindrets/diffview.nvim" },
  opts = {},
}
```

Open a Git checkout and run `:Tour`. Tour looks for an open GitHub PR on
the current branch and falls back to a codebase walkthrough. Use
`:Tour codebase`, `:Tour pr` or `:Tour 123` to choose directly.

Press Enter to leave the overview. Move with `]r` and `[r`, reopen the overview
with `<leader>ro`, and use `:TourBack` to restore the layout after a jump.

## Providers

By default, Tour detects installed CLIs on your PATH and uses their existing
login, environment and default model. To replace the menu, set `opts.providers`
in the plugin spec. Each entry has a unique name and a CLI kind.

```lua
opts = {
  providers = {
    { name = "codex", kind = "codex", thinking = { "low", "medium", "high" } },
    { name = "claude", kind = "claude", models = { "sonnet", "opus" }, thinking = false },
    { name = "router", label = "Local proxy", kind = "codex", base_url = "http://127.0.0.1:8000/v1" },
  },
},
```

The picker follows configuration order, moving your last choice to the front.
`models` supplies a fixed list. Without it a proxy route looks up `/v1/models`
with curl, while native routes use `default`. Set `thinking = false` to skip
the effort menu. Use `<leader>rR` to pick again.

Use a trusted proxy that handles upstream authentication and allows model
discovery without credentials, or provide a fixed list. Use the proxy root
for `claude` and `gemini`, and include `/v1` for `codex` and `pi`. The optional
`pi` adapter requires a proxy. Keep local settings in your Neovim configuration.

## Trust and chat

The default built-in chat uses the selected CLI. Tour sends source code,
diffs and any supplied ticket text to your chosen model. CLI configuration
and permissions apply. Review only checkouts you trust.

For agent tools, install and configure
[CodeCompanion](https://github.com/olimorris/codecompanion.nvim), set
`opts.chat = "auto"` and select a proxy route. Native routes keep built-in
chat. **Agent tools can run commands with your user permissions, stage edits,
reset a branch and post comments without confirmation.** Dedicated push tools
ask first. This prompt cannot sandbox arbitrary commands.

## API exports

Press `<leader>rB` or run `:Tour openapi DEMO-123` in a review. Tour detects
a Linear ID from the branch, PR title or body if you omit it. Linear lookup
uses `LINEAR_API_KEY` or `~/.config/tour/linear-api-key`. You can also paste
ticket text or use the PR alone when lookup fails. `:PrTour bruno` remains an alias.

Tour saves a local OpenAPI 3.1 JSON file under
`stdpath("data")/tour/openapi` and displays the path in the review.
The spec covers the ticket's scenarios, including setup, example bodies,
expected statuses and verified cleanup routes. Review generated examples
before using them. Tour never executes the exported requests.

To also insert requests into Bruno, add these fields to `opts`. Both directories
must be outside Git. Repeated exports get numbered names.

```lua
openapi_dir = "~/Documents/API/specs", -- optional override
bruno_dir = "~/Documents/Bruno",       -- enables automatic insertion
bruno_read_collections = { "Example API" }, -- optional read-only chat access
```

Open `~/Documents/Bruno/PR Tour` once in Bruno. Each ticket gets a folder
with ordered requests, ID capture and cleanup where supported. Set the
secret `token` separately in the local and staging environments. Staging
starts with a blank URL. Check the active environment before sending.
Later exports preserve existing values. Chat edits to Bruno requests leave
the exported OpenAPI snapshot unchanged.

## Optional shell launcher

With Bash and Python 3 installed, link `bin/tour` and `bin/pr-review` from
the plugin checkout into a directory on your PATH. Use `tour --help` for
options. The optional agent instructions live in `skill/pr-tour`.

## Commands and keys

```sh
tour                              # current open PR or codebase overview
tour codebase                     # always explore the codebase
tour pr                           # current branch review
tour 123                          # PR #123: pick a model, tour is composed while you browse
pr-review                         # current branch's PR, or branch vs default branch
pr-review 123 --tour tour.json    # tour written by an agent; no model call
pr-review 123 --provider codex --model default --thinking low
pr-review --schema                # tour format, for agents
```

Inside Neovim: `:PrTour [123] [tour=FILE] [provider=… model=… thinking=…]`.

| Key | Action |
|---|---|
| `]r` / `[r` | next / previous tour step |
| `<CR>` (tour pane) | Preview a caller without leaving the tour. Changed files appear in the diff and unchanged files above the tour. Select `← here` to show the step again. Click a step under All steps or press Enter to update the code while keeping your place in the list. |
| `Ctrl-v` (insert or normal) / `<leader>ri` (normal) | paste a clipboard image in chat (Wayland, up to 5 MiB). Without an image, `Ctrl-v` pastes text in insert mode or starts Visual Block in normal mode. Use `/file` for a saved image. |
| `<CR>` (chat pane) | open a file link in a reply, or send the question (`Ctrl-s` in insert mode) |
| `Ctrl-o` (linked file) | return to the bottom of chat in the original review layout |
| `<leader>rq` | hide ↔ show the chat pane |
| `<leader>rz` or `:TourBack` | return to the current step after `gd` or closing panes, keeping chat and tour. `:TourBack` (also `:PrTourReset`) works from any tab while the tour tab is open. |
| `<leader>rm` | switch between the bottom panel and floating windows |
| `Ctrl-J` / `Ctrl-K` | open and focus the panel / collapse it and return to the diff |
| `Tab` (normal mode) | switch between Chat and Tour |
| `Ctrl-H` / `Ctrl-L` | move between floating windows |
| `Ctrl-C` (diff) | return to the last focused review pane |
| `Esc` (normal mode) or `×` | hide the focused pane or click its top-right corner to hide it |
| `<leader>rr` | add `path:line` (or the selection) and its code to the chat, staying in the diff |
| `<leader>rd` | toggle independent scrolling in plain view. Jumping to a step restores the aligned diff |
| `<leader>rl` | side by side ↔ single pane |
| `<leader>rb` | single pane: before ↔ after. Side by side: jump to the other side |
| `<leader>wm` | fullscreen the current pane ↔ restore (LazyVim's zoom key) |
| `<leader>wM` | expand the current pane across its row ↔ restore, keeping the other row the same size |
| `<leader>rh` | just the two diffs ↔ show the tour and file list again |
| `<leader>rv` | review local edits against the original PR head in a separate tab |
| `<leader>rf` | hide ↔ show the changed-files list |
| `<leader>e` | your normal file explorer (snacks/neo-tree), shown in place of the changed-files list |
| `<leader>ry` | copy a web link to the line or selection (GitHub PR "Files changed", or a commit permalink) |
| `<leader>rc` | copy `path:line` (or a range), for T3 |
| `<leader>ro` | reopen the review overview |
| `<leader>rB` | save OpenAPI and optionally insert into Bruno |
| `<leader>ra` | ask about the code under the cursor: jumps to the chat input |
| `<leader>re` | explain the current file (adds a note to the tour) |
| `<leader>rt` | hide ↔ show the review tour pane |
| `<leader>rR` | compose a new tour (choose a model again) |
| `q` (tour pane) | close the review |

Older tours may only have caller names. Use `<leader>rR` to regenerate them with links.

Tours are stored per head commit in `<git dir>/pr-tour/<sha>.json` and reused on reopen.

## Saved tours

Reopen the same review with `:PrTour` or `:PrTour 123` to reuse its saved tour.
Run `:PrTour history` from any worktree to read earlier versions in a separate tab,
even after the branch changes or the PR merges. Press `q` to return.
Tours live under the repository’s shared Git directory in `pr-tour/`.
Running `:e` in the tour pane restores the current step. Open files in a diff pane
or a new split instead.

## Performance during review

Chat searches tracked and non-ignored files through Git in the background.
When pr-tour starts Roslyn, it limits full-solution diagnostics to open files.
Go to definition and references still work across the solution. Other Neovim
sessions keep their usual settings.

## Large files

The review skips a file if its base, PR head or working copy exceeds 512 KiB.
The tour names skipped files, and Diffview and the model’s diff omit their contents.
Set `opts.max_file_bytes` in the plugin configuration to change the limit in bytes.
If all changes exceed the limit, the review reports that and leaves the editor alone.

## Saving during review

While a review is open, pr-tour disables LazyVim format-on-save, LSP pre-save
edits and Neovim EditorConfig whitespace cleanup for files in that checkout.
This covers chat edits and manual saves. You can still format explicitly with
`:LazyFormat`. Closing the review restores the previous settings.

## Reviewing CodeCompanion edits

Diffview refreshes as chat edits files, including new files. When the reply finishes,
the model updates the overview and the notes and steps for files edited since the
last successful refresh. Other steps stay in place. The updated tour appears in
`:PrTour history` under “local edits”, separate from the PR commit.

Use `<leader>rR` to rebuild the entire tour. A new tour opens both chat and tour panes.
Automatic updates keep your current layout. By default, the model looks up callers
when you visit a step, so you can start reviewing sooner.

Only pushes prompt for approval. Use `g2` to accept once or `g3` to decline.
Enter leaves the request pending.

Ask chat to look up public documentation. The DuckDuckGo search uses curl and
returns up to five links and snippets. It requires no API key and never opens
the result pages. Keep private details out of the query.

Press `<leader>rv` to compare the touched files against the PR head when you opened
the review. This includes new files and any other local edits in those same files.
Use `:DiffviewClose` to return. Ask the agent to commit and push when ready.
The agent is instructed to commit or push only on explicit chat requests. Each commit
includes the full contents of the named files. You can ask for a local commit and
then ask to push it later in the same review. The open diff updates in place.

Tour stages the full contents of each file changed by the agent, including
existing edits in that file, moves and deletions. Unrelated files stay as they
were. Use `git diff --cached` to review staged changes. Staging does not
create a commit. Requested local commits and public comments run immediately.

In an editable checkout, chat can delete, move or rename a file.
It checks for unsaved edits and refuses to overwrite another file. Include both
paths when committing a move.

Chat can also run builds, linters, generators and other project commands.
Commands run automatically
with your user permissions and can affect files outside the checkout.
Chat receives the last 12,000 bytes of output. Tour detects changes using
Git status before and after the command. Concurrent edits during a command can also be staged.

Chat can run focused tests in a package directory.
Supported commands include `pnpm test`, `node --test`, `pytest`, `go test`,
`cargo test` and `dotnet test`. Each run has a five-minute timeout.

## Git in CodeCompanion

Ask chat to inspect status, PR diffs, staged or unstaged edits, recent commits, the reflog,
branches, worktrees or stashes. `pr_git` runs these checks in the review checkout.
Ask for a specific file to narrow a large diff. Output is capped at 16 KB.

`pr_git_change` can fetch, switch to the reviewed branch,
fast-forward it, push without force or reset it to `origin`. These actions are
available for local reviews with a named branch outside fork PRs.

For example, ask “Reset this branch to origin.” This runs immediately,
fetches that branch, switches to it and discards local
commits and tracked edits with a hard reset. Git stops if another worktree
already has that branch checked out. Unsaved buffers and obstructing untracked
files block the reset. Other untracked files stay in place.

The result includes a recovery ref under `refs/pr-tour/backups/`. It points
to a stash commit when tracked edits existed, or the previous tip otherwise.
List backups with `git for-each-ref refs/pr-tour/backups/`. Use `<leader>rR`
to rebuild the tour after the branch changes.

See [Contributing](CONTRIBUTING.md) for test instructions. Licensed under [MIT](LICENSE).
