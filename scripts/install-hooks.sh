#!/usr/bin/env bash
# Points this clone's hooks at scripts/hooks (the pre-push leak gate). Run once per clone.
# The term list the gate needs lives outside the repository: see the header of scripts/leak-gate.sh.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
chmod +x scripts/hooks/pre-push scripts/leak-gate.sh
git config core.hooksPath scripts/hooks
echo "hooks installed: core.hooksPath = scripts/hooks"
