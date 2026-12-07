#!/bin/sh
# Pane entrypoint: start the cockpit nvim in the worktree given by
# HERDR_PR_CWD. herdr starts this without a shell, so load the worktree's
# direnv environment ourselves when there is one; LSPs and test runners inside
# nvim then see the same toolchain the agent does.
cd "${HERDR_PR_CWD:-.}" || exit 1
entry="$HERDR_PLUGIN_ROOT/nvim/lua/herdr_pr.lua"
set -- nvim -c "lua dofile([[$entry]]).start()"
if command -v direnv >/dev/null 2>&1 && direnv exec . true >/dev/null 2>&1; then
    exec direnv exec . "$@"
fi
exec "$@"
