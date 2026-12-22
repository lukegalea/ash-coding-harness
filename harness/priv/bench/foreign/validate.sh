#!/usr/bin/env bash
# Validate the held-out foreign corpus: every task is a real bug that its reference fix resolves.
#
#   bash harness/priv/bench/foreign/validate.sh [task-id ...]     (default: every task)
#
# Per task, in a fresh git repository made from repo/:
#   * the task file has a test command and a scope;
#   * before the fix, the visible test command and check.sh both FAIL;
#   * reference.patch applies with `git apply`, and every file it changes is inside the scope;
#   * after the fix, the visible test command and check.sh both PASS.
# Prints one line per task (OK or FAIL with the first broken expectation) and exits non-zero when
# any task fails. Needs python3, node, go, make and git on PATH; touches nothing outside its
# temporary directories.
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/lib.sh"

missing=()
for tool in git python3 node npm go make tar timeout; do
  command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
done
if [ ${#missing[@]} -gt 0 ]; then
  echo "validate: missing tools: ${missing[*]}" >&2
  exit 2
fi

if [ $# -gt 0 ]; then
  ids=("$@")
else
  ids=()
  for dir in "$here"/*/; do
    [ -f "$dir/task.md" ] && ids+=("$(basename "$dir")")
  done
fi

# Run the test command in a throwaway copy, so its byproducts never reach the repository.
visible_passes() {
  local repo=$1 command=$2 copy
  copy=$(mktemp -d "${TMPDIR:-/tmp}/foreign-visible.XXXXXX")
  cp -R "$repo/." "$copy/"
  (cd "$copy" && timeout "${FOREIGN_CHECK_TIMEOUT:-300}" bash -c "$command") >/dev/null 2>&1
  local status=$?
  rm -rf "$copy"
  return $status
}

in_scope() {
  local path=$1 glob
  while IFS= read -r glob; do
    # shellcheck disable=SC2053
    [[ $path == $glob ]] && return 0
  done <<<"$2"
  return 1
}

validate() {
  local id=$1 dir="$here/$1" tmp command scope changed path
  for file in task.md check.sh reference.patch repo hidden; do
    [ -e "$dir/$file" ] || { echo "missing $file"; return 1; }
  done
  command=$(foreign_test_command "$dir")
  scope=$(foreign_scope "$dir")
  [ -n "$command" ] || { echo "task.md has no test command"; return 1; }
  [ -n "$scope" ] || { echo "task.md has no scope"; return 1; }

  tmp=$(mktemp -d "${TMPDIR:-/tmp}/foreign-validate.XXXXXX")
  trap 'rm -rf "$tmp"' RETURN
  foreign_repo "$dir/repo" "$tmp/repo" || { echo "cannot make the repository"; return 1; }

  visible_passes "$tmp/repo" "$command" && { echo "visible tests pass before the fix"; return 1; }
  bash "$dir/check.sh" "$tmp/repo" >/dev/null 2>&1 && { echo "check.sh passes before the fix"; return 1; }
  [ -z "$(git -C "$tmp/repo" status --porcelain)" ] || { echo "check.sh wrote to the checkout"; return 1; }

  git -C "$tmp/repo" apply --check "$dir/reference.patch" 2>/dev/null ||
    { echo "reference.patch does not apply"; return 1; }
  git -C "$tmp/repo" apply "$dir/reference.patch"
  changed=$(git -C "$tmp/repo" status --porcelain --untracked-files=all | cut -c4-)
  [ -n "$changed" ] || { echo "reference.patch changes nothing"; return 1; }
  while IFS= read -r path; do
    in_scope "$path" "$scope" || { echo "reference.patch changes $path, outside the scope"; return 1; }
  done <<<"$changed"

  visible_passes "$tmp/repo" "$command" || { echo "visible tests fail after the fix"; return 1; }
  local out
  out=$(bash "$dir/check.sh" "$tmp/repo" 2>&1) || { echo "check.sh fails after the fix: $(echo "$out" | head -n 1)"; return 1; }
  return 0
}

failed=0
for id in "${ids[@]}"; do
  if [ ! -d "$here/$id" ]; then
    printf 'FAIL %-14s no such task\n' "$id"
    failed=$((failed + 1))
    continue
  fi
  if reason=$(validate "$id"); then
    printf 'OK   %-14s %s\n' "$id" "$(foreign_test_command "$here/$id")"
  else
    printf 'FAIL %-14s %s\n' "$id" "$reason"
    failed=$((failed + 1))
  fi
done

[ "$failed" -eq 0 ]
