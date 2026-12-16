#!/usr/bin/env bash
# Runs the rendered Claude settings merge over a sample settings file, as a plain machine and
# as WSL, and checks it prints settings JSON. Rendering alone misses a broken jq program.
# Run: bash tests/settings-merge.test.sh
set -uo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/settings-merge.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
: >"$tmp/empty.toml"
existing='{"enabledPlugins":{"example@example":true},"env":{"KEEP":"1"}}'

fails=0
for wsl in false true; do
  data=$(jq -c --argjson wsl "$wsl" '.is_wsl = $wsl' "$repo/tests/fixtures/ci-data.json") || exit 1
  if ! chezmoi --config "$tmp/empty.toml" --source "$repo" execute-template --override-data "$data" \
    <"$repo/home/.chezmoitemplates/claude-settings-merge" >"$tmp/merge.sh" 2>"$tmp/err"; then
    echo "FAIL - render (is_wsl=$wsl): $(head -c 300 "$tmp/err" | tr '\n' ' ')"
    fails=$((fails + 1))
    continue
  fi
  if ! printf '%s' "$existing" | bash "$tmp/merge.sh" >"$tmp/out.json" 2>"$tmp/err"; then
    echo "FAIL - run (is_wsl=$wsl): $(head -c 300 "$tmp/err" | tr '\n' ' ')"
    fails=$((fails + 1))
    continue
  fi
  if ! jq -e '.enabledPlugins["example@example"] == true and .env.KEEP == "1" and (.hooks | type) == "object"' \
    "$tmp/out.json" >/dev/null; then
    echo "FAIL - output (is_wsl=$wsl): not merged settings JSON"
    fails=$((fails + 1))
  fi
done

echo "settings-merge: failed $fails"
[ "$fails" -eq 0 ]
