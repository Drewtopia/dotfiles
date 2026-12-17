#!/usr/bin/env bash
# fnox's config imports work.toml exactly when one apply leaves that file in place: a missing
# import breaks every fnox command, and a left-out one hides the WORK_* names.
# Run: bash tests/fnox-work-import.test.sh
set -uo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/fnox-import.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
: >"$tmp/empty.toml"

fails=0
# case_is <name> <work> <import expected>: applies fnox's config once to the home $tmp/<name>.
case_is() {
  local home="$tmp/$1" data got=false
  data=$(jq -c --argjson work "$2" '.work = $work | .personal = ($work | not)' "$repo/tests/fixtures/ci-data.json") || exit 1
  mkdir -p "$home/.config/fnox"
  if ! HOME="$home" chezmoi --config "$tmp/empty.toml" --source "$repo" --destination "$home" \
    --persistent-state "$home/state.db" --cache "$home/cache" --override-data "$data" --no-tty --force \
    apply --exclude externals,scripts "$home/.config/fnox" 2>"$tmp/err"; then
    echo "FAIL - $1: apply failed: $(head -c 300 "$tmp/err")"
    fails=$((fails + 1))
    return
  fi
  grep -qF 'import = ["./work.toml"]' "$home/.config/fnox/config.toml" && got=true
  if [ "$got" != "$3" ]; then
    echo "FAIL - $1: import is $got, want $3"
    fails=$((fails + 1))
  elif [ "$got" = true ] && [ ! -e "$home/.config/fnox/work.toml" ]; then
    echo "FAIL - $1: imports a missing work.toml"
    fails=$((fails + 1))
  else
    echo "ok - $1"
  fi
}

hub_file() { mkdir -p "$tmp/$1/.hub/work/config/fnox" && : >"$tmp/$1/.hub/work/config/fnox/work.toml"; }

hub_file work-first-apply
case_is work-first-apply true true
case_is work-without-hub true false
mkdir -p "$tmp/work-file-before-link/.config/fnox" && : >"$tmp/work-file-before-link/.config/fnox/work.toml"
case_is work-file-before-link true true
hub_file personal
case_is personal false false

[ "$fails" -eq 0 ]
