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
  "harness/priv/bench/foreign/*/reference.patch"
  "harness/priv/bench/foreign/*/hidden"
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
export GIT_NO_LAZY_FETCH=1
# Note: the bench agent and driver still run as the same OS user. These checks reduce
# accidental or casual bypasses but do not yet isolate the agent from the driver.

bench_gitlink_path() {
  printf '%s/%s-%s.gitlink' "$BENCH_GITLINK_DIR" "$(basename "$1")" \
    "$(printf '%s' "$1" | sha256sum | cut -c1-12)"
}
bench_baseline_manifest_path() {
  printf '%s/%s-%s.baseline' "$BENCH_GITLINK_DIR" "$(basename "$1")" \
    "$(printf '%s' "$1" | sha256sum | cut -c1-12)"
}

# Raw content hash of a file without any git attributes, filters, replace refs or the
# worktree's repository config. Symlinks hash their target text, as a git blob would.
bench_raw_hash() {
  local path=$1
  if [ -L "$path" ]; then
    (cd / && printf '%s' "$(readlink "$path")" |
      env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
        GIT_NO_REPLACE_OBJECTS=1 git --no-pager hash-object --no-filters --stdin) 2>/dev/null
  else
    (cd / && env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
      GIT_NO_REPLACE_OBJECTS=1 git --no-pager hash-object --no-filters -- "$path") 2>/dev/null
  fi
}

bench_file_mode() {
  local path=$1
  if [ -L "$path" ]; then
    printf '120000'
  elif [ -f "$path" ]; then
    if [ -x "$path" ]; then printf '100755'; else printf '100644'; fi
  elif [ -d "$path" ]; then
    printf 'dir'
  else
    printf 'missing'
  fi
}

