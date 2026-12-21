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

add ash_agent       "https://github.com/lukegalea/ash_agent.git"       "4c079592c38c2f1d775424b4c457888f5e7e538c"
add ash_agent_tools "https://github.com/lukegalea/ash_agent_tools.git" "dd0797aafc1c3e3160050e8f0bd5ed2969b2ff5b"
add ash_judgments   "https://github.com/lukegalea/ash_judgments.git"   "a8db513d03b04f6354549fd391bea6725d7063e9"
add ash_acceptance  "https://github.com/lukegalea/ash_acceptance.git"  "abc4cf22015c5e3f3cdf62f737ece02ee53d4b41"

echo "vendors ready: $(ls -d */ | tr '\n' ' ')"
