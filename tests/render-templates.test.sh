#!/usr/bin/env bash
# Every template under home/ renders with no chezmoi config and the data in fixtures/ci-data.json,
# once as a Mac or Linux machine and once as WSL. Templates that read 1Password are skipped: CI
# has no vault, and the config template (home/.chezmoi.toml.tmpl) is one of them.
# A template whose output starts with a bash or sh `#!` line is a script, and shellcheck reads
# what it rendered to; the line numbers it reports are the rendered ones. Output with no `#!`
# line is not linted: an rc file such as dot_bashrc, or a script that renders empty for this data.
# Run: bash tests/render-templates.test.sh
set -uo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/render.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
: >"$tmp/empty.toml"

# lint_rendered <template>: shellcheck over $tmp/out when it is a script. Non-zero on a finding.
lint_rendered() {
  case "$1" in
    # zsh sources these, whatever their `#!` line says, and shellcheck cannot read zsh.
    "$repo"/home/dot_config/shell/* | "$repo"/home/dot_config/shell-loader.sh.tmpl) return 0 ;;
  esac
  head -1 "$tmp/out" | grep -qE '^#!.*(/|env )(ba)?sh( |$)' || return 0
  linted=$((linted + 1))
  # SC2043 (a loop that runs once) is off for setup-kanata's one-item list, kept as a list on
  # purpose. A directive in that run_onchange script would run it again on every Mac.
  shellcheck --severity=warning --exclude=SC2043 --format=gcc "$tmp/out" >"$tmp/lint" 2>&1
}

fails=0 rendered=0 skipped=0 linted=0
for wsl in false true; do
  data=$(jq -c --argjson wsl "$wsl" '.is_wsl = $wsl' "$repo/tests/fixtures/ci-data.json") || exit 1
  while IFS= read -r -d '' f; do
    if grep -qE '\{\{[^}]*\bonepassword[A-Za-z]*' "$f"; then
      skipped=$((skipped + 1))
      continue
    fi
    if chezmoi --config "$tmp/empty.toml" --source "$repo" execute-template --override-data "$data" \
      <"$f" >"$tmp/out" 2>"$tmp/err"; then
      rendered=$((rendered + 1))
      if ! lint_rendered "$f"; then
        sed "s|^$tmp/out|FAIL - ${f#"$repo"/} (is_wsl=$wsl), rendered|" "$tmp/lint"
        fails=$((fails + 1))
      fi
    else
      echo "FAIL - ${f#"$repo"/} (is_wsl=$wsl): $(head -c 300 "$tmp/err" | tr '\n' ' ')"
      fails=$((fails + 1))
    fi
  done < <(find "$repo/home" -type f -name '*.tmpl' -print0)
done

echo "rendered $rendered, skipped $skipped (1Password), linted $linted, failed $fails"
[ "$fails" -eq 0 ]
