-- herdr-pr: a local PR review cockpit for the Claude Code agent in the pane
-- next door. Diffs come from diffview.nvim, PR review threads show up as
-- diagnostics on the real files, and your own notes stay local until you
-- send them to the agent in one batch. Nothing here writes to GitHub.
local M = {}
package.loaded["herdr_pr"] = M

local HERDR = vim.env.HERDR_BIN_PATH or "herdr"
local ns = vim.api.nvim_create_namespace("herdr_pr")
local sev = vim.diagnostic.severity

---@class HerdrPrState
local S = {
  root = nil, -- worktree root the review is anchored to
  pr = nil, -- gh pr json, or nil when the branch has no PR
  branch = nil,
  agent = nil, -- herdr pane id of the agent notes are sent to
  agent_status = nil,
  threads = {}, -- PR review threads: {path, line, resolved, outdated, comments, text}
  notes = {}, -- local notes: {path, l1, l2, text, code}
  timer = nil,
  base = nil, -- sha the diff is taken against
  unified = vim.g.herdr_pr_unified == true, -- one-column diff instead of side by side
}
M.state = S
M.config = { prefix = vim.g.herdr_pr_prefix or "<leader>h" }

-- ── small helpers ───────────────────────────────────────────────────────────

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "herdr-pr" })
end

local function run(cmd, cwd)
  local ok, proc = pcall(vim.system, cmd, { cwd = cwd, text = true })
  if not ok then
    return nil, tostring(proc)
  end
  local r = proc:wait()
  if r.code ~= 0 then
    return nil, vim.trim((r.stderr or "") .. (r.stdout or ""))
  end
  return vim.trim(r.stdout or "")
end

local function decode(s)
  local ok, v = pcall(vim.json.decode, s or "", { luanil = { object = true, array = true } })
  return ok and v or nil
end

local function run_json(cmd, cwd)
  local out, err = run(cmd, cwd)
  if not out then
    return nil, err
  end
  return decode(out)
end

local function run_async(cmd, cwd, cb)
  local ok = pcall(vim.system, cmd, { cwd = cwd, text = true }, function(r)
    vim.schedule(function()
      cb(r.code == 0 and r.stdout or nil, (r.stderr or "") .. (r.stdout or ""))
    end)
  end)
  if not ok then
    cb(nil, "could not run " .. cmd[1])
  end
end

local function first_line(s, max)
  s = (s or ""):gsub("\r", ""):match("^[^\n]*") or ""
  max = max or 90
  return #s > max and (s:sub(1, max - 1) .. "…") or s
end

local function real(p)
  return p and (vim.uv.fs_realpath(p) or p) or nil
end

