---
name: pr-tour
description: Open a pull request in the user's Neovim as a guided review tour, with a tour you write yourself. Use after you open or update a PR and the user wants to review it, or when they ask to "review this in nvim", "open the PR tour", or "walk me through the PR".
---

# pr-tour: hand a PR to the user's Neovim

`pr-review` opens a terminal window with Neovim on the PR: side-by-side diff (diffview),
a tour pane, per-file notes, and a chat pane. If you pass a tour you wrote, no model
is called to compose one. You wrote the change, so your tour explains intent better and
costs fewer tokens than a fresh agent working it out.

## Steps

1. Make sure the PR's latest commit is pushed and checked out (or at least fetched).
2. Print the schema and rules: `pr-review --schema`. Follow them exactly.
3. Write the tour JSON to a file outside the working tree, e.g.
   `"$(git rev-parse --git-common-dir)/pr-tour/incoming-<PR>.json"`.
   - `head_sha` must be `git rev-parse HEAD` of the PR head. A tour for an older
     commit opens with a "stale" warning.
   - Start with `gist`: the simplest explanation of all the changes, 1-3 short sentences
     with no jargon or code names. It's the first thing the user reads.
   - Write it for a reviewer who hasn't seen the code: what changed, why, where to
     start, what to check. Name real risks; don't invent any.
   - Use line numbers from the files at `head_sha` (or the merge base, for `"side": "old"`).
     Check them with `grep -n` or by reading the file.
   - Add an entry to `files` for every changed file, with its `purpose` (what the file
     is for, regardless of this change) and `terms`: up to 5 names in it that a newcomer
     wouldn't know and needs, each with a plain-English meaning.
   - Give each step `callers`: a 2–6 line call diagram from where execution starts (a
     route, job, UI action or test) down to the step's code, marked `← here`. End each
     caller with the verified `path:line` in backticks where it calls the next item,
     including unchanged files. Follow the example in `pr-review --schema`.
4. Open it: `pr-review <PR> --tour <file>`. Add `--repo <dir>` when you're not in the repo.
   From an agent it opens a new terminal window and returns at once.
5. Tell the user it's open. Questions they ask inside Neovim use the provider they last
   chose there; you can preselect one with `--provider <name> --model <id> [--thinking <level>]`.
   Use a provider name from the user’s Tour configuration.

Without `--tour`, Neovim asks the user for provider, model and thinking level, then
composes the tour itself while they browse the diff.
