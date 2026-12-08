#!/usr/bin/env bash
# Renders home/dot_config/openlogi/modify_private_config.toml against sample OpenLogi configs and
# checks that only the managed keys change, per OS, and that a second render changes nothing.
# Run: bash tests/openlogi-config.test.sh
set -uo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/openlogi-config.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
: >"$tmp/empty.toml"
grep -v 'chezmoi:modify-template' "$repo/home/dot_config/openlogi/modify_private_config.toml" >"$tmp/tpl" || exit 1

render() { # render <os> <current file contents> → the new contents
  chezmoi --config "$tmp/empty.toml" execute-template --file "$tmp/tpl" \
    --override-data "$(jq -n --arg os "$1" --arg s "$2" '{chezmoi: {os: $os, stdin: $s}}')" 2>&1
}
to_json() { python3 -I -c 'import json, sys, tomllib; print(json.dumps(tomllib.loads(sys.stdin.read()), sort_keys=True))'; }

fails=0
check() { # check <name> <command...>: passes when the command succeeds
  local name=$1
  shift
  if "$@"; then echo "ok   - $name"; else
    echo "FAIL - $name"
    fails=$((fails + 1))
  fi
}

live='schema_version = 11
selected_device = "serial:test"

[app_settings]
smooth_scroll = true
vertical_scroll_sensitivity = 30
update_prompt_seen = true
appearance = "dark"

[devices."serial:test"]
invert_scroll = false
dpi = 1600

[devices."serial:test".identity]
codename = "MX Master 4"
kind = "mouse"

[devices."serial:test".bindings]
Back = "Copy"

[devices."receiver:test:slot:1"]
scroll_resolution = "high"

[devices."receiver:test:slot:1".identity]
codename = "MX Master 4"

[devices."receiver:test:slot:2"]
invert_scroll = false

[devices."receiver:test:slot:2".identity]
codename = "MX Keys"
'
q() { jq -e "$2" <<<"$1" >/dev/null; } # q <json> <jq filter>: passes when the filter is true
same() { [ "$1" = "$2" ]; }

for os in darwin windows; do
  out=$(render "$os" "$live")
  if ! json=$(printf '%s' "$out" | to_json); then
    check "$os: renders valid TOML" false
    printf '%s\n' "$out"
    continue
  fi
  # OpenLogi omits invert_scroll when false, so Windows must remove it, not write false.
  invert=$([ "$os" = darwin ] && echo '.invert_scroll == true' || echo '(has("invert_scroll") | not)')
  check "$os: app settings set" q "$json" \
    '.app_settings | .smooth_scroll == false and .vertical_scroll_sensitivity == 14 and .momentum_scrolling.enabled == false and .update_channel == "beta"'
  check "$os: unmanaged app settings kept" q "$json" \
    '.app_settings | .update_prompt_seen == true and .appearance == "dark"'
  check "$os: scroll direction and resolution set on every MX Master 4" q "$json" \
    "[.devices[\"serial:test\"], .devices[\"receiver:test:slot:1\"]] | all($invert and .scroll_resolution == \"low\")"
  check "$os: gesture and thumb wheel bound, other buttons kept" q "$json" \
    '.devices["serial:test"].bindings | .GestureButton.Up == "MissionControl" and .GestureButton.Click == "AppExpose" and .ThumbwheelScrollUp == "NextDesktop" and .Back == "Copy"'
  check "$os: other devices and device state untouched" q "$json" \
    '(.devices["receiver:test:slot:2"] | .invert_scroll == false and (has("bindings") | not)) and .devices["serial:test"].dpi == 1600 and .selected_device == "serial:test"'
  check "$os: second render changes nothing" same "$(render "$os" "$out")" "$out"
done

check 'no file: schema_version and app settings only' q "$(render darwin '' | to_json)" \
  '.schema_version == 11 and .app_settings.launch_at_login == true and keys == ["app_settings", "schema_version"]'
check 'mouse not seen yet: no devices added' q "$(render windows $'schema_version = 11\n\n[app_settings]\nsmooth_scroll = true\n' | to_json)" \
  'has("devices") | not'
managed=$(render darwin "$live")$'\n# kept'
check 'already managed: output is the input byte for byte' same "$(render darwin "$managed")" "$managed"

echo "openlogi-config: failed $fails"
[ "$fails" -eq 0 ]
