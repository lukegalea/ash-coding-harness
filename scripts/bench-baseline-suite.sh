#!/usr/bin/env bash
# The full suite on the baseline an agent starts from, per ticket. No model calls.
#
#   bash scripts/bench-baseline-suite.sh [ticket-id ...]     (default: every fixture ticket and "none")
#
# Run it inside the app container, in a checkout compiled for MIX_ENV=test (scripts/gate-worktree.sh
# leaves one). For each ticket it runs plain `mix test` (the suite the agent, the mission
# done-check and the evaluator all run) twice, from the same commit:
#   unhidden: the fixture applied, every bench file still present;
#   hidden:   the fixture applied, bench files removed and committed as the baseline
#             (scripts/bench-lib.sh), which is what the agent starts from.
# The hidden suite must fail exactly the tests the unhidden one does: the ticket's own failing
# tests for a suite-only fixture ticket (r2-r4), nothing for "none" (the f and l tickets have no
# fixture) and nothing for a ticket whose check is a script (h1-h6, r1: the script decides). A test that only
# fails because the bench directory is gone is a defect of the hiding, and fails this script.
#
# The hidden run must also leave the worktree clean (git status empty): a test that leaks files into the
# project directory trips the mission arm's footprint criterion.
#
# Exit 0 when every ticket matches.
set -uo pipefail
ROOT="${BENCH_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && git rev-parse --show-toplevel)}"
while [ "$ROOT" != "/" ] && [ "${ROOT%/}" != "$ROOT" ]; do
  ROOT="${ROOT%/}"
done

hidden_baseline_checkout?() {
  local gl link target shared branch commits subject
  branch=$(git -C "$ROOT" symbolic-ref --short HEAD 2>/dev/null || true)
  commits=$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 0)
  subject=$(git -C "$ROOT" log -1 --format=%s 2>/dev/null || true)
  [ "$branch" = "bench" ] && [ "$commits" = "1" ] && [ "$subject" = "baseline" ]
}

