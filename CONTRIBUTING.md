# Contributing

Run `bash tests/run.sh` from the repository root with Neovim 0.12, Git, Bash,
Node.js, ripgrep and GNU timeout installed. The suite uses temporary Git
repositories, fake inference and local remotes. On first run it downloads
test dependencies into `.deps/`. Set `PR_TOUR_DIFFVIEW`, `PR_TOUR_CODECOMPANION`
and `PR_TOUR_PLENARY` to use existing checkouts.

For a bug fix, add a regression test and include the steps to reproduce in your
pull request. Use fictional examples and remove private URLs, paths, ticket
text, tokens and model output from logs before posting.
