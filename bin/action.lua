-- herdr action entrypoint, run as `nvim -l bin/action.lua <review|prs>`.
-- Splits a pane beside the focused one and starts the cockpit nvim in it.
local mode = arg[1] or "review"
local herdr = vim.env.HERDR_BIN_PATH or "herdr"

local function fail(msg)
  io.stderr:write("herdr-pr: " .. msg .. "\n")
  os.exit(1)
end

local function call(args)
  local r = vim.system(vim.list_extend({ herdr }, args), { text = true }):wait()
  if r.code ~= 0 then
    fail(table.concat(args, " ") .. ": " .. (r.stderr or "") .. (r.stdout or ""))
  end
  local ok, v = pcall(vim.json.decode, r.stdout)
  return ok and v or {}
end

local ok, ctx = pcall(vim.json.decode, vim.env.HERDR_PLUGIN_CONTEXT_JSON or "{}")
if not ok or type(ctx) ~= "table" then
  ctx = {}
end
local pane = ctx.focused_pane_id or vim.env.HERDR_PANE_ID
local cwd = ctx.focused_pane_cwd or ctx.workspace_cwd
if not pane or not cwd then
  fail("no focused pane in the invocation context")
end

-- The agent the notes go to: the focused pane if it hosts one, otherwise the
-- first agent working in the same directory. May stay empty; the cockpit asks
-- on first send.
local agent = ctx.focused_pane_agent and pane or nil
if not agent then
  for _, a in ipairs((call({ "agent", "list" }).result or {}).agents or {}) do
    if a.cwd == cwd then
      agent = a.pane_id
      break
    end
  end
end

-- Open the cockpit as a plugin pane rather than typing a command into a fresh
-- shell: keystrokes sent before the shell's prompt is up are lost.
local open = { "plugin", "pane", "open", "--plugin", vim.env.HERDR_PLUGIN_ID or "jlangston.pr", "--entrypoint", "cockpit",
  "--placement", "split", "--target-pane", pane, "--direction", "right",
  vim.env.HERDR_PR_NO_FOCUS == "1" and "--no-focus" or "--focus",
  "--env", "HERDR_PR_MODE=" .. mode, "--env", "HERDR_PR_CWD=" .. cwd }
if agent then
  vim.list_extend(open, { "--env", "HERDR_PR_AGENT=" .. agent })
end
call(open)
