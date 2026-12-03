#!/usr/bin/env bash
# PROTOTYPE, throwaway. Belongs to no repo and changes none: it works on a fresh clone of
# dotfiles inside this folder.
#
# Question: dotfiles now has a `check` task. If we add the shell-script improvements on top
# (lint every script, one bash on both machines, tests found by file name, bats), what do they
# really catch on this machine?
#
# Run: bash PROTOTYPE-run.sh            optional: BASH5=/path/to/a/bash-5 to compare against
set -u
export PATH="$HOME/.mise/shims:$HOME/.local/bin:$PATH"
proto=${PROTO_DIR:-$HOME/dev/prototypes/shell-checks}
mkdir -p "$proto"
work=$(mktemp -d "$proto/run.XXXXXX")
repo=$work/dotfiles
pin=8b3130db

say() { printf '\n=== %s\n' "$*"; }
result() { printf 'RESULT: %s\n' "$*"; }

say "Machine"
uname -sm
echo "bash on PATH: $(command -v bash) $(bash -c 'echo $BASH_VERSION')"
[ -n "${BASH5:-}" ] && echo "bash to compare: $BASH5 $("$BASH5" -c 'echo $BASH_VERSION')"
echo "mise $(mise --version 2>/dev/null | head -1)"

git clone -q https://github.com/Drewtopia/dotfiles "$repo" && git -C "$repo" checkout -q "$pin" || {
	echo "clone failed"
	exit 1
}
cd "$repo" || exit 1
mise trust -q . 2>/dev/null
mise install -q >/dev/null 2>&1
mise x aqua:bats-core/bats-core@latest -- bats --version >/dev/null 2>&1

# Run the repo's check task to the end, even after a failure. Prints exit code, seconds, and
# which tasks failed.
run_check() {
	local label=$1 out=$work/check.out start=$SECONDS rc failed
	mise run --continue-on-error check >"$out" 2>&1
	rc=$?
	failed=$(grep -oE '^\[[^]]+\] (exited with status|ERROR)' "$out" | sed -E 's/^\[([^]]+)\].*/\1/' | sort -u | tr '\n' ' ')
	result "$label: mise run check exit=$rc in $((SECONDS - start))s; failed tasks: ${failed:-none}"
}

# A folder whose only entry is `bash`, to put one particular bash first on PATH.
bash_dir() {
	local d
	d=$(mktemp -d "$work/bash.XXXXXX")
	ln -s "$1" "$d/bash"
	echo "$d"
}
bashes=("$(command -v bash)")
[ -n "${BASH5:-}" ] && bashes+=("$BASH5")

# Every tracked shell script: *.sh, *.bash, and files with no such ending that start with a
# bash or sh `#!` line. `plain` leaves out chezmoi templates, which a linter cannot read.
cat >"$work/shell-files.sh" <<'EOF'
#!/usr/bin/env bash
{
  git ls-files '*.sh' '*.bash' '*.sh.tmpl'
  git ls-files -z | xargs -0 awk '{ if (FNR == 1 && /^#!.*(\/|env )(ba)?sh( |$)/) print FILENAME; nextfile }'
} | sort -u | while read -r f; do
  if [ "${1:-}" = plain ]; then
    case "$f" in *.tmpl) continue ;; esac
    grep -q '{{' "$f" && continue
  fi
  echo "$f"
done
EOF
cp "$work/shell-files.sh" proto-shell-files.sh
all=$(bash proto-shell-files.sh | grep -c .)
n=$(bash proto-shell-files.sh plain | grep -c .)

# ---------------------------------------------------------------------------------------------
say "1. The check task as it is today"
run_check "as merged"

# ---------------------------------------------------------------------------------------------
say "2. Lint and format every shell script"
echo "shell scripts: $all, of which $((all - n)) are chezmoi templates a linter cannot read as they are; $n plain"
bash proto-shell-files.sh plain | tr '\n' '\0' | xargs -0 shellcheck --severity=warning --format=gcc >"$work/sc.out" 2>&1
result "shellcheck on the $n plain ones: $(grep -c . "$work/sc.out") findings in $(cut -d: -f1 "$work/sc.out" | sort -u | grep -c .) files"
head -6 "$work/sc.out" | cut -c1-170 | sed 's/^/    | /'
result "shfmt would reformat $(bash proto-shell-files.sh plain | tr '\n' '\0' | xargs -0 shfmt -l 2>/dev/null | grep -c .) of $n"
nostrict=$(bash proto-shell-files.sh plain | while read -r f; do head -15 "$f" | grep -qE '^\s*set -[a-z]*[eu]' || echo "$f"; done)
result "no 'set -e' or 'set -u' near the top: $(printf '%s\n' "$nostrict" | grep -c .) of $n"
printf '%s\n' "$nostrict" | head -8 | sed 's/^/    | /'

cat >>mise.toml <<'EOF'

# PROTOTYPE additions
[tasks."lint:shellcheck"]
run = 'bash proto-shell-files.sh plain | xargs shellcheck --severity=warning'

[tasks."lint:shfmt"]
run = 'bash proto-shell-files.sh plain | xargs shfmt -l | { ! grep . ; }'
EOF
run_check "with shellcheck and shfmt added to the list"
# Format once, as a one-off commit would, so the later plants are the only thing failing.
bash proto-shell-files.sh plain | tr '\n' '\0' | xargs -0 shfmt -w 2>/dev/null
echo "after formatting once: $(git diff --stat | tail -1)"
run_check "after formatting every plain script once"

