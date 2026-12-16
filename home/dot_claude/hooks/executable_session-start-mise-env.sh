#!/usr/bin/env bash
# Gives every Bash command the cwd project's mise tools and [env], per https://mise.jdx.dev/agents.html.
# gap: agent shells never run `mise activate`; Claude Code sources $CLAUDE_ENV_FILE before each command.
set -uo pipefail

[ -n "${CLAUDE_ENV_FILE:-}" ] || exit 0
mise=$(command -v mise || echo "$HOME/.local/bin/mise")
[ -x "$mise" ] || exit 0
# Claude Code runs bash or zsh; it picks zsh from $SHELL or CLAUDE_CODE_SHELL, else falls back.
case "${CLAUDE_CODE_SHELL:-$SHELL}" in *zsh) sh=zsh ;; *) sh=bash ;; esac
echo "eval \"\$('$mise' hook-env -s $sh)\"" >>"$CLAUDE_ENV_FILE"
