#!/usr/bin/env bash
# Renders every template that reads 1Password with a stub `op` on PATH, once per machine class,
# and checks which vault each read hits: personal reads `Private`, work reads `Employee`, and an
# ephemeral machine makes no `op` call. home/.chezmoi.toml.tmpl is left out: it prompts.
# Run: bash tests/op-vaults.test.sh
set -uo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/op-vaults.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
: >"$tmp/empty.toml"

mkdir "$tmp/bin"
cat >"$tmp/bin/op" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$OP_STUB_LOG"
case " $* " in
  *" --version "*) echo 2.42.0 ;;
  *" signin "*) echo stub-session ;;
  *" read "*) printf 'stub' ;;
  *) echo '[]' ;;
esac
EOF
chmod +x "$tmp/bin/op"

# class  personal work ephemeral opVault  expected vault ("" = no op calls)
classes='personal true false false Private Private
work false true false Employee Employee
ephemeral false false true "" ""'

fails=0
while read -r class personal work ephemeral vault want; do
  vault=${vault//\"/} want=${want//\"/}
  total=0
  for wsl in false true; do
    data=$(jq -c --argjson p "$personal" --argjson w "$work" --argjson e "$ephemeral" \
      --arg v "$vault" --argjson wsl "$wsl" \
      '.personal = $p | .work = $w | .ephemeral = $e | .opVault = $v | .is_wsl = $wsl' \
      "$repo/tests/fixtures/ci-data.json") || exit 1
    while IFS= read -r -d '' f; do
      name=${f#"$repo"/}
      [ "$name" = home/.chezmoi.toml.tmpl ] && continue
      export OP_STUB_LOG="$tmp/log"
      : >"$OP_STUB_LOG"
      if ! PATH="$tmp/bin:$PATH" chezmoi --config "$tmp/empty.toml" --source "$repo" \
        execute-template --override-data "$data" <"$f" >/dev/null 2>"$tmp/err"; then
        echo "FAIL - $name ($class, is_wsl=$wsl): $(head -c 300 "$tmp/err" | tr '\n' ' ')"
        fails=$((fails + 1))
        continue
      fi
      reads=$(grep -oE 'op://[^/]+' "$OP_STUB_LOG" | sed 's#op://##' | sort -u | tr '\n' ' ')
      [ -n "$reads" ] && total=$((total + 1))
      if [ -z "$want" ]; then
        if [ -s "$OP_STUB_LOG" ]; then
          echo "FAIL - $name ($class, is_wsl=$wsl): called op: $(tr '\n' ';' <"$OP_STUB_LOG")"
          fails=$((fails + 1))
        fi
      elif [ -n "$reads" ] && [ "$reads" != "$want " ]; then
        echo "FAIL - $name ($class, is_wsl=$wsl): read vaults ${reads}, want $want"
        fails=$((fails + 1))
      fi
    done < <(grep -rlE --null '\{\{[^}]*\bonepassword[A-Za-z]*' "$repo/home" --include='*.tmpl')
  done
  # A template that stopped reading 1Password would pass the vault check, so count the readers.
  if [ -n "$want" ] && [ "$total" -eq 0 ]; then
    echo "FAIL - $class: no template read 1Password"
    fails=$((fails + 1))
  fi
  echo "$class: $total renders read 1Password"
done <<<"$classes"

echo "op-vaults: failed $fails"
[ "$fails" -eq 0 ]