# ---------------------------------------------------------------------------------------------
say "3. The same shell tests under each bash"
for b in "${bashes[@]}"; do
	d=$(bash_dir "$b")
	v=$("$b" -c 'echo $BASH_VERSION')
	for t in tests/*.test.sh; do
		start=$SECONDS
		if PATH="$d:$PATH" "$b" "$t" >"$work/t.out" 2>&1; then r=pass; else r="FAIL: $(grep -m1 -iE 'fail|error' "$work/t.out" | cut -c1-110)"; fi
		echo "bash $v  ${t#tests/}  $r  ($((SECONDS - start))s)"
	done
done

# ---------------------------------------------------------------------------------------------
say "4a. Plant: newer bash syntax in a script a test runs"
f=home/.chezmoitemplates/claude-settings-merge
cp "$f" "$work/merge.orig"
awk '!done && /^set -euo pipefail$/ { print; print "proto_x=AB; proto_y=\"${proto_x,,}\"; declare -A proto_map; : \"$proto_y\""; done=1; next } { print }' "$work/merge.orig" >"$f"
echo "planted lines: $(grep -c 'proto_map' "$f")"
for b in "${bashes[@]}"; do
	d=$(bash_dir "$b")
	v=$("$b" -c 'echo $BASH_VERSION')
	if PATH="$d:$PATH" "$b" tests/settings-merge.test.sh >"$work/t.out" 2>&1; then r="passes, so the plant is NOT caught"; else r="CAUGHT: $(grep -m1 FAIL "$work/t.out" | sed -E 's|/[^ ]*/merge.sh|merge.sh|' | cut -c1-120)"; fi
	result "bash $v: settings-merge test $r"
done
run_check "with the newer syntax planted (bash on PATH)"

say "5. The same test written for bats, with the plant still in, then clean"
cat >tests/settings-merge.bats <<'EOF'
#!/usr/bin/env bats
# PROTOTYPE: tests/settings-merge.test.sh rewritten for bats.

setup() {
  repo=$(cd "$BATS_TEST_DIRNAME/.." && pwd)
  : >"$BATS_TEST_TMPDIR/empty.toml"
}

# Render the merge script for one kind of machine, run it over a sample settings file.
merge_as() {
  local data out=$BATS_TEST_TMPDIR
  data=$(jq -c --argjson wsl "$1" '.is_wsl = $wsl' "$repo/tests/fixtures/ci-data.json")
  chezmoi --config "$out/empty.toml" --source "$repo" execute-template --override-data "$data" \
    <"$repo/home/.chezmoitemplates/claude-settings-merge" >"$out/merge.sh"
  printf '%s' '{"enabledPlugins":{"example@example":true},"env":{"KEEP":"1"}}' | bash "$out/merge.sh" >"$out/out.json"
  jq -e '.enabledPlugins["example@example"] == true and .env.KEEP == "1" and (.hooks | type) == "object"' "$out/out.json"
}

@test "settings merge keeps live settings on a plain machine" { merge_as false; }
@test "settings merge keeps live settings on WSL" { merge_as true; }
EOF
echo "lines of code: original $(grep -cvE '^\s*(#|$)' tests/settings-merge.test.sh), bats $(grep -cvE '^\s*(#|$)' tests/settings-merge.bats)"
echo "--- original test, plant in:"
bash tests/settings-merge.test.sh 2>&1 | sed -E 's|/[^ ]*/merge.sh|merge.sh|' | cut -c1-150 | sed 's/^/    | /'
echo "--- bats version, plant in:"
mise x aqua:bats-core/bats-core@latest -- bats tests/settings-merge.bats 2>&1 | sed -E 's|/[^ ]*/merge.sh|merge.sh|' | cut -c1-150 | head -12 | sed 's/^/    | /'
cp "$work/merge.orig" "$f"
echo "--- bats version, clean:"
mise x aqua:bats-core/bats-core@latest -- bats tests/settings-merge.bats 2>&1 | cut -c1-150 | sed 's/^/    | /'

# ---------------------------------------------------------------------------------------------
say "4b. Plant: a mistake a linter flags, in a script no test runs"
f=home/dot_local/bin/executable_wt-attic
cp "$f" "$work/attic.orig"
printf '\nproto_mistake() {\n  local where=$(pwd)\n  echo "$where"\n}\n' >>"$f"
run_check "with the lint mistake planted"
echo "    the linter names the planted line: $(grep -q 'SC2155' "$work/check.out" && echo yes || echo no)"
grep -E 'SC2155' "$work/check.out" | head -1 | cut -c1-150 | sed 's/^/    | /'
cp "$work/attic.orig" "$f"

# ---------------------------------------------------------------------------------------------
say "4c. Plant: a new failing shell test that nobody adds to the list"
printf '#!/usr/bin/env bash\necho "FAIL - proto-new: this test always fails"\nexit 1\n' >tests/proto-new.test.sh
run_check "hand-listed tasks, new test not listed"
echo "    the new test ran: $(grep -q 'proto-new' "$work/check.out" && echo yes || echo no)"
cat >>mise.toml <<'EOF'

[tasks."test:shell"]
run = 'rc=0; for t in tests/*.test.sh; do bash "$t" || rc=1; done; exit $rc'
EOF
run_check "tests found by file name"
echo "    the new test ran: $(grep -q 'proto-new' "$work/check.out" && echo yes || echo no)"

say "Done. Work folder: $work"