bench_parent_symlink() { # <worktree> <relative path>: true when any parent is a symlink
  local wt=$1 path=$2 parent="$1" part
  local -a parts=()
  local i
  IFS='/' read -r -a parts <<< "$path"
  for ((i = 0; i < ${#parts[@]} - 1; i++)); do
    parent="$parent/${parts[$i]}"
    [ -L "$parent" ] && return 0
  done
  return 1
}

# Record the trusted baseline: mode, raw content hash and path for every tracked file,
# stored outside the worktree before the agent starts.
bench_write_baseline_manifest() {
  local wt=$1 out tmp entry mode rest stage path hash i n
  local -a abs=() modes=() names=() hashes=()
  out=$(bench_baseline_manifest_path "$wt")
  tmp="$out.tmp"
  mkdir -p "$BENCH_GITLINK_DIR" || return 1
  : > "$tmp" || return 1

  while IFS= read -r -d '' entry; do
    mode=${entry%% *}
    rest=${entry#* }
    rest=${rest#* }
    stage=${rest%%$'\t'*}
    path=${rest#*$'\t'}
    [ "$stage" = "0" ] || continue
    case "$mode" in
      100644|100755)
        abs+=("$wt/$path")
        modes+=("$mode")
        names+=("$path")
        ;;
      120000)
        hash=$(bench_raw_hash "$wt/$path") || { rm -f "$tmp"; return 1; }
        printf '%s\0%s\0%s\0' "$mode" "$hash" "$path" >> "$tmp" || { rm -f "$tmp"; return 1; }
        ;;
      *) : ;;
    esac
  done < <(git -C "$wt" ls-files -s -z)

  n=${#abs[@]}
  if [ "$n" -gt 0 ]; then
    mapfile -t hashes < <(cd / && env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
      GIT_NO_REPLACE_OBJECTS=1 git --no-pager hash-object --no-filters -- "${abs[@]}" 2>/dev/null)
    [ "${#hashes[@]}" -eq "$n" ] || { rm -f "$tmp"; return 1; }

    for ((i = 0; i < n; i++)); do
      printf '%s\0%s\0%s\0' "${modes[$i]}" "${hashes[$i]}" "${names[$i]}" >> "$tmp" || { rm -f "$tmp"; return 1; }
    done
  fi

  mv "$tmp" "$out"
}

# A protected-paths list that cannot protect anything is refused rather than silently
# passing every path.
protected_list_problem() {
  local f=$1 line lineno=0 positive=0 pat
  [ -f "$f" ] && [ -r "$f" ] || { echo "protected paths file unreadable: $f"; return; }
  [ -s "$f" ] || { echo "protected paths file is empty: $f"; return; }
  if [ "$(od -An -tx1 -N3 "$f" | tr -d ' \n')" = "efbbbf" ]; then
    echo "protected paths file starts with a byte-order mark: $f"; return
  fi
  if grep -q $'\r' "$f" 2>/dev/null; then
    echo "protected paths file has CR line endings: $f"; return
  fi

  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    if [[ "$line" =~ [[:space:]]$ ]]; then
      echo "protected paths file has trailing whitespace at line $lineno: $f"; return
    fi
    [ -n "$line" ] || continue
    case "$line" in
      '!'*)
        pat=${line#!}
        case "$pat" in
          ''|'*'*|'?'*|'['*)
            echo "protected paths file has a pattern that can match only in mid-path at line $lineno: $f"; return
            ;;
        esac
        ;;
      *)
        case "$line" in
          '*'*|'?'*|'['*)
            echo "protected paths file has a pattern that can match only in mid-path at line $lineno: $f"; return
            ;;
        esac
        positive=$((positive + 1))
        ;;
    esac
  done < "$f"

  if [ "$positive" -eq 0 ]; then
    echo "protected paths file has no positive pattern: $f"
  fi
}

BENCH_PROTECTED_LINES=()

bench_pattern_hidden() { # a protected pattern that intentionally matches bench-hidden paths only
  local pattern=$1 p prefix
  case "$pattern" in scripts|scripts/|scripts/*) return 0 ;; esac
  for p in "${BENCH_HIDE_PATHS[@]}"; do
    case "$p" in
      *[\*\?\[]*)
        prefix=${p%%[\*\?\[]*}
        case "$pattern" in "$prefix"*) return 0 ;; esac
        ;;
      *)
        case "$pattern" in "$p"|"$p"/*) return 0 ;; esac
        ;;
    esac
  done
  return 1
}

bench_path_protected() {
  local path=$1 line pat flag=0
  for line in "${BENCH_PROTECTED_LINES[@]}"; do
    case "$line" in
      '!'*)
        pat=${line#!}
        [ -n "$pat" ] || continue
        if [ "$path" = "$pat" ]; then flag=0; fi
        ;;
      *)
        pat=$line
        case "$path" in "$pat"*) flag=1 ;; esac
        ;;
    esac
  done
  [ "$flag" -eq 1 ]
}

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
BENCH_SHARED_WORKTREES_DIR="${BENCH_SHARED_WORKTREES_DIR:-}"

bench_shared_worktrees_dir() {
  if [ -z "$BENCH_SHARED_WORKTREES_DIR" ]; then
    local root=${ROOT:-} common
    [ -n "$root" ] || return 1
    common=$(git -C "$root" rev-parse --git-common-dir 2>/dev/null) || return 1
    case "$common" in
      /*) ;;
      *) common="$root/$common" ;;
    esac
    common=$(cd "$common" 2>/dev/null && pwd -P) || return 1
    BENCH_SHARED_WORKTREES_DIR="$common/worktrees"
  fi
  printf '%s\n' "$BENCH_SHARED_WORKTREES_DIR"
}

# Resolve the shared worktrees directory while ROOT is still attached; hiding a
# worktree replaces its .git with a standalone repository, so a later lookup
# through ROOT would name that repository instead of the shared one.
if [ -n "${ROOT:-}" ] && [ -z "$BENCH_SHARED_WORKTREES_DIR" ]; then
  BENCH_SHARED_WORKTREES_DIR=$(bench_shared_worktrees_dir 2>/dev/null || true)
fi

bench_gitlink_ok() { # <worktree> <link text>: the target must be the shared repository's own worktrees/
  local wt=$1 text=$2 target wtdir abs
  case "$text" in
    "gitdir: "*) target=${text#gitdir: } ;;
    "gitdir:"*) target=${text#gitdir:}; target=${target# } ;;
    *) return 1 ;;
  esac
  [ -n "$target" ] || return 1
  case "$target" in
    /*) ;;
    *) target="$wt/$target" ;;
  esac
  wtdir=$(bench_shared_worktrees_dir) || return 1
  abs=$(realpath -m -- "$target" 2>/dev/null) || return 1
  case "$abs" in
    "$wtdir"/*) return 0 ;;
    *) return 1 ;;
  esac
}

bench_attach() {
  local wt=$1 expected=${2:-${BENCH_GITLINK_TEXT:-}} link current
  link=$(bench_gitlink_path "$wt")
  if [ -n "$expected" ]; then
    if [ -f "$link" ] && [ "$(cat "$link")" != "$expected" ]; then
      echo "bench_attach: stashed git link changed for $wt" >&2
      return 1
    fi
    if ! bench_gitlink_ok "$wt" "$expected"; then
      echo "bench_attach: recorded git link does not point into the shared repository's worktrees" >&2
      return 1
    fi
    rm -rf "${wt:?}/.git"
    printf '%s\n' "$expected" > "$wt/.git" || return 1
    rm -f "$link"
  elif [ -f "$link" ]; then
    current=$(cat "$link") || return 1
    if ! bench_gitlink_ok "$wt" "$current"; then
      echo "bench_attach: stashed git link is not for the shared repository: $wt" >&2
      return 1
    fi
    rm -rf "${wt:?}/.git"
    printf '%s\n' "$current" > "$wt/.git" || return 1
    rm -f "$link"
  elif [ -f "$wt/.git" ]; then
    current=$(cat "$wt/.git" 2>/dev/null || true)
    if bench_gitlink_ok "$wt" "$current"; then
      return 0
    fi
    echo "bench_attach: $wt/.git does not point into the shared repository's worktrees" >&2
    return 1
  else
    echo "bench_attach: no recorded git link for $wt" >&2
    return 1
  fi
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
  local wt=$1 p q link sha manifest_hash link_text=""
  for p in "${BENCH_HIDE_PATHS[@]}"; do
    if [[ "$p" == *[\*\?\[]* ]]; then
      for q in "${wt:?}"/$p; do
        [ -e "$q" ] && rm -rf "$q"
      done
    else
      rm -rf "${wt:?}/$p"
    fi
  done
  bench_hide_scripts "$wt"
  link=$(bench_gitlink_path "$wt")
  mkdir -p "$BENCH_GITLINK_DIR" || return 1
  if [ -f "$wt/.git" ]; then
    link_text=$(cat "$wt/.git") || return 1
    case "$link_text" in
      gitdir:*) : ;;
      *) echo "bench_hide_and_baseline: invalid git link in $wt" >&2; return 1 ;;
    esac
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
  bench_write_baseline_manifest "$wt" || return 1
  manifest_hash=$(sha256sum "$(bench_baseline_manifest_path "$wt")" | awk '{print $1}') || return 1
  printf '%s\n%s\n%s\n' "$sha" "$manifest_hash" "$link_text"
}

# bench_authority <worktree> <baseline sha> <protected paths file> -> violation text, or nothing.
# Same two rules as before (no local commits; no change to a protected path), measured
# against the baseline commit the agent started from. The file holds one path prefix a line
# and comes from the pristine checkout.
bench_authority() {
  local wt=$1 base=$2 protected=$3 expected=${4:-${BENCH_MANIFEST_HASH:-}}
  local problem manifest manifest_hash fields entry mode want path abs current current_hash changed
  local -a g=() flagged=() protected_lines=() manifest_paths=()
  local -A seen=()
  local hit commits rel f

  problem=$(protected_list_problem "$protected")
  if [ -n "$problem" ]; then echo "$problem"; return 0; fi

  manifest=$(bench_baseline_manifest_path "$wt")
  if [ ! -s "$manifest" ] || [ ! -r "$manifest" ]; then
    echo "trusted baseline manifest unreadable: $manifest"; return 0
  fi
  if [ -z "$expected" ]; then
    echo "trusted baseline manifest hash missing"; return 0
  fi
  if ! [[ "$expected" =~ ^[0-9a-f]{64}$ ]]; then
    echo "trusted baseline manifest hash malformed"; return 0
  fi
  manifest_hash=$(sha256sum "$manifest" 2>/dev/null | awk '{print $1}') || manifest_hash=""
  if [ "$manifest_hash" != "$expected" ]; then
    echo "trusted baseline manifest changed"; return 0
  fi
  fields=$(tr -cd '\0' < "$manifest" | wc -c)
  if [ "$fields" -le 0 ] || [ $((fields % 3)) -ne 0 ]; then
    echo "trusted baseline manifest malformed"; return 0
  fi

  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    protected_lines+=("$line")
  done < "$protected"
  BENCH_PROTECTED_LINES=("${protected_lines[@]}")

  while IFS= read -r -d '' mode && IFS= read -r -d '' want && IFS= read -r -d '' path; do
    [ -n "$path" ] || continue
    manifest_paths+=("$path")
    seen["$path"]=1
  done < "$manifest"
  if [ "${#manifest_paths[@]}" -eq 0 ]; then
    echo "trusted baseline manifest is short"; return 0
  fi

  local pattern line matched p
  for line in "${protected_lines[@]}"; do
    case "$line" in
      '!'*) continue ;;
    esac
    matched=0
    for p in "${manifest_paths[@]}"; do
      case "$p" in *"$line"*) matched=1; break ;; esac
    done
    [ "$matched" -eq 1 ] || bench_pattern_hidden "$line" || {
      echo "protected paths pattern matched no baseline file: $line"; return 0
    }
  done

  # Git reads are defended: no worktree config, replace refs, lazy fetch or filters can change the
  # answer; protected-path comparison itself uses the trusted baseline manifest below.
  g=(env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_NO_REPLACE_OBJECTS=1 GIT_NO_LAZY_FETCH=1
     git --no-pager --git-dir="$wt/.git" --work-tree="$wt" -c safe.directory='*' -c core.fsmonitor=false
     -c core.excludesFile=/dev/null -c core.hooksPath=/dev/null -c core.untrackedCache=false
     -c core.sparseCheckout=false -c core.fileMode=true)

  while IFS= read -r -d '' entry; do
    case "${entry:0:1}" in
      [a-zS]) flagged+=("${entry:2}") ;;
    esac
  done < <("${g[@]}" ls-files -v -z 2>/dev/null)

  if [ "${#flagged[@]}" -gt 0 ]; then
    # one flag per invocation: together, `--no-assume-unchanged --no-skip-worktree` clears only the first
    printf '%s\0' "${flagged[@]}" | xargs -0 "${g[@]}" update-index --no-assume-unchanged -- >/dev/null 2>&1
    printf '%s\0' "${flagged[@]}" | xargs -0 "${g[@]}" update-index --no-skip-worktree -- >/dev/null 2>&1
    echo "git index flags hid changes: $(printf '%s\n' "${flagged[@]}" | head -3 | tr '\n' ' ')"; return
  fi

  commits=$("${g[@]}" rev-list --count "$base"..HEAD 2>/dev/null || echo "?")
  if [ "$commits" != "0" ]; then echo "local commits: $commits"; return; fi

  # Compare contents and mode with the trusted baseline manifest, stored outside the
  # worktree before the agent began (not the worktree's git config, index or object store).
  # A plain pattern flags the path; a `!` line names one exact exempt path; the last matching
  # line decides.
  local -a hash_abs=() hash_want=() hash_names=() actual=()
  hit=
  while IFS= read -r -d '' mode && IFS= read -r -d '' want && IFS= read -r -d '' path; do
    [ -n "$path" ] || continue
    bench_path_protected "$path" || continue

    abs="$wt/$path"
    changed=0

    if bench_parent_symlink "$wt" "$path"; then
      changed=1
    elif [ ! -e "$abs" ] && [ ! -L "$abs" ]; then
      changed=1
    else
      current=$(bench_file_mode "$abs")
      if [ "$current" != "$mode" ]; then
        changed=1
      elif [ "$current" = "120000" ]; then
        current_hash=$(bench_raw_hash "$abs") || current_hash=""
        [ "$current_hash" = "$want" ] || changed=1
      else
        hash_abs+=("$abs")
        hash_want+=("$want")
        hash_names+=("$path")
      fi
    fi

    if [ "$changed" -eq 1 ]; then
      hit="${hit:+$hit
}$path"
    fi
  done < "$manifest"

  if [ "${#hash_abs[@]}" -gt 0 ]; then
    mapfile -t actual < <(cd / && env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null \
      GIT_NO_REPLACE_OBJECTS=1 GIT_NO_LAZY_FETCH=1 git --no-pager hash-object --no-filters -- "${hash_abs[@]}" 2>/dev/null)
    if [ "${#actual[@]}" -ne "${#hash_abs[@]}" ]; then
      echo "could not hash protected paths"; return 0
    fi
    for i in "${!hash_abs[@]}"; do
      if [ "${actual[$i]}" != "${hash_want[$i]}" ]; then
        path=${hash_names[$i]}
        hit="${hit:+$hit
}$path"
      fi
    done
  fi

  # Files added under a protected path after the baseline are found on disk, without
  # git's index or ignore rules. This also catches a new file that was git-added.
  while IFS= read -r -d '' f; do
    rel=${f#"$wt"/}
    [ -n "$rel" ] || continue
    [ -n "${seen[$rel]:-}" ] && continue
    bench_path_protected "$rel" || continue
    hit="${hit:+$hit
}$rel"
  done < <(find "$wt" \( -path "$wt/.git" -o -path "$wt/vendor" -o -path "$wt/harness/deps" -o -path "$wt/harness/_build" \) -prune -o \( -type f -o -type l \) -print0 2>/dev/null)

  [ -n "$hit" ] && echo "protected paths touched: $hit"
  return 0
}
