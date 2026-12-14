#!/usr/bin/env bash
# Applies targets from this checkout to a scratch home, to see what `chezmoi apply` would do to a
# machine before the change lands. Data is tests/fixtures/ci-data.json, with --work switching it
# to a work machine. .chezmoi.os is still this machine's.
#
# chezmoi reads .chezmoi.homeDir from $HOME, not from -D, so both point at the scratch home.
# Seed it first (--home) to test against existing state, such as a real folder where the source
# wants a link, or a fake ~/.hub clone. gh's token is passed to chezmoi so gitHubLatestRelease
# does not hit GitHub's anonymous rate limit. A target chezmoi does not manage here (ignored for
# this data) fails apply with "not managed", which is itself the answer.
#
# Run: mise run test:apply -- [--work] [--home <dir>] <target>...
#      targets are relative to the home, such as .t3/service.env
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
work=false home=
while [ $# -gt 0 ]; do
  case "$1" in
    --work) work=true ;;
    --home) home=$2 && shift ;;
    -*) echo "unknown flag $1" >&2 && exit 2 ;;
    *) break ;;
  esac
  shift
done
[ $# -gt 0 ] || { sed -n 's/^# Run: //p' "$0" >&2 && exit 2; }

state=$(mktemp -d "${TMPDIR:-/tmp}/scratch-apply.XXXXXX")
[ -n "$home" ] || home="$state/home"
mkdir -p "$home"
home=$(cd "$home" && pwd)
jq --argjson work "$work" '.work = $work | .personal = ($work | not)' \
  "$repo/tests/fixtures/ci-data.json" >"$state/data.json"
# The source's config template is not used here, so silence chezmoi's warning that it changed.
printf '[warnings]\nconfigFileTemplateHasChanged = false\n' >"$state/config.toml"

if [ -z "${CHEZMOI_GITHUB_TOKEN-}" ] && command -v gh >/dev/null; then
  CHEZMOI_GITHUB_TOKEN=$(gh auth token 2>/dev/null) || true
  export CHEZMOI_GITHUB_TOKEN
fi

cz() {
  HOME=$home chezmoi --config "$state/config.toml" --source "$repo" --destination "$home" \
    --persistent-state "$state/state.db" --override-data-file "$state/data.json" --no-pager "$@"
}

# Like render-templates.test.sh, refuse a target that reads 1Password: the diff and the result
# would print the secret.
targets=()
for t in "$@"; do
  src=$(cz source-path "$home/$t" 2>/dev/null) || src=
  if [ -n "$src" ] && grep -rqE '\{\{[^}]*\bonepassword[A-Za-z]*' "$src"; then
    echo "refusing $t: its source reads 1Password" >&2 && exit 2
  fi
  # apply on a file target does not create its parent folders.
  mkdir -p "$(dirname "$home/$t")"
  targets+=("$home/$t")
done

echo "--- diff (home: $home)"
cz diff "${targets[@]}" || echo "(diff exited $?)"
echo "--- apply"
cz apply --force "${targets[@]}" || echo "(apply exited $?)"
echo "--- result"
for t in "${targets[@]}"; do
  if [ -L "$t" ]; then
    echo "${t#"$home"/} -> $(readlink "$t")"
  elif [ -d "$t" ]; then
    echo "${t#"$home"/}/ (folder: $(ls -A "$t" | tr '\n' ' '))"
  elif [ -f "$t" ]; then
    echo "${t#"$home"/}:" && sed 's/^/  /' "$t"
  else
    echo "${t#"$home"/}: absent"
  fi
done
