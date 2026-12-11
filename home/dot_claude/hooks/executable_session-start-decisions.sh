#!/usr/bin/env bash
# Shows a session the decisions list kept for its repo, and says that list wins over every other source.
# Args: the repo's main checkout, the decisions JSON (an array of {decision, order, removed?}), the live list's URL.
# Configured per repo in the private settings, so this script names no repo, path or host.
# gap: an @import in CLAUDE.md loads the whole file, so retired decisions (removed: true) would read as live.
set -uo pipefail

[ $# -eq 3 ] || exit 0
want=$(realpath -q -- "$1") || exit 0
list=$2
[ -s "$list" ] || exit 0

common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || exit 0
[ "$(realpath -q -- "$(dirname "$common")")" = "$want" ] || exit 0

node - "$list" "$3" <<'JS' || exit 0
const [list, url] = process.argv.slice(2);
const rows = JSON.parse(require('node:fs').readFileSync(list, 'utf8'))
  .filter(d => !d.removed && d.decision)
  .sort((a, b) => (a.order ?? 0) - (b.order ?? 0));
if (rows.length === 0) process.exit(0);
console.log(`This repo's decisions (live list: ${url}; it wins over this copy).`);
console.log('They win over memory notes, MISTAKES.md, ADRs, docs and code comments. Where another source disagrees, follow this list and name the clash to the user:');
for (const d of rows) console.log(`- ${d.decision.replace(/\s+/g, ' ')}`);
JS
exit 0
