#!/usr/bin/env bash
# Renders every template that reads 1Password with a stub `op` on PATH, once per machine class,
# and checks the vault of each read: keys and Identity come from the class's vault, tokens from
# the token vault, and an ephemeral machine makes no `op` call. home/.chezmoi.toml.tmpl is left
# out: it prompts.
# Run: bash tests/op-vaults.test.sh
set -uo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/op-vaults.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
: >"$tmp/empty.toml"
export OP_STUB_LOG="$tmp/log"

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

tokens='GitHub PAT|Gemini API Key|Context7 API Key'

# class, then the vault for keys and the vault for tokens; "-" means no op call at all.
# Tokens are API Credential items, read from their built-in `credential` field.
classes='personal Private Dev
work Employee Employee
ephemeral - -'

fails=0
while read -r class key_vault token_vault; do
  total=0
  opvault=$key_vault
  [ "$opvault" = - ] && opvault=""
  for wsl in false true; do
    data=$(jq -c --arg c "$class" --arg v "$opvault" --argjson wsl "$wsl" \
      '.personal = ($c == "personal") | .work = ($c == "work") | .ephemeral = ($c == "ephemeral")
       | .opVault = $v | .is_wsl = $wsl' "$repo/tests/fixtures/ci-data.json") || exit 1
    while IFS= read -r -d '' f; do
      name=${f#"$repo"/}
      [ "$name" = home/.chezmoi.toml.tmpl ] && continue
      : >"$OP_STUB_LOG"
      if ! PATH="$tmp/bin:$PATH" chezmoi --config "$tmp/empty.toml" --source "$repo" \
        execute-template --override-data "$data" <"$f" >/dev/null 2>"$tmp/err"; then
        echo "FAIL - $name ($class, is_wsl=$wsl): $(head -c 300 "$tmp/err" | tr '\n' ' ')"
        fails=$((fails + 1))
        continue
      fi
      if [ "$key_vault" = - ]; then
        if [ -s "$OP_STUB_LOG" ]; then
          echo "FAIL - $name ($class, is_wsl=$wsl): called op: $(tr '\n' ';' <"$OP_STUB_LOG")"
          fails=$((fails + 1))
        fi
        continue
      fi
      grep -q 'op://' "$OP_STUB_LOG" && total=$((total + 1))
      while IFS=/ read -r vault item field; do
        want=$key_vault
        is_token=false
        printf '%s\n' "$item" | grep -qxE "$tokens" && want=$token_vault is_token=true
        if [ "$vault" != "$want" ]; then
          echo "FAIL - $name ($class, is_wsl=$wsl): $item read from $vault, want $want"
          fails=$((fails + 1))
        fi
        if $is_token && [ "$field" != credential ]; then
          echo "FAIL - $name ($class, is_wsl=$wsl): $item field $field, want credential"
          fails=$((fails + 1))
        fi
      done < <(grep -oE "op://[^/]+/[^/]+/[^' ]+" "$OP_STUB_LOG" | sed 's#^op://##')
    done < <(grep -rlE --null '\{\{[^}]*\bonepassword[A-Za-z]*' "$repo/home" --include='*.tmpl')
  done
  # A template that stopped reading 1Password would pass the vault check, so count the readers.
  if [ "$key_vault" != - ] && [ "$total" -eq 0 ]; then
    echo "FAIL - $class: no template read 1Password"
    fails=$((fails + 1))
  fi
done <<<"$classes"

echo "op-vaults: failed $fails"
[ "$fails" -eq 0 ]
