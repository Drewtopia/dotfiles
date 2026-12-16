#!/usr/bin/env bash
# Renders every template that reads 1Password with a stub `op`, once per machine class, and
# checks the vault and field of each read.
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

# class, then the vault for keys and the vault for tokens; "-" means no op call at all, and a
# token vault of "-" means no template may render a token: fnox reads it on use instead.
classes='personal Private -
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
        if $is_token && [ "$want" = - ]; then
          echo "FAIL - $name ($class, is_wsl=$wsl): renders $item to disk, want it from fnox"
          fails=$((fails + 1))
          continue
        fi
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

# On darwin personal machines fnox's default op provider runs as the service account, so shells
# never wait on the 1Password app. Its token is read from the Keychain and kept out of shells and
# default-profile `fnox exec` children. The `agent` profile that Claude and Codex select passes it to
# `fnox exec` children only, so an agent's own `op` runs as the service account. Other machines keep
# op on the app and declare none of it.
service_account_want='{"op":{"type":"1password","vault":"Dev","token":{"secret":"OP_SERVICE_ACCOUNT_TOKEN"}},
  "keychain":{"type":"keychain","service":"fnox"},
  "secret":{"provider":"keychain","value":"OP_SERVICE_ACCOUNT_TOKEN","env":false}}'
for case in 'personal darwin yes' 'personal linux no' 'work darwin no' 'ephemeral darwin no'; do
  read -r class os want <<<"$case"
  data=$(jq -c --arg c "$class" --arg os "$os" \
    '.personal = ($c == "personal") | .work = ($c == "work") | .ephemeral = ($c == "ephemeral")
     | .opVault = (if $c == "work" then "Employee" else "Private" end) | .is_wsl = false | .chezmoi.os = $os' \
    "$repo/tests/fixtures/ci-data.json") || exit 1
  PATH="$tmp/bin:$PATH" chezmoi --config "$tmp/empty.toml" --source "$repo" execute-template \
    --override-data "$data" <"$repo/home/dot_config/fnox/config.toml.tmpl" >"$tmp/fnox.toml" || exit 1
  got=$(chezmoi --config "$tmp/empty.toml" execute-template "{{ include \"$tmp/fnox.toml\" | fromToml | toJson }}" |
    jq -cS 'if .providers.op.token or .providers.keychain or .secrets.OP_SERVICE_ACCOUNT_TOKEN or .profiles then {op: .providers.op, keychain: .providers.keychain,
      secret: .secrets.OP_SERVICE_ACCOUNT_TOKEN, profiles: .profiles} else null end')
  [ "$want" = yes ] && exp=$(jq -cS '. + {profiles: {agent: {secrets: {OP_SERVICE_ACCOUNT_TOKEN: (.secret + {env: "exec"})}}}}' \
    <<<"$service_account_want") || exp=null
  if [ "$got" != "$exp" ]; then
    echo "FAIL - fnox service account ($class, $os): got $got, want $exp"
    fails=$((fails + 1))
  fi
done

# Personal machines read the tokens through fnox, from Dev; other classes declare none.
for class in personal work ephemeral; do
  data=$(jq -c --arg c "$class" \
    '.personal = ($c == "personal") | .work = ($c == "work") | .ephemeral = ($c == "ephemeral")
     | .opVault = (if $c == "work" then "Employee" else "Private" end) | .is_wsl = false' \
    "$repo/tests/fixtures/ci-data.json") || exit 1
  PATH="$tmp/bin:$PATH" chezmoi --config "$tmp/empty.toml" --source "$repo" execute-template \
    --override-data "$data" <"$repo/home/dot_config/fnox/config.toml.tmpl" >"$tmp/fnox.toml" || exit 1
  got=$(chezmoi --config "$tmp/empty.toml" execute-template "{{ include \"$tmp/fnox.toml\" | fromToml | toJson }}" |
    jq -cS '[.providers.op.vault, (.secrets | if . then del(.OP_SERVICE_ACCOUNT_TOKEN) else . end)]')
  exp='[null,null]'
  case $class in
    personal) exp='["Dev",{"ATUIN_SYNC_ADDRESS":{"env":false,"if_missing":"ignore","value":"Atuin Sync Server/url"},"CONTEXT7_API_KEY":{"value":"Context7 API Key/credential"},"GEMINI_API_KEY":{"value":"Gemini API Key/credential"},"GITHUB_TOKEN":{"value":"GitHub PAT/credential"}}]' ;;
    work) exp='["Employee",null]' ;;
    ephemeral) exp='["Private",null]' ;;
  esac
  if [ "$got" != "$exp" ]; then
    echo "FAIL - fnox token secrets ($class): got $got, want $exp"
    fails=$((fails + 1))
  fi
done

# An everyday apply on darwin personal needs no 1Password app: with the key files present,
# create_ skips the private-key reads, the public keys come from ssh-keygen -y, and atuin's
# address comes from fnox (stubbed here). With the key files absent, the keys come from Private,
# and when fnox has no address the old Private Atuin item is read instead.
cat >"$tmp/bin/fnox" <<'EOF'
#!/usr/bin/env bash
[ -z "${FNOX_STUB_FAIL:-}" ] && [ "$*" = "get ATUIN_SYNC_ADDRESS" ] && echo https://atuin.example.test && exit 0
exit 1
EOF
chmod +x "$tmp/bin/fnox"
for keys in present absent no-fnox; do
  home="$tmp/home-$keys"
  mkdir -p "$home/.ssh"
  if [ "$keys" != absent ]; then
    for k in id_ed25519 id_rsa git_signing; do
      ssh-keygen -q -t ed25519 -N '' -C '' -f "$home/.ssh/$k" || exit 1
    done
  fi
  data=$(jq -c --arg h "$home" \
    '.personal = true | .work = false | .ephemeral = false | .opVault = "Private" | .is_wsl = false
     | .chezmoi.os = "darwin" | .osid = "darwin" | .chezmoi.homeDir = $h' "$repo/tests/fixtures/ci-data.json") || exit 1
  : >"$OP_STUB_LOG"
  fail_fnox=""
  [ "$keys" = no-fnox ] && fail_fnox=1
  if ! FNOX_STUB_FAIL=$fail_fnox PATH="$tmp/bin:$PATH" chezmoi --config "$tmp/empty.toml" --source "$repo" --destination "$home" \
    --override-data "$data" apply --dry-run --exclude scripts,externals \
    "$home/.ssh" "$home/.config/git/allowed_signers" "$home/.config/atuin" >/dev/null 2>"$tmp/err"; then
    echo "FAIL - apply ($keys keys): $(head -c 300 "$tmp/err" | tr '\n' ' ')"
    fails=$((fails + 1))
    continue
  fi
  reads=$(grep -oE "op://[^/]+/[^/]+" "$OP_STUB_LOG" | LC_ALL=C sort -u | tr '\n' ';')
  case $keys in
    present) want='' ;;
    absent) want='op://Private/Git Signing Key;op://Private/SSH Key;op://Private/SSH Key - RSA;' ;;
    no-fnox) want='op://Private/Atuin - Self-hosted;' ;;
  esac
  if [ "$reads" != "$want" ]; then
    echo "FAIL - apply with key files $keys: op read '$reads', want '$want'"
    fails=$((fails + 1))
  fi
done

echo "op-vaults: failed $fails"
[ "$fails" -eq 0 ]
