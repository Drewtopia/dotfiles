#!/usr/bin/env bash
# Renders home/dot_codex/modify_private_config.toml against sample Codex configs and checks that it
# sets shell_environment_policy.set.FNOX_PROFILE = "agent" by adding or changing one line.
# Run: bash tests/codex-config.test.sh
set -uo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/codex-config.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
: >"$tmp/empty.toml"
grep -v 'chezmoi:modify-template' "$repo/home/dot_codex/modify_private_config.toml" >"$tmp/tpl" || exit 1

render() { # render <current file contents> → the new contents
  chezmoi --config "$tmp/empty.toml" execute-template --file "$tmp/tpl" \
    --override-data "$(jq -n --arg s "$1" '{chezmoi: {stdin: $s}}')" 2>&1
}

fails=0
check() { # check <name> <input> <expected output>; a second render must change nothing
  local got
  got=$(render "$2")
  if [ "$got" = "$3" ] && [ "$(render "$got")" = "$3" ]; then
    echo "ok   - $1"
  else
    echo "FAIL - $1: got"
    printf '%s\n' "$got"
    fails=$((fails + 1))
  fi
}

nl=$'\n'
set_table="[shell_environment_policy.set]${nl}FNOX_PROFILE = \"agent\""
check 'no file' '' "$set_table"
check 'no table: appended, comments kept' "# >>> marker${nl}model = \"x\"${nl}" \
  "# >>> marker${nl}model = \"x\"${nl}$set_table"
check 'no final newline: one added' "model = \"x\"" "model = \"x\"${nl}$set_table"
check 'table: key added under its header' "[shell_environment_policy.set]${nl}A = \"1\"${nl}[x]${nl}" \
  "$set_table${nl}A = \"1\"${nl}[x]"
check 'other value: replaced' "[shell_environment_policy.set]${nl}FNOX_PROFILE = \"dev\"${nl}" "$set_table"
check 'already set: unchanged' "$set_table${nl}" "$set_table"

if out=$(render "[shell_environment_policy]${nl}set = { A = \"1\" }${nl}") ||
  [[ "$out" != *"not a [table]"* ]]; then
  echo "FAIL - inline set table: want a render error, got: $out"
  fails=$((fails + 1))
else
  echo "ok   - inline set table: render error"
fi

echo "codex-config: failed $fails"
[ "$fails" -eq 0 ]