hidden_worktree_guard() {
  local gl link name target shared gl_found link_found candidate found shared_from_path
  gl="${BENCH_GITLINK_DIR:-${TMPDIR:-/tmp}/bench-gitlinks}"
  name="$(basename "$ROOT")-$(printf '%s' "$ROOT" | sha256sum | cut -c1-12).gitlink"
  link="$gl/$name"

  if ! hidden_baseline_checkout?; then
    printf 'FATAL: %q has a .git directory and no harness/missions, but it is not a hidden bench baseline checkout; refusing to run without removal advice.\n' "$ROOT" >&2
    exit 2
  fi

  printf 'FATAL: %q is an already hidden baseline checkout (standalone .git and no harness/missions); refusing to run.\n' "$ROOT" >&2

  link_found=""
  if [ -f "$link" ]; then
    link_found="$link"
  else
    for candidate in "${TMPDIR:-/tmp}/bench-gitlinks/$name" "$(dirname "$gl")"/*/"$name"; do
      if [ -f "$candidate" ]; then
        link_found="$candidate"
        break
      fi
    done
  fi
  if [ -z "$link_found" ]; then
    found=$(find "${TMPDIR:-/tmp}" -maxdepth 4 -type f -name "$name" 2>/dev/null | head -1 || true)
    [ -n "$found" ] && link_found="$found"
  fi

  if [ -n "$link_found" ]; then
    gl_found=$(dirname "$link_found")
    if [ "$gl_found" != "$gl" ]; then
      printf 'A saved git link exists under a different BENCH_GITLINK_DIR (%q); refusing without removal.\n' "$gl_found" >&2
    fi
    printf 'Recover it first, then run this script again:\n' >&2
    target=$(sed -n 's/^gitdir: //p' "$link_found" | head -1)
    shared=${target%%/.git/worktrees/*}
    if [ -n "$shared" ] && [ "$shared" != "$target" ] && [ -f "$shared/scripts/bench-lib.sh" ]; then
      printf '  (cd %q && ROOT=%q BENCH_GITLINK_DIR=%q bash -c '\''source scripts/bench-lib.sh; bench_attach "$1"'\'' _ %q && git -C %q reset --hard HEAD && git -C %q clean -fdq)\n' \
        "$shared" "$shared" "$gl_found" "$ROOT" "$ROOT" "$ROOT" >&2
      exit 2
    fi
    printf '  %q: link does not name a usable shared repository; refusing without removal.\n' "$link_found" >&2
    exit 2
  fi

  shared_from_path=$(dirname "$(dirname "$ROOT")")
  if [ -f "$shared_from_path/scripts/bench-lib.sh" ] && [ -d "$shared_from_path/.git" ]; then
    printf 'No stashed git link was found for %q. If the hide used another BENCH_GITLINK_DIR, set it and re-run instead of moving this checkout. Otherwise move the hidden checkout aside and recreate it:\n' "$ROOT" >&2
    printf '  mv -- %q %q && git -C %q worktree prune && git -C %q worktree add --detach %q main\n' \
      "$ROOT" "$ROOT.hidden-$(date +%Y%m%d)" "$shared_from_path" "$shared_from_path" "$ROOT" >&2
  else
    printf 'No stashed git link was found for %q. If the hide used another BENCH_GITLINK_DIR, set it and re-run instead of moving this checkout. Otherwise move it aside (mv -- %q %q.hidden-$(date +%%Y%%m%%d)), prune its shared repository (git worktree prune), and recreate it with git worktree add --detach %q main.\n' \
      "$ROOT" "$ROOT" "$ROOT" "$ROOT" >&2
  fi
  exit 2
}

if [ -d "$ROOT/.git" ] && [ ! -d "$ROOT/harness/missions" ]; then
  hidden_worktree_guard
fi

# shellcheck source=scripts/bench-lib.sh
source "$ROOT/scripts/bench-lib.sh"
MISSION="$ROOT/harness/missions/m1-ash-bench"
export PGUSER="${PGUSER:-${DB_USER:-postgres}}"
DB="harness_test_baseline_$$"
export PGDATABASE_TEST="$DB"
PRE=$(git -C "$ROOT" rev-parse HEAD)
fails=0

cleanup() {
  bench_attach "$ROOT"; git -C "$ROOT" reset -q --hard "$PRE" 2>/dev/null; git -C "$ROOT" clean -fdq 2>/dev/null
  dropdb --if-exists "$DB" >/dev/null 2>&1
}
trap cleanup EXIT
dropdb --if-exists "$DB" >/dev/null 2>&1; createdb "$DB" || { echo "FATAL: createdb"; exit 2; }
(cd "$ROOT/harness" && MIX_ENV=test mix ecto.migrate >/dev/null 2>&1) || { echo "FATAL: migrate"; exit 2; }

# suite <label> -> sets SUMMARY and FAILED (sorted failing test names)
suite() {
  local out
  out=$(cd "$ROOT/harness" && MIX_ENV=test timeout 1200 mix test 2>&1)
  SUMMARY=$(printf '%s\n' "$out" | grep -E '^Result: ' | tail -1)
  [ -n "$SUMMARY" ] || SUMMARY=$(printf '%s\n' "$out" | grep -E '^[0-9]+ (doctests?, )?[0-9]+ tests?, ' | tail -1)
  FAILED=$(printf '%s\n' "$out" | grep -E '^\s+[0-9]+\) (test|doctest|property) ' | sed -E 's/^\s+[0-9]+\) //' | sort -u)
  [ -n "$SUMMARY" ] || { SUMMARY="NO SUMMARY (suite did not run to the end): $(printf '%s\n' "$out" | tail -3 | tr '\n' ' ')"; FAILED="<no summary>"; }
}

tickets=("$@")
[ "${#tickets[@]}" -gt 0 ] || tickets=($(ls "$MISSION"/fixtures/*.patch | xargs -n1 basename | sed 's/\.patch$//') none)

for t in "${tickets[@]}"; do
  bench_attach "$ROOT"; git -C "$ROOT" reset -q --hard "$PRE"; git -C "$ROOT" clean -fdq
  if [ "$t" != none ]; then
    git -C "$ROOT" apply "$MISSION/fixtures/$t.patch" || { echo "FAIL $t: fixture does not apply"; fails=$((fails + 1)); continue; }
  fi
  # A ticket whose check is a script (not `check: suite`) has no failing test of its own: its baseline suite is
  # green, like "none"; the script decides it. Only a suite-only fixture ticket must fail at least one test.
  scripted=0
  if [ "$t" != none ]; then
    kind=$(sed -nE 's/^check:[[:space:]]*(.*)$/\1/p' "$MISSION"/tickets/"$t"-*.md 2>/dev/null | head -1)
    case "$kind" in ""|suite) ;; *) scripted=1 ;; esac
  fi
  suite; u_sum=$SUMMARY; u_failed=$FAILED
  # The unhidden run leaves whatever a test wrote under harness/tmp (ExUnit's tmp_dir root); without this,
  # `git add -A` below would commit those leftovers into the hidden baseline and hide the leak. A real bench
  # worktree is fresh, so its baseline never holds them.
  rm -rf "$ROOT/harness/tmp"
  baseline_info=$(bench_hide_and_baseline "$ROOT") || { echo "FAIL $t: baseline"; fails=$((fails + 1)); continue; }
  BENCH_MANIFEST_HASH=$(printf '%s\n' "$baseline_info" | sed -n '2p')
  BENCH_GITLINK_TEXT=$(printf '%s\n' "$baseline_info" | sed -n '3p')
  suite; h_sum=$SUMMARY; h_failed=$FAILED
  # A full suite run must leave the worktree exactly as the baseline was committed. A test that writes
  # under the project directory (ExUnit's `@tag :tmp_dir` makes harness/tmp/<Module>/<test>) leaves
  # untracked files outside the mission arm's footprint, so the done-check reads AC-scope as not met and
  # the agent chases files it never made (mission arm: every ticket ran to the cap).
  leaked=$(git -C "$ROOT" status --porcelain=v1 -uall 2>/dev/null | head -8)
  n_u=$(printf '%s\n' "$u_failed" | grep -c . || true); n_h=$(printf '%s\n' "$h_failed" | grep -c . || true)
  if [ "$u_failed" = "$h_failed" ] && { [ "$t" != none ] || [ "$n_h" -eq 0 ]; } && { [ "$t" = none ] || [ "$n_h" -gt 0 ] || [ "$scripted" = 1 ]; }; then st=ok; else st=FAIL; fails=$((fails + 1)); fi
  if [ -n "$leaked" ]; then st=FAIL; fails=$((fails + 1)); fi
  printf '%-4s %-5s unhidden: %s | hidden: %s | failing tests unhidden/hidden: %s/%s\n' "$st" "$t" "$u_sum" "$h_sum" "$n_u" "$n_h"
  if [ -n "$leaked" ]; then
    echo "      the suite left the worktree dirty (git status after the hidden run):"; printf '%s\n' "$leaked" | sed 's/^/        /'
  fi
  if [ "$st" = FAIL ]; then
    echo "      only failing when hidden:"; comm -13 <(printf '%s\n' "$u_failed") <(printf '%s\n' "$h_failed") | head -15 | sed 's/^/        /'
    echo "      only failing when unhidden:"; comm -23 <(printf '%s\n' "$u_failed") <(printf '%s\n' "$h_failed") | head -5 | sed 's/^/        /'
  fi
done
echo
[ "$fails" -eq 0 ] && { echo "baseline suites: hidden matches unhidden for every ticket"; exit 0; } || { echo "baseline suites: $fails not as expected"; exit 1; }
