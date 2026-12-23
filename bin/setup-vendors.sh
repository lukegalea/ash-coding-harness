#!/usr/bin/env bash
# Clone the vendored extension checkouts at their pinned SHAs —
# the "fresh machine" bootstrap from vendor/PINS.md as a script.
# vendor/* is gitignored standalone clones; a fresh checkout has none of
# them and no mix invocation can run until they exist.
#
# Idempotent: an existing clone (a .git dir) at the pin is left alone; one at
# another SHA is fetched and moved to the pin (a dirty clone is refused, never
# reset). A present but non-clone directory is removed and re-cloned.
# ash_ai is a hex dep: the fork's only commit shipped in
# hex 1.4.0. A leftover vendor/ash_ai clone is ignored.
# All four are https: machines that clone over a credential helper (Git for
# Windows / GCM, a token) have no ssh key for the private repo, and the
# https helper is the one that works on a fresh box.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT/vendor"

# The pin record (vendor/PINS.md) is the single source of truth: the script reads
# each repo's pinned SHA from its table row, so a pin moves in one place. The row
# is "| `repo` | `sha` | ... |", the sha is the fourth backtick-delimited field.
pin() {
  local repo="$1" row
  row="$(grep -m1 "^| \`${repo}\` |" "$ROOT/vendor/PINS.md")" || {
    echo "no pin row for $repo in vendor/PINS.md" >&2
    return 1
  }
  printf '%s' "$(printf '%s' "$row" | cut -d '`' -f4)"
}

add() {
  local repo="$1" url="$2" sha="$3"
  if [ -d "$repo/.git" ]; then
    if [ "$(git -C "$repo" rev-parse HEAD)" = "$sha" ]; then
      echo "vendor/$repo @ $sha (present)"
      return
    fi
    if [ -n "$(git -C "$repo" status --porcelain)" ]; then
      echo "vendor/$repo is dirty; refusing to move it to $sha" >&2
      return 1
    fi
    git -C "$repo" cat-file -e "$sha^{commit}" 2>/dev/null || git -C "$repo" fetch --quiet "$url" "$sha" || git -C "$repo" fetch --quiet "$url"
    git -C "$repo" checkout --quiet "$sha"
    echo "vendor/$repo moved to $sha"
    return
  fi
  rm -rf "$repo"
  git clone "$url" "$repo"
  git -C "$repo" checkout "$sha"
  echo "vendor/$repo @ $sha"
}

add ash_agent       "https://github.com/lukegalea/ash_agent.git"       "$(pin ash_agent)"
add ash_agent_tools "https://github.com/lukegalea/ash_agent_tools.git" "$(pin ash_agent_tools)"
add ash_judgments   "https://github.com/lukegalea/ash_judgments.git"   "$(pin ash_judgments)"
add ash_acceptance  "https://github.com/lukegalea/ash_acceptance.git"  "$(pin ash_acceptance)"
add ash_asker       "https://github.com/lukegalea/ash_asker.git"       "$(pin ash_asker)"

echo "vendors ready: $(ls -d */ | tr '\n' ' ')"
