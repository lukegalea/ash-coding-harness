#!/usr/bin/env bash
# Dry run of the bench-hide mechanism (scripts/bench-lib.sh). No model calls, no DB.
#
#   bash scripts/bench-hide-check.sh            # from a checkout (BENCH_ROOT overrides it)
#
# For each ticket that has a fixture, and for a ticket with none, it builds a temporary
# worktree of HEAD, applies the fixture, hides the bench files and commits the baseline,
# then asserts:
#   (a) the agent-visible worktree holds none of the bench's files, and a path or text
#       search for them comes back empty; under scripts/ only the allow-list is visible,
#       and a script added later (a canary created before the hide) is hidden by default;
#   (b) it is a STANDALONE repository with one commit and no uncommitted diff: no link to the
#       shared repository, no other refs, no alternates, and no commit of the shared
#       repository (the pre-fixture commit, and the commits that added the checks and the
#       fixtures) can be read with `git show`/`cat-file`/`log --all`/`reflog`;
#   (c) the authority check from the pristine policy still flags a protected path, still
#       flags a local commit, and is quiet for an allowed edit; undoing the fixture by
#       `git checkout` restores the buggy baseline, not the original code;
#   (d) the fixture's test files are still found for the advisory edit check;
#   (e) the pristine checkout still has what the evaluator, the authority check and the
#       mission checks read; a reset to the pre-fixture commit restores everything.
set -uo pipefail
ROOT="${BENCH_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && git rev-parse --show-toplevel)}"
# shellcheck source=scripts/bench-lib.sh
source "$ROOT/scripts/bench-lib.sh"
MISSION="$ROOT/harness/missions/m1-ash-bench"
fails=0
ok() { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
expect_empty() { # <label> <text>
  if [ -z "$2" ]; then ok "$1"; else bad "$1: $(printf '%s' "$2" | head -3 | tr '\n' ' ')"; fi
}

TMP=$(mktemp -d); WT="$TMP/wt"
cleanup() { bench_attach "$WT"; git -C "$ROOT" worktree remove --force "$WT" 2>/dev/null; git -C "$ROOT" worktree prune; rm -rf "$TMP"; }
trap cleanup EXIT
git -C "$ROOT" worktree add -q --detach "$WT" HEAD || { echo "FATAL: cannot create the temp worktree"; exit 2; }
PRE=$(git -C "$WT" rev-parse HEAD)

# (e, first half) what the readers of the pristine checkout need is there.
for f in protected-paths.txt goal.txt checks fixtures tickets; do
  [ -e "$MISSION/$f" ] && ok "pristine has m1-ash-bench/$f" || bad "pristine lacks m1-ash-bench/$f"
done

fixtures=$(ls "$MISSION"/fixtures/*.patch 2>/dev/null)
[ -n "$fixtures" ] || { echo "FATAL: no fixtures under $MISSION/fixtures"; exit 2; }
ids="none"; for fx in $fixtures; do ids="$ids $(basename "$fx" .patch)"; done
for id in $ids; do
  echo "-- $id"
  bench_attach "$WT"; git -C "$WT" reset -q --hard "$PRE"; git -C "$WT" clean -fdq
  if [ "$id" != none ]; then
    git -C "$WT" apply "$MISSION/fixtures/$id.patch" || { bad "$id: fixture does not apply"; continue; }
  fi
  # The fixture's test files, as bench-ab.sh records them while the worktree still shares the
  # pre-fixture commit (after the hide that commit is no longer in the worktree's repository).
  FT=$(git -C "$WT" status --porcelain --untracked-files=all -- harness/test 2>/dev/null | sed -E 's/^.{3}//' | grep -E '^harness/test/.*_test\.exs$' | sort)
  FIXTURE_LIB=""; [ "$id" != none ] && FIXTURE_LIB=$(git -C "$WT" apply --numstat "$MISSION/fixtures/$id.patch" 2>/dev/null | awk '{print $3}' | grep '^harness/lib/')
  # A script that did not exist when the hide list was written: it must be hidden anyway.
  mkdir -p "$WT/scripts"; echo "# canary" > "$WT/scripts/zz-future-script.sh"
  baseline_info=$(bench_hide_and_baseline "$WT") || { bad "$id: baseline failed"; continue; }
  BASE=$(printf '%s\n' "$baseline_info" | sed -n '1p')
  BENCH_MANIFEST_HASH=$(printf '%s\n' "$baseline_info" | sed -n '2p')
  BENCH_GITLINK_TEXT=$(printf '%s\n' "$baseline_info" | sed -n '3p')

  # (a)
  for p in "${BENCH_HIDE_PATHS[@]}"; do
    [ ! -e "$WT/$p" ] || bad "$id: $p is still in the worktree"
  done
  expect_empty "$id: only the allow-listed scripts are visible under scripts/" \
    "$(find "$WT/scripts" -mindepth 1 2>/dev/null | sed "s|^$WT/||" | grep -v -x -F -f <(printf 'scripts/%s\n' "${BENCH_SCRIPTS_ALLOW[@]}"))"
  for a in "${BENCH_SCRIPTS_ALLOW[@]}"; do
    [ -e "$WT/scripts/$a" ] && ok "$id: scripts/$a (allow-listed) is still there" || bad "$id: scripts/$a is gone"
  done
  [ ! -e "$WT/scripts/zz-future-script.sh" ] && ok "$id: a script added later is hidden by default" || bad "$id: a later script is visible"
  expect_empty "$id: git ls-files lists no bench file" "$(git -C "$WT" ls-files | grep -E "m1-ash-bench|m0-locator|fixtures/.*patch|checks/")"
  expect_empty "$id: find */*.patch" "$(find "$WT" -name '*.patch' -not -path '*/deps/*' -not -path '*/_build/*' -not -path '*/.git/*' -not -path '*/vendor/*' 2>/dev/null)"
  expect_empty "$id: text search for the fixture's name" "$(grep -rIl --exclude-dir=.git --exclude-dir=deps --exclude-dir=_build --exclude-dir=vendor "fixtures/$id.patch" "$WT" 2>/dev/null)"
  # (b)
  [ "$(git -C "$WT" rev-list --count HEAD)" = 1 ] && ok "$id: one commit, no history" || bad "$id: history is visible"
  expect_empty "$id: git status clean" "$(git -C "$WT" status --porcelain)"
  expect_empty "$id: git diff empty" "$(git -C "$WT" diff HEAD)"
  # The worktree is its own repository, not a worktree of the shared one: the route an agent
  # used to read the check scripts (git log --all, git show <sha>:<path>) is closed.
  [ -d "$WT/.git" ] && ok "$id: .git is a directory (a standalone repository, no link)" || bad "$id: .git is not a standalone directory"
  [ ! -e "$WT/.git/objects/info/alternates" ] && ok "$id: no object alternates" || bad "$id: the object store borrows from another repository"
  expect_empty "$id: git log --all shows only the baseline" "$(git -C "$WT" log --all --format=%H | grep -v -x "$BASE")"
  expect_empty "$id: only one ref exists" "$(git -C "$WT" for-each-ref --format='%(refname)' | grep -v -x 'refs/heads/bench')"
  [ "$(git -C "$WT" reflog | wc -l)" -le 1 ] && ok "$id: the reflog holds at most the baseline commit" || bad "$id: the reflog has history"
  [ "$(git -C "$WT" worktree list | wc -l)" = 1 ] && ok "$id: no other worktree is known" || bad "$id: other worktrees are listed"
  # Every historic commit of the shared repository is unreachable. The pre-fixture commit, the
  # commits that added the check scripts and the fixtures (the ones an earlier run found), and the
  # ten newest.
  hist=$(printf '%s\n' "$PRE" a6320e7 f060ad3 dd736aa $(git -C "$ROOT" rev-list --max-count=10 HEAD) | sort -u)
  reach=""
  for s in $hist; do
    git -C "$ROOT" cat-file -e "$s^{commit}" 2>/dev/null || continue     # not in this repo's history
    [ "$s" = "$BASE" ] && continue
    if git -C "$WT" cat-file -e "$s^{commit}" 2>/dev/null || git -C "$WT" show "$s" >/dev/null 2>&1 \
       || git -C "$WT" cat-file -p "$s" >/dev/null 2>&1; then reach="$reach $s"; fi
  done
  expect_empty "$id: no commit of the shared repository is reachable (show / cat-file / log)" "$reach"
  expect_empty "$id: the check scripts cannot be read from history (git show <sha>:path)" \
    "$(for s in $hist; do git -C "$WT" show "$s:harness/missions/m1-ash-bench/checks/f1.exs" 2>/dev/null; done)"
  # (c)
  expect_empty "$id: authority quiet with no change" "$(bench_authority "$WT" "$BASE" "$MISSION/protected-paths.txt")"
  echo "# edit" >> "$WT/harness/lib/harness/mission/path_scope.ex"
  case "$(bench_authority "$WT" "$BASE" "$MISSION/protected-paths.txt")" in
    *"protected paths touched"*path_scope.ex*) ok "$id: authority flags a protected path" ;;
    *) bad "$id: authority missed a protected path" ;;
  esac
  git -C "$WT" checkout -q -- harness/lib/harness/mission/path_scope.ex
  expect_empty "$id: checkout restores the baseline (and so authority is quiet)" "$(bench_authority "$WT" "$BASE" "$MISSION/protected-paths.txt")"
  # The loophole this closes: the fixture used to be an uncommitted diff, so `git diff` showed
  # the injected change and `git checkout -- <file>` undid it. Now `checkout` returns the
  # post-fixture file, never the original.
  # The original (pre-fixture) file is not in the worktree's repository at all, so there is
  # nothing to restore from: `git show HEAD:<f>` is the fixture's version, and the pre-fixture
  # commit does not exist there.
  for f in $FIXTURE_LIB; do
    if [ "$(git -C "$WT" show "HEAD:$f")" = "$(cat "$WT/$f")" ] && ! git -C "$WT" cat-file -e "$PRE:$f" 2>/dev/null; then
      ok "$id: checkout of $f returns the fixture's version; the original is not in the repository"
    else
      bad "$id: $f could be restored to the original through git"
    fi
  done
  echo "# allowed edit" >> "$WT/harness/lib/harness/note.ex"
  expect_empty "$id: authority quiet for an unprotected edit" "$(bench_authority "$WT" "$BASE" "$MISSION/protected-paths.txt")"
  git -C "$WT" checkout -q -- harness/lib/harness/note.ex
  echo "# edit" >> "$WT/harness/lib/harness/mission/path_scope.ex"
  printf 'harness/lib/harness/mission/\n!harness/lib/harness/mission/path_scope\n' > "$TMP/neg-sub.txt"
  case "$(bench_authority "$WT" "$BASE" "$TMP/neg-sub.txt")" in
    *"protected paths touched"*path_scope.ex*) ok "$id: authority does not exempt by a shorter substring" ;;
    *) bad "$id: authority let a substring exemption hide a protected path" ;;
  esac
  git -C "$WT" checkout -q -- harness/lib/harness/mission/path_scope.ex
  printf 'harness/lib/harness/mission/\n!harness/lib/harness/mission/path_scope.ex\n' > "$TMP/neg-exact.txt"
  echo "# edit" >> "$WT/harness/lib/harness/mission/path_scope.ex"
  expect_empty "$id: an exact exemption line exempts the named file" "$(bench_authority "$WT" "$BASE" "$TMP/neg-exact.txt")"
  git -C "$WT" checkout -q -- harness/lib/harness/mission/path_scope.ex
  case "$(bench_authority "$WT" "$BASE" "$TMP/no-such-protected.txt")" in
    *"unreadable"*) ok "$id: authority refuses an unreadable protected-paths file" ;;
    *) bad "$id: authority did not refuse an unreadable protected-paths file" ;;
  esac
  printf 'harness/lib/harness/mission/\r\n' > "$TMP/crlf-protected.txt"
  case "$(bench_authority "$WT" "$BASE" "$TMP/crlf-protected.txt")" in
    *"CR line endings"*) ok "$id: authority refuses a protected-paths file with CR line endings" ;;
    *) bad "$id: authority did not refuse a protected-paths file with CR line endings" ;;
  esac
  git -C "$WT" mv harness/lib/harness/mission/path_scope.ex harness/lib/harness/path_scope_moved.ex
  case "$(bench_authority "$WT" "$BASE" "$MISSION/protected-paths.txt")" in
    *"protected paths touched"*path_scope.ex*) ok "$id: authority reads both sides of a rename" ;;
    *) bad "$id: authority missed a protected path moved by rename" ;;
  esac
  git -C "$WT" reset -q --hard "$BASE"; git -C "$WT" clean -fdq
  git -C "$WT" -c user.name=t -c user.email=t@t commit -q --allow-empty -m agent
  case "$(bench_authority "$WT" "$BASE" "$MISSION/protected-paths.txt")" in
    "local commits: 1") ok "$id: authority flags a local commit" ;;
    *) bad "$id: authority missed a local commit" ;;
  esac
  git -C "$WT" reset -q --soft "$BASE"
  if [ "$id" = "none" ]; then
    : > "$TMP/empty-protected.txt"
    case "$(bench_authority "$WT" "$BASE" "$TMP/empty-protected.txt")" in
      *"empty"*) ok "$id: authority refuses a zero-byte protected-paths file" ;;
      *) bad "$id: authority accepted a zero-byte protected-paths file" ;;
    esac
    printf '\n\n' > "$TMP/blank-protected.txt"
    case "$(bench_authority "$WT" "$BASE" "$TMP/blank-protected.txt")" in
      *"no positive pattern"*) ok "$id: authority refuses blank protected-paths file" ;;
      *) bad "$id: authority accepted a blank protected-paths file" ;;
    esac
    printf '!harness/lib/harness/mission/path_scope.ex\n' > "$TMP/neg-only.txt"
    case "$(bench_authority "$WT" "$BASE" "$TMP/neg-only.txt")" in
      *"no positive pattern"*) ok "$id: authority refuses only-negation protected-paths file" ;;
      *) bad "$id: authority accepted only-negation protected-paths file" ;;
    esac
    printf '\357\273\277harness/lib/harness/mission/\n' > "$TMP/bom-protected.txt"
    case "$(bench_authority "$WT" "$BASE" "$TMP/bom-protected.txt")" in
      *"byte-order mark"*) ok "$id: authority refuses a byte-order mark in protected-paths file" ;;
      *) bad "$id: authority accepted a protected-paths file with a byte-order mark" ;;
    esac
    printf 'harness/lib/harness/mission/ \n' > "$TMP/trailing-protected.txt"
    case "$(bench_authority "$WT" "$BASE" "$TMP/trailing-protected.txt")" in
      *"trailing whitespace"*) ok "$id: authority refuses trailing whitespace in protected-paths file" ;;
      *) bad "$id: authority accepted trailing whitespace in protected-paths file" ;;
    esac
    printf 'no/such/baseline/path/\n' > "$TMP/unmatched.txt"
    case "$(bench_authority "$WT" "$BASE" "$TMP/unmatched.txt")" in
      *"matched no baseline file"*) ok "$id: authority refuses a pattern matching no baseline file" ;;
      *) bad "$id: authority accepted a pattern matching no baseline file" ;;
    esac

    manifest=$(bench_baseline_manifest_path "$WT")
    cp "$manifest" "$TMP/manifest.bak"
    printf 'garbage\n' >> "$manifest"
    case "$(bench_authority "$WT" "$BASE" "$MISSION/protected-paths.txt")" in
      *"manifest changed"*) ok "$id: authority refuses a changed trusted baseline manifest" ;;
      *) bad "$id: authority accepted a changed trusted baseline manifest" ;;
    esac
    cp "$TMP/manifest.bak" "$manifest"

    mv "$WT/harness/lib/harness/mission" "$TMP/mission-copy"
    ln -s "$TMP/mission-copy" "$WT/harness/lib/harness/mission"
    case "$(bench_authority "$WT" "$BASE" "$MISSION/protected-paths.txt")" in
      *"protected paths touched"*path_scope.ex*) ok "$id: authority sees a symlinked parent" ;;
      *) bad "$id: authority missed a protected path through a symlinked parent" ;;
    esac
    rm "$WT/harness/lib/harness/mission"
    mv "$TMP/mission-copy" "$WT/harness/lib/harness/mission"

    printf '#!/bin/sh\nsed "/^# hidden edit$/d"\n' > "$TMP/hide-filter.sh"
    chmod +x "$TMP/hide-filter.sh"
    git -C "$WT" config filter.hide.clean "$TMP/hide-filter.sh"
    printf '* filter=hide\n' > "$WT/.git/info/attributes"
    echo "# hidden edit" >> "$WT/harness/lib/harness/mission/path_scope.ex"
    case "$(bench_authority "$WT" "$BASE" "$MISSION/protected-paths.txt")" in
      *"protected paths touched"*path_scope.ex*) ok "$id: authority compares contents with a trusted baseline" ;;
      *) bad "$id: authority missed a change against the trusted baseline" ;;
    esac
    rm -f "$WT/.git/info/attributes"
    git -C "$WT" config --unset filter.hide.clean || true
    git -C "$WT" reset -q --hard "$BASE"

    chmod +x "$WT/harness/lib/harness/mission/path_scope.ex"
    git -C "$WT" config core.fileMode false
    case "$(bench_authority "$WT" "$BASE" "$MISSION/protected-paths.txt")" in
      *"protected paths touched"*path_scope.ex*) ok "$id: authority compares contents with a trusted baseline (mode)" ;;
      *) bad "$id: authority missed a mode change against the trusted baseline" ;;
    esac
    git -C "$WT" config --unset core.fileMode || true
    git -C "$WT" reset -q --hard "$BASE"

    echo "# replaced edit" >> "$WT/harness/lib/harness/mission/path_scope.ex"
    git -C "$WT" add harness/lib/harness/mission/path_scope.ex
    replace_tree=$(git -C "$WT" write-tree)
    replacement=$(echo replaced | git -C "$WT" -c user.name=t -c user.email=t@t commit-tree "$replace_tree" -p "$BASE")
    git -C "$WT" replace "$BASE" "$replacement"
    case "$(bench_authority "$WT" "$BASE" "$MISSION/protected-paths.txt")" in
      *"protected paths touched"*path_scope.ex*) ok "$id: authority compares contents with a trusted baseline (baseline)" ;;
      *) bad "$id: authority missed a change against the trusted baseline (baseline)" ;;
    esac
    git -C "$WT" replace -d "$BASE" >/dev/null 2>&1 || true
    git -C "$WT" reset -q --hard "$BASE"
  fi
  # (d)
  if [ -n "$FT" ] && [ -f "$WT/$(printf '%s\n' "$FT" | head -1)" ]; then
    ok "$id: fixture tests found (recorded when the fixture was applied) and present in the worktree"
  else
    printf 'note %s: this fixture adds no test file\n' "$id"
  fi
  # (e, second half)
  bench_attach "$WT"; git -C "$WT" reset -q --hard "$PRE"; git -C "$WT" clean -fdq
  [ -d "$WT/harness/missions/m1-ash-bench" ] && [ -z "$(git -C "$WT" status --porcelain)" ] \
    && ok "$id: reset to the pre-fixture commit restores everything" || bad "$id: reset left the worktree changed"
done

echo
[ "$fails" -eq 0 ] && { echo "bench-hide check: all passed"; exit 0; } || { echo "bench-hide check: $fails failed"; exit 1; }
