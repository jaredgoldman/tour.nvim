#!/usr/bin/env bash
# Builds a throwaway repo under ~/Work/scratch and runs the headless smoke test.
#   PR_TOUR_DIFFVIEW=/path/to/diffview.nvim tests/run.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
# Pin the adapter API and diff layout used by the integration tests.
install_dependency() {
  local target=$1 project=$2 revision=$3
  if [[ ! -d $target ]]; then
    git init -q "$target"
    git -C "$target" fetch -q --depth 1 "https://github.com/$project.git" "$revision"
    git -C "$target" checkout -q --detach FETCH_HEAD
  fi
}

diffview=${PR_TOUR_DIFFVIEW:-$here/../.deps/diffview.nvim}
codecompanion=${PR_TOUR_CODECOMPANION:-$here/../.deps/codecompanion.nvim}
plenary=${PR_TOUR_PLENARY:-$here/../.deps/plenary.nvim}
install_dependency "$diffview" sindrets/diffview.nvim 4516612fe98ff56ae0415a259ff6361a89419b0a
install_dependency "$codecompanion" olimorris/codecompanion.nvim ce09e2f68ab377a40227d1b46876156696dffdc1
install_dependency "$plenary" nvim-lua/plenary.nvim 74b06c6c75e4eeb3108ec01852001636d85a932b

scratch=${PR_TOUR_TEST_REPO:-$HOME/Work/scratch}
mkdir -p "$scratch"
repo=$(mktemp -d "$scratch/tour.XXXXXXXX")
trap 'rm -rf -- "$repo"' EXIT
mkdir -p "$repo/src"
cd "$repo"
git init -q -b main
git config user.email test@example.com
git config user.name test
printf '\nimport { fetchUser } from "./api";\nfetchUser("a");\n' >"src/user route.ts"
printf 'export function get(key: string): string | undefined {\n  return store[key];\n}\n\nconst store: Record<string, string> = {};\n\nexport function set(key: string, value: string) {\n  store[key] = value;\n}\n' >src/cache.ts
printf 'import { get, set } from "./cache";\n\nexport async function fetchUser(id: string) {\n  const res = await fetch(`/users/${id}`);\n  return res.text();\n}\n' >src/api.ts
git add -A && git commit -qm base
git checkout -qb feature
printf 'const store = new Map<string, { value: string; expires: number }>();\n\nexport function get(key: string, now = Date.now()): string | undefined {\n  const hit = store.get(key);\n  if (!hit) return undefined;\n  if (hit.expires <= now) {\n    store.delete(key);\n    return undefined;\n  }\n  return hit.value;\n}\n\nexport function set(key: string, value: string, ttlMs = 60_000, now = Date.now()) {\n  store.set(key, { value, expires: now + ttlMs });\n}\n' >src/cache.ts
printf 'import { get, set } from "./cache";\n\nexport async function fetchUser(id: string) {\n  const cached = get(`user:${id}`);\n  if (cached) return cached;\n  const res = await fetch(`/users/${id}`);\n  const body = await res.text();\n  set(`user:${id}`, body, 30_000);\n  return body;\n}\n' >src/api.ts
printf 'import { get, set } from "./cache";\ntest("expires", () => {\n  set("a", "1", 10, 0);\n  expect(get("a", 5)).toBe("1");\n  expect(get("a", 10)).toBeUndefined();\n});\n' >src/cache.test.ts
git add -A && git commit -qm "Add TTL cache for user lookups"

status=0
PR_TOUR_PLUGIN="$here/.." timeout 10 nvim --headless --clean -u NONE \
  -c 'lua dofile(vim.env.PR_TOUR_PLUGIN .. "/tests/floats.lua")' || status=$?
PR_TOUR_TEST_REPO=$repo PR_TOUR_DIFFVIEW=$diffview XDG_DATA_HOME=$repo/.xdg-data \
  timeout 120 nvim --headless --clean -u NONE -l "$here/smoke.lua" || status=$?
echo "--- CodeCompanion chat"
PR_TOUR_TEST_REPO=$repo PR_TOUR_DIFFVIEW=$diffview PR_TOUR_CODECOMPANION=$codecompanion PR_TOUR_PLENARY=$plenary \
  XDG_DATA_HOME=$repo/.xdg-data timeout 120 nvim --headless --clean -u NONE -l "$here/cc.lua" || status=$?
exit $status
