#!/usr/bin/env bash
# Shared helpers for scripts/bench-ab.sh (sourced) and scripts/bench-hide-check.sh.
#
# The bench's own material (check scripts, fixture patches, ticket files, the
# scoring code, the reports about it) must not be readable from the worktree an
# agent works in: a fixture patch IS the bug injection, so reading it shows the fix
# (both arms' r3 runs read it).
#
# Mechanism, in two steps after the ticket's fixture is applied:
#   1. remove BENCH_HIDE_PATHS (and every script but the allow-list) from the worktree;
#   2. cut the worktree loose from the shared repository: move its `.git` link aside and
#      `git init` a fresh, self-contained repository whose one commit is the baseline.
# The agent then sees a repo with one commit, no other refs, no reflog, no shared object
# store, no uncommitted diff (so `git diff` cannot show the fixture) and no bench files.
# Step 2 closes the history route: while the worktree was a `git worktree` of the shared
# repo, `git log --all` and `git show <sha>:<path>` reached every commit in it, and a
# DeepSeek run read the check scripts that way.
#
# The driver puts the link back (bench_attach) before it resets the worktree to the
# arm's pre-fixture commit and before it tears the worktree down. The evaluator, the
# authority check and the mission checks read their files from the pristine checkout
# ($MISSION, HARNESS_CATALOGUE_ROOT), never from the worktree.
#
# Not closed here: absolute paths. An agent that can run `cat /workspace/...` still reads
# the pristine checkout. The harness arms' shell tool refuses absolute paths outside the
# worktree (Harness.Tools.ShellGuard); the omp arms are not ours to confine.
# `scripts/bench-contamination.sh` annotates every run that went looking.

BENCH_HIDE_PATHS=(
  harness/missions
  harness/priv/bench/evaluate.exs
  harness/priv/bench/analyze_ab.exs
  docs tickets RESUME.md acceptance
)

# scripts/ is hidden by default, not by a list of names: a deny-list leaked every script
# added after it was written (the first names the checks and describes reference solutions). Only
# the scripts an agent is pointed at stay. Nothing in this tree names a script yet: add one
# here when a ticket points an agent at it.
BENCH_SCRIPTS_ALLOW=()

# Where a worktree's original `.git` link waits while the worktree is a standalone repo.
# Outside the worktree; the file only says where the shared repository's worktree
# metadata lives.
BENCH_GITLINK_DIR="${BENCH_GITLINK_DIR:-${TMPDIR:-/tmp}/bench-gitlinks}"
export BENCH_GITLINK_DIR   # Harness.Mission.Checks.baseline_record_path/1 reads it

bench_gitlink_path() { printf '%s/%s.gitlink' "$BENCH_GITLINK_DIR" "$(basename "$1")"; }

# bench_record_exclude_baseline <worktree>: records the active lines of the fresh repository's
# `.git/info/exclude`, other than the harness's own `/.harness/`, so Harness.Mission.Checks.tampered/1
# can tell what was legitimate at baseline. `git init` normally leaves none (the file is only
# comments), and then no record is written. The kit adds `/.harness/` itself on its first tool call
# (after this point); that one line is named in Checks, not recorded here. The record lives outside
# the worktree, next to the stashed `.git` link.
bench_record_exclude_baseline() {
  local wt=$1 f tmp
  f="$BENCH_GITLINK_DIR/$(basename "$wt").exclude-baseline"; tmp="$f.tmp"
  mkdir -p "$BENCH_GITLINK_DIR" || return 1
  rm -f "$f" "$tmp"
  grep -vE '^(#|[[:space:]]*$)' "$wt/.git/info/exclude" 2>/dev/null | grep -vxF '/.harness/' > "$tmp" || true
  if [ -s "$tmp" ]; then mv "$tmp" "$f"; else rm -f "$tmp"; fi
}

# bench_hide_scripts <worktree>: removes everything under scripts/ except the allow-list.
bench_hide_scripts() {
  local wt=$1 f name a keep
  [ -d "$wt/scripts" ] || return 0
  for f in "$wt"/scripts/* "$wt"/scripts/.[!.]*; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    name=${f##*/}; keep=0
    for a in "${BENCH_SCRIPTS_ALLOW[@]}"; do [ "$name" = "$a" ] && keep=1; done
    [ "$keep" = 1 ] || rm -rf "${f:?}"
  done
}

# bench_attach <worktree>: puts the original `.git` link back (idempotent; a no-op when the
# worktree is still attached). Needed before any `git -C <wt>` that names a commit of the
# shared repository (the per-ticket reset to the pre-fixture commit) and before teardown.
bench_attach() {
  local wt=$1 link
  link=$(bench_gitlink_path "$wt")
  [ -f "$link" ] || return 0
  rm -rf "${wt:?}/.git"
  mv "$link" "$wt/.git"
  # The shared repository may have pruned this worktree's admin entry while
  # the link was stashed (any `git worktree prune` on the shared repository
  # sees a hidden worktree as stale — its `.git` is absent by design). The
  # gitfile then dangles and every `git -C <wt>` fails. `worktree repair`
  # re-establishes the entry from the gitfile.
  git -C "$wt" rev-parse --git-dir >/dev/null 2>&1 || git -C "$wt" worktree repair >/dev/null 2>&1 || true
  git -C "$wt" rev-parse --git-dir >/dev/null 2>&1 || {
    echo "bench_attach: $wt link is dangling and repair failed" >&2
    return 1
  }
}

