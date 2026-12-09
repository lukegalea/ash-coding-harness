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

add ash_agent       "https://github.com/lukegalea/ash_agent.git"       "30e9862128a13a4f7828a95c2dc60e98c3c14365"
add ash_agent_tools "https://github.com/lukegalea/ash_agent_tools.git" "c9af3474acedf8fcaf2baa7e63cd231362ecbc17"
add ash_judgments   "https://github.com/lukegalea/ash_judgments.git"   "f1b724054c0199aa0642934371b190617948545e"
add ash_acceptance  "https://github.com/lukegalea/ash_acceptance.git"  "ca4196ce6b1b8beafd2c81d5691d72b2bac5b4c4"

echo "vendors ready: $(ls -d */ | tr '\n' ' ')"
