-- Run: nvim -l tests/spec.lua
local M = dofile((arg[0]:gsub("tests/spec.lua$", "nvim/lua/herdr_pr.lua")))
local n = 0
local function eq(a, b, what)
  n = n + 1
  if not vim.deep_equal(a, b) then
    io.stderr:write(string.format("FAIL %s\n  got:  %s\n  want: %s\n", what, vim.inspect(a), vim.inspect(b)))
    os.exit(1)
  end
end

-- threads: outdated falls back to originalLine, empty/pathless threads dropped
local threads = M._parse_threads({ data = { repository = { pullRequest = { reviewThreads = { nodes = {
  { isResolved = false, isOutdated = false, path = "a.rb", line = 7, comments = { nodes = {
    { author = { login = "ann" }, body = "why?" }, { author = { login = "bo" }, body = "because" } } } },
  { isResolved = true, isOutdated = true, path = "b.rb", originalLine = 3, comments = { nodes = { { body = "x" } } } },
  { isResolved = false, path = "c.rb", line = 1, comments = { nodes = {} } },
} } } } } })
eq(#threads, 2, "thread count")
eq(threads[1].text, "@ann: why?\n↳ @bo: because", "thread text")
eq({ threads[2].line, threads[2].resolved, threads[2].comments[1].author }, { 3, true, "ghost" }, "outdated thread")
eq(threads[2].text, "[resolved] [outdated] @ghost: x", "flags")
eq(M._parse_threads(nil), {}, "nil payload")

-- checks
eq(M._checks({ { conclusion = "SUCCESS" }, { state = "FAILURE" }, { status = "IN_PROGRESS", conclusion = "" }, { conclusion = "SKIPPED" } }),
  { pass = 2, fail = 1, pending = 1 }, "checks")
eq(M._checks(nil), { pass = 0, fail = 0, pending = 0 }, "no checks")

-- title mentions
eq(M._mentions("Review PR 12", 12), true, "PR 12")
eq(M._mentions("fix #12", 12), true, "#12")
eq(M._mentions("fix #123", 12), false, "#123 is not #12")
eq(M._mentions(nil, 12), false, "nil title")

-- rows: role + agent linking
local prs = {
  { number = 1, headRefName = "feat/a", author = { login = "me" } },
  { number = 2, headRefName = "feat/b", author = { login = "sam" }, reviewRequests = { { login = "me" } } },
  { number = 3, headRefName = "feat/c", author = { login = "sam" } },
  { number = 4, headRefName = "feat/d", author = { login = "sam" } },
}
local ags = { { pane_id = "p1", branch = "feat/a" }, { pane_id = "p2", branch = "main", terminal_title_stripped = "review #4" } }
local rows = M._rows(prs, ags, "me", { ["feat/a"] = "/wt/a" }, false)
eq(vim.tbl_map(function(r) return { r.pr.number, r.role, #r.agents, r.worktree } end, rows),
  { { 1, "authoring", 1, "/wt/a" }, { 2, "reviewing", 0 }, { 4, "reviewing", 1 } }, "rows")
eq(#M._rows(prs, ags, "me", {}, true), 4, "all rows")

-- unified diff hunks
local hunks = M._parse_hunks(table.concat({
  "diff --git a/x b/x", "--- a/x", "+++ b/x",
  "@@ -3 +3,2 @@ ctx", "-old three", "+new three", "+new four",
  "@@ -10,2 +10,0 @@", "-gone a", "-gone b",
  "@@ -0,0 +20 @@", "+added",
}, "\n"))
eq(hunks, {
  { start = 3, count = 2, old = { "old three" } },
  { start = 10, count = 0, old = { "gone a", "gone b" } },
  { start = 20, count = 1, old = {} },
}, "hunks")
eq(M._parse_hunks(""), {}, "empty diff")

-- composed messages
local msg = M._compose_notes({ { path = "a.rb", l1 = 3, l2 = 5, text = "rename this", code = "x = 1" }, { path = "b.rb", l1 = 9, l2 = 9, text = "why", code = "y" } }, "PR #1 (t)")
eq(msg:find("2 comments", 1, true) ~= nil and msg:find("1. a.rb:3-5", 1, true) ~= nil and msg:find("2. b.rb:9\n", 1, true) ~= nil, true, "notes message")
local tmsg = M._compose_threads({ threads[1] }, "PR #1 (t)", "https://x/pull/1")
eq(tmsg:find("this review thread on PR #1 (t) https://x/pull/1.", 1, true) ~= nil and tmsg:find("1. a.rb:7\n   @ann: why?\n   @bo: because", 1, true) ~= nil, true, "threads message")

print(n .. " assertions passed")
