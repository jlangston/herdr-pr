# herdr-pr — PR cockpit

A [herdr](https://herdr.dev) plugin that opens the pull request a Claude Code agent
is authoring or reviewing in Neovim, in a split beside the agent.

- **Diff tree**: diffview.nvim against the PR's merge-base. The right-hand side is the
  real file, so it is editable, LSP-aware and includes the agent's uncommitted work.
- **PR threads inline**: review threads from GitHub appear as diagnostics on the lines
  they belong to (`●` unresolved, `✓` resolved).
- **Notes to the agent**: comment on a line or selection; notes stay local until you
  send them, then go to the agent's prompt as one message.
- **Threads to the agent**: hand one thread, or every unresolved one, to the agent.
- **Live loop**: when the agent stops working the diff and threads reload.
- **Picker**: every open PR in the repos your agents work in, marked authoring or
  reviewing, with the agent attached to each.

The cockpit never writes to GitHub. `<leader>ho` opens the PR in octo.nvim for
replies, approvals and anything else that does.

## Requirements

herdr ≥ 0.9.3, Neovim ≥ 0.11 with diffview.nvim (octo.nvim optional), `git`, and
`gh` logged in. `direnv` is used when the worktree has an allowed `.envrc`.

## Install

```bash
herdr plugin link ~/dev/herdr-pr
```

```toml
# ~/.config/herdr/config.toml
[[keys.command]]
key = "prefix+v"
type = "plugin_action"
command = "jlangston.pr.review"

[[keys.command]]
key = "prefix+shift+v"
type = "plugin_action"
command = "jlangston.pr.prs"
```

## Keys (inside the cockpit)

The prefix is `<leader>h`; set `vim.g.herdr_pr_prefix` to change it. Set
`vim.g.herdr_pr_unified = true` to start in the unified diff.

| Key | Action |
| --- | --- |
| `c` | Note to the agent on this line or selection |
| `s` | Send all pending notes |
| `x` | Delete the note under the cursor |
| `f` / `F` | Ask the agent to address this thread / every unresolved thread |
| `t` | Unresolved threads and pending notes in the quickfix list |
| `n` / `N` | Next / previous thread or note |
| `a` | Jump to the agent's pane |
| `u` | Switch between unified and side-by-side diff |
| `r` | Reload the diff and threads |
| `o` | Open the PR in Octo |
| `p` / `P` | Pick another PR / pick from every open PR |
| `?` | Help |

## How a PR is linked to an agent

An agent is attached to a PR when its working directory is on the PR's head branch,
or its pane title mentions the PR number (`#123`, `PR 123`). A PR is *authoring*
when you opened it and *reviewing* when your review was requested or an agent is
attached to someone else's PR. A PR whose branch has no local worktree opens in Octo
instead of the diff tree.

## Tests

```bash
nvim -l tests/spec.lua
```