--- Path of a buffer relative to the review root, or nil for anything that is
--- not a real file inside it (diffview's left side, octo buffers, ...).
local function rel_path(buf)
  if not S.root then
    return nil
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" or name:match("^%a[%w+.-]*://") then
    return nil
  end
  name = real(name) or name
  local prefix = S.root .. "/"
  if name:sub(1, #prefix) == prefix then
    return name:sub(#prefix + 1)
  end
  return nil
end

local function pr_label()
  if S.pr then
    return string.format("PR #%d (%s)", S.pr.number, S.pr.title or "")
  end
  return "branch " .. (S.branch or "?")
end

-- ── herdr ───────────────────────────────────────────────────────────────────

local function agents()
  local v = run_json({ HERDR, "agent", "list" })
  return v and v.result and v.result.agents or {}
end

local function agent_line(a)
  return string.format("%-8s %-7s %s  —  %s", a.pane_id, a.agent_status or "?", a.terminal_title_stripped or a.agent or "",
    vim.fn.fnamemodify(a.cwd or "", ":~"))
end

--- Resolve the agent to talk to, asking once when none is attached.
local function with_agent(cb)
  if S.agent then
    return cb(S.agent)
  end
  local list = agents()
  if #list == 0 then
    return notify("no agents are running in herdr", vim.log.levels.WARN)
  end
  -- agents in this worktree first
  table.sort(list, function(a, b)
    local am, bm = real(a.cwd) == S.root, real(b.cwd) == S.root
    if am ~= bm then
      return am
    end
    return a.pane_id < b.pane_id
  end)
  vim.ui.select(list, { prompt = "Send to which agent?", format_item = agent_line }, function(a)
    if a then
      S.agent = a.pane_id
      M.watch()
      cb(S.agent)
    end
  end)
end

local function prompt_agent(text, what)
  with_agent(function(agent)
    local _, err = run({ HERDR, "agent", "prompt", agent, text })
    if err then
      return notify("could not reach agent " .. agent .. ": " .. err, vim.log.levels.ERROR)
    end
    notify(string.format("sent %s to agent %s", what, agent))
  end)
end

-- ── diagnostics: PR threads + local notes ───────────────────────────────────

local function apply(buf)
  if not vim.api.nvim_buf_is_loaded(buf) then
    return
  end
  local rel = rel_path(buf)
  if not rel then
    return
  end
  local last = math.max(vim.api.nvim_buf_line_count(buf), 1)
  local function clamp(l)
    return math.min(math.max(l or 1, 1), last) - 1
  end
  local out = {}
  for _, t in ipairs(S.threads) do
    if t.path == rel then
      out[#out + 1] = {
        lnum = clamp(t.line),
        col = 0,
        severity = t.resolved and sev.HINT or sev.WARN,
        source = "PR thread",
        message = t.text,
      }
    end
  end
  for _, n in ipairs(S.notes) do
    if n.path == rel then
      out[#out + 1] = {
        lnum = clamp(n.l1),
        end_lnum = clamp(n.l2),
        col = 0,
        severity = sev.INFO,
        source = "note to agent",
        message = n.text,
      }
    end
  end
  vim.diagnostic.set(ns, buf, out)
end

-- ── unified diff overlay ────────────────────────────────────────────────────
-- diffview has no inline layout, so unified mode shows its single-window
-- layout (the real file) and draws the diff on top: added lines tinted,
-- removed lines as virtual lines where they used to be.
local uns = vim.api.nvim_create_namespace("herdr_pr_unified")

--- Parse `git diff -U0` output into hunks: { start, count, old = {lines} },
--- where start/count describe the new side.
function M._parse_hunks(diff)
  local hunks, cur = {}, nil
  for line in ((diff or "") .. "\n"):gmatch("(.-)\n") do
    local start, count = line:match("^@@ %-%d+,?%d* %+(%d+),?(%d*) @@")
    if start then
      cur = { start = tonumber(start), count = count == "" and 1 or tonumber(count), old = {} }
      hunks[#hunks + 1] = cur
    elseif cur and line:sub(1, 1) == "-" then
      cur.old[#cur.old + 1] = line:sub(2)
    end
  end
  return hunks
end

local function unified(buf)
  local rel = rel_path(buf)
  if not rel or not vim.api.nvim_buf_is_loaded(buf) then
    return
  end
  if not S.unified then
    return vim.api.nvim_buf_clear_namespace(buf, uns, 0, -1)
  end
  run_async({ "git", "diff", "-U0", "--no-color", S.base or "HEAD", "--", rel }, S.root, function(out)
    if not vim.api.nvim_buf_is_loaded(buf) then
      return
    end
    vim.api.nvim_buf_clear_namespace(buf, uns, 0, -1)
    if not out or not S.unified then -- toggled off while git was running
      return
    end
    local last = vim.api.nvim_buf_line_count(buf)
    for _, h in ipairs(M._parse_hunks(out)) do
      for l = h.start, math.min(h.start + h.count - 1, last) do
        vim.api.nvim_buf_set_extmark(buf, uns, l - 1, 0, { line_hl_group = "DiffAdd", sign_text = "+", sign_hl_group = "Added" })
      end
      if #h.old > 0 then
        local virt = {}
        for _, text in ipairs(h.old) do
          virt[#virt + 1] = { { "- " .. text, "DiffDelete" } }
        end
        -- a pure deletion (count 0) sits after line `start`; otherwise the old
        -- lines go above the first line that replaced them
        local above = h.count > 0 or h.start == 0
        local row = math.min(math.max(h.start, 1), last) - 1
        vim.api.nvim_buf_set_extmark(buf, uns, row, 0, { virt_lines = virt, virt_lines_above = above })
      end
    end
  end)
end

local function apply_all()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    -- one odd buffer must not stop the rest from being decorated
    pcall(apply, buf)
    pcall(unified, buf)
  end
end

local function thread_text(t)
  local parts = {}
  for _, c in ipairs(t.comments) do
    parts[#parts + 1] = "@" .. c.author .. ": " .. c.body
  end
  local flags = (t.resolved and "[resolved] " or "") .. (t.outdated and "[outdated] " or "")
  return flags .. table.concat(parts, "\n↳ ")
end

local THREADS_QUERY = [[
query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){pullRequest(number:$number){
reviewThreads(first:100){nodes{isResolved isOutdated path line originalLine
comments(first:30){nodes{author{login} body url}}}}}}}]]

--- Parse the reviewThreads GraphQL payload into the thread list.
function M._parse_threads(payload)
  local nodes = vim.tbl_get(payload or {}, "data", "repository", "pullRequest", "reviewThreads", "nodes") or {}
  local out = {}
  for _, n in ipairs(nodes) do
    local comments = {}
    for _, c in ipairs(vim.tbl_get(n, "comments", "nodes") or {}) do
      comments[#comments + 1] = { author = vim.tbl_get(c, "author", "login") or "ghost", body = c.body or "", url = c.url }
    end
    if n.path and #comments > 0 then
      local t = {
        path = n.path,
        line = n.line or n.originalLine or 1,
        resolved = n.isResolved == true,
        outdated = n.isOutdated == true,
        comments = comments,
      }
      t.text = thread_text(t)
      out[#out + 1] = t
    end
  end
  return out
end

local function unresolved()
  return vim.tbl_filter(function(t)
    return not t.resolved
  end, S.threads)
end

function M.refresh(quiet)
  pcall(vim.cmd, "checktime")
  pcall(vim.cmd, "DiffviewRefresh")
  if not S.pr then
    apply_all()
    return
  end
  local owner, name = (S.pr.url or ""):match("github%.com/([^/]+)/([^/]+)/pull/")
  if not owner then
    return
  end
  run_async({ "gh", "api", "graphql", "-f", "query=" .. THREADS_QUERY, "-F", "owner=" .. owner, "-F", "name=" .. name,
    "-F", "number=" .. S.pr.number }, S.root, function(out, err)
    if not out then
      return notify("could not load PR threads: " .. first_line(err, 200), vim.log.levels.WARN)
    end
    S.threads = M._parse_threads(decode(out))
    apply_all()
    if not quiet then
      notify(string.format("%s · %d unresolved of %d threads", pr_label(), #unresolved(), #S.threads))
    end
  end)
end

-- ── notes to the agent ──────────────────────────────────────────────────────

local function snippet(buf, l1, l2)
  local max = 14
  local lines = vim.api.nvim_buf_get_lines(buf, l1 - 1, math.min(l2, l1 + max - 1), false)
  if l2 - l1 + 1 > max then
    lines[#lines + 1] = "…"
  end
  return table.concat(lines, "\n")
end

--- Add a local note on the current line or visual selection.
function M.note()
  local buf = vim.api.nvim_get_current_buf()
  local rel = rel_path(buf)
  if not rel then
    return notify("put the cursor in a file of this worktree (the right-hand side of the diff)", vim.log.levels.WARN)
  end
  local l1, l2 = vim.fn.line("."), vim.fn.line(".")
  local mode = vim.fn.mode()
  if mode == "v" or mode == "V" or mode == "\22" then
    l1, l2 = vim.fn.line("v"), vim.fn.line(".")
    if l1 > l2 then
      l1, l2 = l2, l1
    end
    vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
  end
  local where = rel .. ":" .. (l1 == l2 and l1 or (l1 .. "-" .. l2))
  vim.ui.input({ prompt = "Note to agent (" .. where .. "): " }, function(text)
    if not text or vim.trim(text) == "" then
      return
    end
    S.notes[#S.notes + 1] = { path = rel, l1 = l1, l2 = l2, text = vim.trim(text), code = snippet(buf, l1, l2) }
    apply(buf)
    notify(string.format("%d note%s pending — %ss sends them", #S.notes, #S.notes == 1 and "" or "s", M.config.prefix))
  end)
end

local function note_at_cursor()
  local rel = rel_path(0)
  local l = vim.fn.line(".")
  for i, n in ipairs(S.notes) do
    if n.path == rel and l >= n.l1 and l <= n.l2 then
      return i
    end
  end
end

function M.delete_note()
  local i = note_at_cursor()
  if not i then
    return notify("no note on this line", vim.log.levels.WARN)
  end
  table.remove(S.notes, i)
  apply(vim.api.nvim_get_current_buf())
  notify(#S.notes .. " notes pending")
end

--- The message the agent receives for a batch of notes.
function M._compose_notes(notes, label)
  local out = {
    string.format("Review notes from me on %s — %d comment%s. Address each one, then tell me what you changed. Do not post anything to GitHub.",
      label, #notes, #notes == 1 and "" or "s"),
    "",
  }
  for i, n in ipairs(notes) do
    local where = n.path .. ":" .. (n.l1 == n.l2 and n.l1 or (n.l1 .. "-" .. n.l2))
    vim.list_extend(out, { string.format("%d. %s", i, where), "~~~", n.code, "~~~", n.text, "" })
  end
  return table.concat(out, "\n")
end

function M.send()
  if #S.notes == 0 then
    return notify("no pending notes — " .. M.config.prefix .. "c adds one", vim.log.levels.WARN)
  end
  local notes = S.notes
  with_agent(function(agent)
    local _, err = run({ HERDR, "agent", "prompt", agent, M._compose_notes(notes, pr_label()) })
    if err then
      return notify("could not reach agent " .. agent .. ": " .. err, vim.log.levels.ERROR)
    end
    S.notes = {}
    apply_all()
    notify(string.format("sent %d note%s to agent %s", #notes, #notes == 1 and "" or "s", agent))
  end)
end

-- ── PR threads → agent ──────────────────────────────────────────────────────

--- The message the agent receives for a set of PR review threads.
function M._compose_threads(threads, label, url)
  local out = {
    string.format("Address %s on %s%s.", #threads == 1 and "this review thread" or ("these " .. #threads .. " unresolved review threads"),
      label, url and (" " .. url) or ""),
    "For each one: fix it if the reviewer is right, otherwise say why not. Then tell me what you changed and draft a reply per thread for me to approve. Do not post anything to GitHub.",
    "",
  }
  for i, t in ipairs(threads) do
    out[#out + 1] = string.format("%d. %s:%d%s", i, t.path, t.line, t.outdated and " (outdated)" or "")
    for _, c in ipairs(t.comments) do
      out[#out + 1] = "   @" .. c.author .. ": " .. c.body:gsub("\r", ""):gsub("\n", "\n   ")
    end
    out[#out + 1] = ""
  end
  return table.concat(out, "\n")
end

function M.fix_thread()
  local rel, l = rel_path(0), vim.fn.line(".")
  local hit = vim.tbl_filter(function(t)
    return t.path == rel and t.line == l
  end, S.threads)
  if #hit == 0 then
    return notify("no PR thread on this line", vim.log.levels.WARN)
  end
  prompt_agent(M._compose_threads(hit, pr_label(), S.pr and S.pr.url), #hit == 1 and "the thread" or (#hit .. " threads"))
end

function M.fix_all()
  local open = unresolved()
  if #open == 0 then
    return notify("no unresolved threads", vim.log.levels.WARN)
  end
  prompt_agent(M._compose_threads(open, pr_label(), S.pr and S.pr.url), #open .. " unresolved threads")
end

--- Everything worth visiting, in the quickfix list.
function M.list()
  local items = {}
  for _, t in ipairs(S.threads) do
    if not t.resolved then
      items[#items + 1] = { filename = S.root .. "/" .. t.path, lnum = t.line, type = "W", text = first_line(t.text, 160) }
    end
  end
  for _, n in ipairs(S.notes) do
    items[#items + 1] = { filename = S.root .. "/" .. n.path, lnum = n.l1, type = "I", text = "note: " .. first_line(n.text, 160) }
  end
  if #items == 0 then
    return notify("no unresolved threads or pending notes")
  end
  vim.fn.setqflist({}, " ", { title = "herdr-pr: " .. pr_label(), items = items })
  vim.cmd("botright copen")
end

function M.jump(count)
  vim.diagnostic.jump({ namespace = ns, count = count, float = true })
end

-- ── agent watcher ───────────────────────────────────────────────────────────

--- Poll the agent's state; when it stops working, pull its changes into view.
function M.watch()
  if S.timer or not S.agent then
    return
  end
  S.timer = vim.uv.new_timer()
  S.timer:start(1000, 3000, function()
    local agent = S.agent
    pcall(vim.system, { HERDR, "agent", "get", agent }, { text = true }, function(r)
      if r.code ~= 0 then
        return
      end
      vim.schedule(function()
        local status = vim.tbl_get(decode(r.stdout) or {}, "result", "agent", "agent_status")
        local was = S.agent_status
        if not status or status == was or agent ~= S.agent then
          return
        end
        S.agent_status = status
        vim.g.herdr_pr_status = "agent " .. status
        if was == "working" then
          M.refresh(true)
          notify(status == "blocked" and "agent is waiting on you" or "agent finished — diff refreshed")
        end
      end)
    end)
  end)
end

function M.goto_agent()
  with_agent(function(agent)
    run({ HERDR, "agent", "focus", agent })
  end)
end

-- ── opening a review ────────────────────────────────────────────────────────

local PR_FIELDS = "number,title,url,state,headRefName,baseRefName,author,isDraft,reviewDecision,statusCheckRollup"

--- Summarise statusCheckRollup as pass/fail/pending counts.
function M._checks(rollup)
  local c = { pass = 0, fail = 0, pending = 0 }
  for _, x in ipairs(rollup or {}) do
    local s = (x.conclusion ~= nil and x.conclusion ~= "" and x.conclusion or x.state or x.status or ""):upper()
    if s == "SUCCESS" or s == "NEUTRAL" or s == "SKIPPED" then
      c.pass = c.pass + 1
    elseif s == "FAILURE" or s == "ERROR" or s == "TIMED_OUT" or s == "CANCELLED" or s == "ACTION_REQUIRED" or s == "STARTUP_FAILURE" then
      c.fail = c.fail + 1
    else
      c.pending = c.pending + 1
    end
  end
  return c
end

local function checks_label(rollup, short)
  local c = M._checks(rollup)
  if c.fail > 0 then
    return short and "✗" or ("✗ " .. c.fail .. " failing")
  elseif c.pending > 0 then
    return short and "●" or ("● " .. c.pending .. " running")
  elseif c.pass > 0 then
    return short and "✓" or "✓ checks"
  end
  return short and "–" or "– no checks"
end

--- What to diff against: the merge-base with the PR base (or the default branch).
local function diff_base(root, pr)
  local candidates = {}
  if pr and pr.baseRefName then
    candidates = { "origin/" .. pr.baseRefName, pr.baseRefName }
  else
    local def = run({ "git", "symbolic-ref", "--short", "refs/remotes/origin/HEAD" }, root)
    candidates = { def or "origin/main", "origin/master" }
  end
  for _, ref in ipairs(candidates) do
    local sha = run({ "git", "merge-base", ref, "HEAD" }, root)
    if sha and sha ~= "" then
      return sha, ref
    end
  end
end

--- (Re)open diffview on S.base in the current layout: side by side, or the
--- single-window layout that the unified overlay draws on.
function M._show_diff()
  if vim.fn.exists(":DiffviewOpen") == 0 then
    pcall(function()
      require("lazy").load({ plugins = { "diffview.nvim" } })
    end)
  end
  pcall(vim.cmd, "DiffviewClose")
  local okc, conf = pcall(function()
    return require("diffview.config").get_config()
  end)
  if okc and conf and conf.view and conf.view.default then
    M._split_layout = M._split_layout or conf.view.default.layout
    conf.view.default.layout = S.unified and "diff1_plain" or M._split_layout
  end
  -- A single rev diffs against the working tree, so the file shown is the real
  -- one: editable, LSP-aware, and includes the agent's uncommitted work.
  local ok, err = pcall(vim.cmd, S.base and ("DiffviewOpen " .. S.base) or "DiffviewOpen")
  if not ok then
    notify("diffview.nvim failed to open: " .. tostring(err), vim.log.levels.ERROR)
  end
end

--- Switch between the unified and the side-by-side diff.
function M.toggle_unified()
  S.unified = not S.unified
  M._show_diff()
  vim.defer_fn(apply_all, 300)
  notify(S.unified and "unified diff" or "side-by-side diff")
end

--- Open the cockpit. opts: { cwd, agent, pr } — all optional.
function M.open(opts)
  opts = opts or {}
  local cwd = opts.cwd or vim.fn.getcwd()
  local root = run({ "git", "rev-parse", "--show-toplevel" }, cwd)
  if not root then
    return notify(vim.fn.fnamemodify(cwd, ":~") .. " is not a git worktree — " .. M.config.prefix .. "p picks a PR", vim.log.levels.WARN)
  end
  S.root = real(root)
  S.branch = run({ "git", "branch", "--show-current" }, root)
  S.agent = opts.agent or S.agent
  S.agent_status = nil
  S.threads, S.notes = {}, {}
  S.pr = opts.pr or run_json({ "gh", "pr", "view", "--json", PR_FIELDS }, root)
  vim.cmd.tcd(vim.fn.fnameescape(root))

  local sha, ref = diff_base(root, S.pr)
  local head = run({ "git", "rev-parse", "HEAD" }, root)
  S.base = (sha and sha ~= head) and sha or nil
  M._show_diff()


  local bits = { pr_label() }
  if S.pr then
    if S.pr.state and S.pr.state ~= "OPEN" then
      bits[#bits + 1] = S.pr.state:lower()
    end
    bits[#bits + 1] = checks_label(S.pr.statusCheckRollup)
    if S.pr.reviewDecision and S.pr.reviewDecision ~= "" then
      bits[#bits + 1] = S.pr.reviewDecision:lower():gsub("_", " ")
    end
  else
    bits[#bits + 1] = "no PR — diff vs " .. (ref or "working tree")
  end
  bits[#bits + 1] = S.agent and ("agent " .. S.agent) or "no agent attached"
  bits[#bits + 1] = M.config.prefix .. "? for keys"
  notify(table.concat(bits, " · "))
  M.refresh(true)
  M.watch()
end

--- Open the PR in octo.nvim, for the things that do go to GitHub.
function M.octo()
  if not S.pr then
    return notify("this branch has no PR", vim.log.levels.WARN)
  end
  vim.cmd("tabnew")
  vim.cmd("Octo " .. S.pr.url)
end

-- ── PR picker across agents ─────────────────────────────────────────────────

local function worktrees(cwd)
  local map = {}
  local out = run({ "git", "worktree", "list", "--porcelain" }, cwd) or ""
  local path
  for line in out:gmatch("[^\n]+") do
    path = line:match("^worktree (.+)") or path
    local branch = line:match("^branch refs/heads/(.+)")
    if branch and path then
      map[branch] = path
    end
  end
  return map
end

--- Does an agent's title mention PR number n ("#12", "PR 12")?
function M._mentions(title, n)
  title = " " .. (title or ""):lower() .. " "
  return title:find("#" .. n .. "%D") ~= nil or title:find("pr%s+" .. n .. "%D") ~= nil
end

--- Classify PRs of one repo against the agents working in it.
--- Returns picker rows: { pr, role, agents, worktree }.
function M._rows(prs, repo_agents, me, trees, all)
  local rows = {}
  for _, pr in ipairs(prs) do
    local linked = {}
    for _, a in ipairs(repo_agents) do
      if a.branch == pr.headRefName or M._mentions(a.terminal_title_stripped, pr.number) then
        linked[#linked + 1] = a
      end
    end
    local mine = vim.tbl_get(pr, "author", "login") == me
    local asked = false
    for _, r in ipairs(pr.reviewRequests or {}) do
      asked = asked or r.login == me
    end
    local role = mine and "authoring" or ((asked or #linked > 0) and "reviewing" or "other")
    if all or role ~= "other" then
      rows[#rows + 1] = { pr = pr, role = role, agents = linked, worktree = trees[pr.headRefName] }
    end
  end
  return rows
end

local function row_label(r)
  local who = {}
  for _, a in ipairs(r.agents) do
    who[#who + 1] = a.pane_id .. " " .. (a.agent_status or "?")
  end
  -- what you scan for goes first: pickers cut long lines on the right
  local repo = (r.pr.url or ""):match("github%.com/[^/]+/([^/]+)/pull/") or "?"
  return string.format("%-9s %s %s#%d %s%s%s", r.role, checks_label(r.pr.statusCheckRollup, true), repo, r.pr.number,
    #who > 0 and ("⚡" .. table.concat(who, ", ") .. " ") or "", r.worktree and "" or "(octo) ", first_line(r.pr.title, 70))
end

--- Pick from the open PRs of every repo an agent is working in.
function M.pick(opts)
  opts = opts or {}
  local me = run({ "gh", "api", "user", "-q", ".login" })
  if not me then
    return notify("gh is not logged in (gh auth login)", vim.log.levels.ERROR)
  end
  -- group agents by repository (shared git dir), noting each one's branch
  local repos = {}
  for _, a in ipairs(agents()) do
    local common = a.cwd and run({ "git", "rev-parse", "--path-format=absolute", "--git-common-dir" }, a.cwd)
    if common then
      a.branch = run({ "git", "branch", "--show-current" }, a.cwd)
      repos[common] = repos[common] or { cwd = a.cwd, agents = {} }
      table.insert(repos[common].agents, a)
    end
  end
  local here = run({ "git", "rev-parse", "--path-format=absolute", "--git-common-dir" }, vim.fn.getcwd())
  if here and not repos[here] then
    repos[here] = { cwd = vim.fn.getcwd(), agents = {} }
  end
  local pending, rows = vim.tbl_count(repos), {}
  if pending == 0 then
    return notify("no agents are working in a git repository", vim.log.levels.WARN)
  end
  notify("loading PRs from " .. pending .. " repositories…")
  local function done()
    pending = pending - 1
    if pending > 0 then
      return
    end
    if #rows == 0 then
      return notify("no open PRs you or your agents are involved in")
    end
    local order = { authoring = 1, reviewing = 2, other = 3 }
    table.sort(rows, function(a, b)
      if a.role ~= b.role then
        return order[a.role] < order[b.role]
      end
      if (#a.agents > 0) ~= (#b.agents > 0) then
        return #a.agents > 0
      end
      return (a.pr.updatedAt or "") > (b.pr.updatedAt or "")
    end)
    vim.ui.select(rows, { prompt = "Open PR", format_item = row_label }, function(r)
      if not r then
        return
      end
      local agent = r.agents[1] and r.agents[1].pane_id or nil
      if r.worktree then
        M.open({ cwd = r.worktree, pr = r.pr, agent = agent })
      else
        S.pr, S.agent = r.pr, agent or S.agent
        vim.cmd("Octo " .. r.pr.url)
      end
    end)
  end
  for _, repo in pairs(repos) do
    local trees = worktrees(repo.cwd)
    run_async({ "gh", "pr", "list", "--state", "open", "--limit", "60", "--json", PR_FIELDS .. ",reviewRequests,updatedAt" },
      repo.cwd, function(out, err)
        local prs = out and decode(out)
        if prs then
          vim.list_extend(rows, M._rows(prs, repo.agents, me, trees, opts.all))
        else
          notify(vim.fn.fnamemodify(repo.cwd, ":~") .. ": " .. first_line(err, 160), vim.log.levels.WARN)
        end
        done()
      end)
  end
end

-- ── keys, help, setup ───────────────────────────────────────────────────────

local KEYS = {
  { "c", "note", "note to the agent on this line / selection", { "n", "x" } },
  { "s", "send", "send all pending notes to the agent" },
  { "x", "delete_note", "delete the note under the cursor" },
  { "f", "fix_thread", "ask the agent to address the PR thread on this line" },
  { "F", "fix_all", "ask the agent to address every unresolved thread" },
  { "t", "list", "unresolved threads + pending notes → quickfix" },
  { "n", function() M.jump(1) end, "next thread / note" },
  { "N", function() M.jump(-1) end, "previous thread / note" },
  { "a", "goto_agent", "jump to the agent's pane" },
  { "u", "toggle_unified", "unified ⇄ side-by-side diff" },
  { "r", "refresh", "reload the diff and PR threads" },
  { "o", "octo", "open the PR in Octo (reply / approve on GitHub)" },
  { "p", "pick", "pick another PR" },
  { "P", function() M.pick({ all = true }) end, "pick from every open PR" },
  { "?", "help", "this help" },
}

function M.help()
  local lines = { " " .. pr_label(), " agent: " .. (S.agent and (S.agent .. " (" .. (S.agent_status or "?") .. ")") or "none attached"), "" }
  for _, k in ipairs(KEYS) do
    lines[#lines + 1] = string.format(" %-12s %s", M.config.prefix .. k[1], k[3])
  end
  vim.list_extend(lines, { "", " Threads and notes are diagnostics: K-style floats and ]d / [d work too.", " q closes this window." })
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  local width = 0
  for _, l in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(l) + 1)
  end
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor", style = "minimal", border = "rounded", title = " herdr-pr ",
    width = width, height = #lines,
    row = math.max(0, math.floor((vim.o.lines - #lines) / 2)), col = math.max(0, math.floor((vim.o.columns - width) / 2)),
  })
  vim.keymap.set("n", "q", function() pcall(vim.api.nvim_win_close, win, true) end, { buffer = buf, nowait = true })
  vim.keymap.set("n", "<Esc>", function() pcall(vim.api.nvim_win_close, win, true) end, { buffer = buf, nowait = true })
end

local did_setup = false
function M.setup(opts)
  M.config = vim.tbl_extend("force", M.config, opts or {})
  if did_setup then
    return
  end
  did_setup = true
  vim.diagnostic.config({
    signs = { text = { [sev.WARN] = "●", [sev.INFO] = "✎", [sev.HINT] = "✓" } },
    virtual_text = {
      severity = { min = sev.INFO },
      prefix = "",
      format = function(d)
        return (d.severity == sev.INFO and "✎ " or "● ") .. first_line(d.message, 100)
      end,
    },
    underline = false,
    severity_sort = true,
  }, ns)
  local group = vim.api.nvim_create_augroup("herdr_pr", { clear = true })
  local function decorate(ev)
    local buf = vim.api.nvim_buf_is_valid(ev.buf) and ev.buf or vim.api.nvim_get_current_buf()
    pcall(apply, buf)
    pcall(unified, buf)
  end
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufWinEnter", "BufWritePost" }, { group = group, callback = decorate })
  -- diffview puts files into its windows without firing the buffer events
  -- above; it announces them with its own User events instead.
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = { "DiffviewDiffBufRead", "DiffviewDiffBufWinEnter" },
    callback = function()
      decorate({ buf = vim.api.nvim_get_current_buf() })
    end,
  })
  for _, k in ipairs(KEYS) do
    local fn = type(k[2]) == "function" and k[2] or function() M[k[2]]() end
    vim.keymap.set(k[4] or "n", M.config.prefix .. k[1], fn, { desc = "PR: " .. k[3] })
  end
  vim.api.nvim_create_user_command("HerdrPR", function(a)
    local sub = a.fargs[1] or "open"
    if type(M[sub]) ~= "function" or sub:sub(1, 1) == "_" then
      return notify("unknown subcommand: " .. sub, vim.log.levels.ERROR)
    end
    M[sub]()
  end, {
    nargs = "?",
    complete = function()
      return { "open", "pick", "note", "send", "list", "refresh", "fix_thread", "fix_all", "goto_agent", "octo", "help" }
    end,
  })
end

--- Entry point used by the herdr action (see bin/action.lua).
function M.start()
  M.setup()
  S.agent = vim.env.HERDR_PR_AGENT ~= "" and vim.env.HERDR_PR_AGENT or nil
  -- let the user's config and lazy-loaded plugins settle first
  vim.schedule(function()
    if vim.env.HERDR_PR_MODE == "prs" then
      M.pick()
    else
      M.open({ agent = S.agent })
    end
  end)
end

return M
