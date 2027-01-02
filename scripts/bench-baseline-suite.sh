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
if [ -n "${BENCH_ROOT:-}" ]; then
  if ! ROOT="$(cd "$BENCH_ROOT" 2>/dev/null && pwd -P)"; then
    echo "FATAL: BENCH_ROOT is not a directory: $BENCH_ROOT" >&2
    exit 2
  fi
else
  ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
fi

find_saved_link() {
  local gl link name candidate found
  gl="${BENCH_GITLINK_DIR:-${TMPDIR:-/tmp}/bench-gitlinks}"
  name="$(basename "$ROOT")-$(printf '%s' "$ROOT" | sha256sum | cut -c1-12).gitlink"
  link="$gl/$name"
  if [ -f "$link" ]; then
    printf '%s\n' "$link"
    return 0
  fi
  for candidate in "${TMPDIR:-/tmp}/bench-gitlinks/$name" "$(dirname "$gl")"/*/"$name"; do
    if [ -f "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  found=$(find "${TMPDIR:-/tmp}" -maxdepth 4 -type f -name "$name" 2>/dev/null | head -1 || true)
  [ -n "$found" ] || return 1
  printf '%s\n' "$found"
}

describe_checkout_refusal() {
  local gl link name candidate found link_found gl_found git_finding changes
  gl="${BENCH_GITLINK_DIR:-${TMPDIR:-/tmp}/bench-gitlinks}"
  name="$(basename "$ROOT")-$(printf '%s' "$ROOT" | sha256sum | cut -c1-12).gitlink"
  link="$gl/$name"

  if [ -L "$ROOT/.git" ]; then
    git_finding="yes (symlink)"
  elif [ -d "$ROOT/.git" ]; then
    git_finding="yes (directory)"
  elif [ -f "$ROOT/.git" ]; then
    git_finding="yes (file)"
  else
    git_finding="no"
  fi

  link_found=$(find_saved_link || true)

  printf 'FATAL: refusing to run on folder %q.\n' "$ROOT" >&2
  printf '  own .git: %s\n' "$git_finding" >&2
  if [ -n "$link_found" ]; then
    gl_found=$(dirname "$link_found")
    if [ "$gl_found" != "$gl" ]; then
      printf '  saved link: %q (under another BENCH_GITLINK_DIR: %q)\n' "$link_found" "$gl_found" >&2
    else
      printf '  saved link: %q\n' "$link_found" >&2
    fi
  else
    printf '  saved link: none found (looked in %q and nearby; if the hide used another BENCH_GITLINK_DIR, set it and re-run)\n' "$gl" >&2
  fi
  if { [ -f "$ROOT/.git" ] && [ ! -L "$ROOT/.git" ]; } ||
     { [ -d "$ROOT/.git" ] && [ ! -L "$ROOT/.git" ] && [ -n "$(ls -A "$ROOT/.git" 2>/dev/null)" ]; }; then
    if changes=$(git -C "$ROOT" status --porcelain=v1 -uall 2>/dev/null); then
      changes=$(printf '%s\n' "$changes" | head -5)
      if [ -n "$changes" ]; then
        printf '  uncommitted changes: yes\n' >&2
        printf '%s\n' "$changes" | sed 's/^/    /' >&2
      else
        printf '  uncommitted changes: none\n' >&2
      fi
    else
      printf '  uncommitted changes: could not read (git status failed)\n' >&2
    fi
  else
    printf '  uncommitted changes: not checked (no usable .git of its own)\n' >&2
  fi
  printf '  This may be an ordinary repository, not a bench worktree.\n' >&2
  printf '  See docs/benchmark.md, "Already-hidden or half-recovered worktrees": move the folder aside by hand, check it, then recreate the worktree.\n' >&2
}

check_linked_worktree() {
  local gitfile="$ROOT/.git" target admin shared_git back abs_back abs_here
  [ -f "$gitfile" ] && [ ! -L "$gitfile" ] || return 1
  target=$(sed -n 's/^gitdir: //p' "$gitfile" | head -1)
  [ -n "$target" ] || return 1
  case "$target" in
    /*) ;;
    *) return 1 ;;
  esac
  admin=$(dirname "$target")
  [ "$(basename "$admin")" = "worktrees" ] || return 1
  shared_git=$(dirname "$admin")
  [ "$(basename "$shared_git")" = ".git" ] || return 1
  [ -d "$target" ] && [ -f "$target/gitdir" ] || return 1
  back=$(head -1 "$target/gitdir" 2>/dev/null)
  case "$back" in
    /*) ;;
    *) return 1 ;;
  esac
  abs_back=$(cd "$(dirname "$back")" 2>/dev/null && printf '%s/%s' "$(pwd -P)" "$(basename "$back")") || return 1
  abs_here=$(cd "$ROOT" 2>/dev/null && printf '%s/.git' "$(pwd -P)") || return 1
  [ "$abs_back" = "$abs_here" ] || return 1
  [ -f "$ROOT/scripts/bench-lib.sh" ] || return 1
  local saved status_out
  if saved=$(find_saved_link); then
    cmp -s "$saved" "$gitfile" || return 1
  fi
  status_out=$(git -C "$ROOT" status --porcelain=v1 -uall 2>/dev/null) || return 1
  [ -z "$status_out" ] || return 1
}

if ! check_linked_worktree; then
  describe_checkout_refusal
  exit 2
fi

# shellcheck source=scripts/bench-lib.sh
source "$ROOT/scripts/bench-lib.sh"
MISSION="$ROOT/harness/missions/m1-ash-bench"
export PGUSER="${PGUSER:-${DB_USER:-postgres}}"
DB="harness_test_baseline_$$"
export PGDATABASE_TEST="$DB"
PRE=$(git -C "$ROOT" rev-parse HEAD)
fails=0
STEP_PID=""
STEP_OUT=""

cleanup() {
  local status=$? attach_ok=1 cleanup_failed=0
  trap - EXIT INT TERM
  if [ -n "${STEP_PID:-}" ]; then
    wait "$STEP_PID" 2>/dev/null || true
    STEP_PID=""
  fi
  bench_attach "$ROOT" || attach_ok=0
  if [ "$attach_ok" -eq 1 ] && [ -f "$ROOT/.git" ]; then
    git -C "$ROOT" reset -q --hard "$PRE" 2>/dev/null
    git -C "$ROOT" clean -fdq 2>/dev/null
  else
    cleanup_failed=1
    if [ "$attach_ok" -eq 1 ]; then attach_state="succeeded"; else attach_state="failed"; fi
    if [ -f "$ROOT/.git" ]; then git_state="present"; else git_state="missing"; fi
    printf 'WARNING: baseline suite cleanup left %q as it is (bench_attach %s, .git %s); nothing was reset or cleaned.\n' \
      "$ROOT" "$attach_state" "$git_state" >&2
  fi
  [ -n "${STEP_OUT:-}" ] && rm -f "$STEP_OUT"
  dropdb --if-exists "$DB" >/dev/null 2>&1
  if [ "$cleanup_failed" -eq 1 ] && [ "$status" -eq 0 ]; then
    exit 1
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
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
  if ! bench_attach "$ROOT" || [ ! -f "$ROOT/.git" ]; then
    echo "FAIL $t: bench_attach failed; leaving the worktree as it is"
    fails=$((fails + 1))
    break
  fi
  git -C "$ROOT" reset -q --hard "$PRE"
  git -C "$ROOT" clean -fdq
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
  STEP_OUT=$(mktemp "${TMPDIR:-/tmp}/bench-baseline-step-XXXXXX") || {
    echo "FATAL: mktemp failed"
    exit 2
  }
  bench_hide_and_baseline "$ROOT" > "$STEP_OUT" 2>/dev/null &
  STEP_PID=$!
  wait "$STEP_PID"
  step_rc=$?
  STEP_PID=""
  baseline_info=$(cat "$STEP_OUT")
  rm -f "$STEP_OUT"
  STEP_OUT=""
  [ "$step_rc" -eq 0 ] || { echo "FAIL $t: baseline"; fails=$((fails + 1)); continue; }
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