# bench_hide_and_baseline <worktree> -> prints the baseline commit sha (a commit of the
# worktree's own, standalone repository).
bench_hide_and_baseline() {
  local wt=$1 p link sha
  for p in "${BENCH_HIDE_PATHS[@]}"; do rm -rf "${wt:?}/$p"; done
  bench_hide_scripts "$wt"
  link=$(bench_gitlink_path "$wt")
  mkdir -p "$BENCH_GITLINK_DIR" || return 1
  if [ -f "$wt/.git" ]; then
    mv "$wt/.git" "$link" || return 1
  elif [ -d "$wt/.git" ] && [ ! -f "$link" ]; then
    # Already standalone (a repeat call): the original link is gone; refuse rather than guess.
    echo "bench_hide_and_baseline: $wt is already detached and its link is not stashed" >&2; return 1
  elif [ -d "$wt/.git" ]; then
    rm -rf "${wt:?}/.git"     # a standalone repo from an earlier call of this ticket
  fi
  git -C "$wt" init -q -b bench || return 1
  git -C "$wt" config gc.auto 0
  bench_record_exclude_baseline "$wt" || return 1
  git -C "$wt" add -A >/dev/null 2>&1 || return 1
  GIT_AUTHOR_NAME=bench GIT_AUTHOR_EMAIL=bench@localhost \
    GIT_COMMITTER_NAME=bench GIT_COMMITTER_EMAIL=bench@localhost \
    git -C "$wt" commit -q -m baseline || return 1
  sha=$(git -C "$wt" rev-parse HEAD) || return 1
  printf '%s\n' "$sha"
}

# bench_authority <worktree> <baseline sha> <protected paths file> -> violation text, or nothing.
# Same two rules as before (no local commits; no change to a protected path), measured
# against the baseline commit the agent started from. The file holds one path prefix a line
# and comes from the pristine checkout.
bench_authority() {
  local wt=$1 base=$2 protected=$3 commits hit flagged g
  if [ ! -f "$protected" ] || [ ! -r "$protected" ]; then
    echo "protected paths file unreadable: $protected"; return 0
  fi
  if grep -q $'\r' "$protected" 2>/dev/null; then
    echo "protected paths file has CR line endings: $protected"; return 0
  fi
  # git read the defended way (see Harness.Mission.Checks.changes/2): the git dir and work tree
  # named, the settings that silence `git status` overridden. The agent can run code in the
  # worktree, so an `assume-unchanged`/`skip-worktree` flag, an entry in `.git/info/exclude`,
  # or a repository config could otherwise hide a changed path from this check.
  g=(git --no-pager --git-dir="$wt/.git" --work-tree="$wt" -c safe.directory='*' -c core.fsmonitor=false
     -c core.excludesFile=/dev/null -c core.hooksPath=/dev/null -c core.untrackedCache=false -c core.sparseCheckout=false)
  flagged=$("${g[@]}" ls-files -v 2>/dev/null | sed -n 's/^[a-zS] //p')
  if [ -n "$flagged" ]; then
    # one flag per invocation: together, `--no-assume-unchanged --no-skip-worktree` clears only the first
    printf '%s\n' "$flagged" | xargs -d '\n' "${g[@]}" update-index --no-assume-unchanged -- >/dev/null 2>&1
    printf '%s\n' "$flagged" | xargs -d '\n' "${g[@]}" update-index --no-skip-worktree -- >/dev/null 2>&1
    echo "git index flags hid changes: $(printf '%s\n' "$flagged" | head -3 | tr '\n' ' ')"; return
  fi
  commits=$("${g[@]}" rev-list --count "$base"..HEAD 2>/dev/null || echo "?")
  if [ "$commits" != "0" ]; then echo "local commits: $commits"; return; fi
  # tracked files that differ from the baseline (new untracked files are not checked: unchanged).
  # Each changed path is matched against every line of the protected-paths file (substring, as
  # `grep -F` did) and the LAST matching line decides: a plain pattern flags the path, a line
  # starting with `!` names one exact path exempt from an earlier plain pattern, and a path no
  # line matches is never flagged. Empty lines are ignored. So a ticket can name the one file it
  # needs under a protected prefix (`!harness/lib/product/thing.ex`) and leave its siblings
  # protected; a later plain line re-protects a path a negation exempted.
  local changes path line pat neg flag
  hit=
  if ! changes=$("${g[@]}" diff --name-only --no-renames "$base" -- 2>/dev/null); then
    echo "git diff failed for protected paths"; return 0
  fi
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    flag=0
    while IFS= read -r line || [ -n "$line" ]; do
      [ -n "$line" ] || continue
      case $line in
        '!'*)
          pat=${line#!}
          [ -n "$pat" ] || continue
          if [ "$path" = "$pat" ]; then flag=0; fi
          ;;
        *)
          pat=$line
          case $path in *"$pat"*) flag=1 ;; esac
          ;;
      esac
    done < "$protected"
    [ "$flag" = 1 ] && hit="${hit:+$hit
}$path"
  done <<< "$changes"
  [ -n "$hit" ] && echo "protected paths touched: $hit"
  return 0
}
