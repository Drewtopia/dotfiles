#!/bin/bash
# Mac and Linux: dcg's config and packs moved into the mise dcg module
# (~/.config/mise/conf.d/dcg), which `mise dot apply` links into ~/.config/dcg.
# Delete the copies chezmoi wrote there before, so the links don't collide.
# Only regular files go; mise's symlinks and dcg's own state files stay.
# Not .chezmoiremove: Windows still writes these paths, and chezmoi skips a
# remove entry for an ignored target and refuses one that has a source file.
set -euo pipefail
dcg="$HOME/.config/dcg"
for f in config.toml packs/agent-temp.yaml packs/azure-writes.yaml packs/git-policy.yaml packs/homelab.yaml; do
    if [ -f "$dcg/$f" ] && [ ! -L "$dcg/$f" ]; then
        rm -- "$dcg/$f"
        echo "removed $dcg/$f (now linked by the mise dcg module)"
    fi
done
