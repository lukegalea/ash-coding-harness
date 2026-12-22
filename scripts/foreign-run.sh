#!/usr/bin/env bash
# Run the held-out foreign corpus (harness/priv/bench/foreign) through a running harness and record
# whether each task was resolved. Held out: read docs/design/foreign-corpus.md before using a result.
#
#   scripts/foreign-run.sh [task-id ...]        (default: every task in the corpus)
#
# Needs a runtime someone already started with `bin/harness serve`, and jq. This script never starts
# a runtime, never sets the model, and never touches the database: it only calls bin/harness verbs.
#
# Per task:
#   1. a fresh git repository in a temporary directory, made from the task's repo/;
#   2. `bin/harness submit task.md --repo <that repository>`;
#   3. `bin/harness status` with a growing delay (30 s, 60 s, 2 min, then 5 min), until `blocked_on`
#      is not `none` or the run is terminal (completed, failed, cancelled), or FOREIGN_POLL_LIMIT
#      seconds have passed;
#   4. a run waiting in review, or completed with its checks met, is accepted with the digest `diff`
#      returned, which commits the diff to the task's branch;
#   5. check.sh runs on a checkout of that branch: `resolved` is true only when it exits 0. A run that
#      was not accepted is not resolved;
#   6. one row is appended to acceptance/ab/foreign-<date>.tsv:
#      id, resolved, status, blocked_on, tool_calls, prompt_tokens, error_code;
#   7. a terminal run is released (its checkout removed). A run still waiting (approval, limit, a
#      poll that ran out) is left as it is for a person, and its run id is printed.
#
# Environment: FOREIGN_POLL_LIMIT (seconds per task, default 3000: the task envelope's deadline is
# 2700), FOREIGN_OUT (the TSV path), FOREIGN_WORK (where the temporary repositories go).
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CORPUS="$ROOT/harness/priv/bench/foreign"
HARNESS="$ROOT/bin/harness"
# shellcheck source=../harness/priv/bench/foreign/lib.sh
. "$CORPUS/lib.sh"

POLL_LIMIT=${FOREIGN_POLL_LIMIT:-3000}
OUT=${FOREIGN_OUT:-"$ROOT/acceptance/ab/foreign-$(date +%F).tsv"}
DELAYS=(30 60 120 300)

command -v jq >/dev/null 2>&1 || { echo "foreign-run: jq is required" >&2; exit 2; }

if [ $# -gt 0 ]; then
  ids=("$@")
else
  ids=()
  for dir in "$CORPUS"/*/; do
    [ -f "$dir/task.md" ] && ids+=("$(basename "$dir")")
  done
fi
for id in "${ids[@]}"; do
  [ -f "$CORPUS/$id/task.md" ] || { echo "foreign-run: no task $id in $CORPUS" >&2; exit 2; }
done

WORK=${FOREIGN_WORK:-$(mktemp -d "${TMPDIR:-/tmp}/foreign-run.XXXXXX")}
mkdir -p "$WORK" "$(dirname "$OUT")"
[ -s "$OUT" ] || printf 'id\tresolved\tstatus\tblocked_on\ttool_calls\tprompt_tokens\terror_code\n' >"$OUT"

# One TSV row; tabs and newlines inside a field become spaces.
row() {
  local fields=() field
  for field in "$@"; do
    fields+=("$(printf '%s' "$field" | tr '\t\r\n' '   ')")
  done
  (IFS=$'\t' && printf '%s\n' "${fields[*]}") >>"$OUT"
  (IFS=$'\t' && printf 'foreign-run: %s\n' "${fields[*]}") >&2
}

# A field of a JSON answer, or "" when it is missing, null or not JSON.
field() { jq -r "$1 // empty" 2>/dev/null <<<"$2"; }

terminal() { [ "$1" = completed ] || [ "$1" = failed ] || [ "$1" = cancelled ]; }

left_waiting=0

run_task() {
  local id=$1 dir="$CORPUS/$1" repo="$WORK/$1/repo" answer run_id branch
  local status="" blocked="" poll_error="" deadline attempt=0 delay remaining
  local accepted=false resolved=false digest tool_calls tokens error_code

  rm -rf "${WORK:?}/$id"
  if ! foreign_repo "$dir/repo" "$repo" >/dev/null 2>&1; then
    row "$id" false setup_failed none "" "" "cannot make the repository"
    return
  fi

  if ! answer=$("$HARNESS" submit "$dir/task.md" --repo "$repo"); then
    local refusal
    refusal=$(field .error "$answer")
    row "$id" false refused none "" "" "${refusal:-submit failed}"
    return
  fi
  run_id=$(field .run_id "$answer")
  branch=$(field .branch "$answer")
  echo "foreign-run: $id is run $run_id on branch $branch" >&2

  deadline=$((SECONDS + POLL_LIMIT))
  while :; do
    if answer=$("$HARNESS" status "$run_id"); then
      poll_error=""
      status=$(field .status "$answer")
      blocked=$(field .blocked_on "$answer")
      if [ "$blocked" != none ] || terminal "$status"; then break; fi
    else
      poll_error="status: $(field .error "$answer")"
    fi
    remaining=$((deadline - SECONDS))
    if [ "$remaining" -le 0 ]; then
      poll_error=${poll_error:-poll_timeout}
      break
    fi
    delay=${DELAYS[$attempt]:-300}
    attempt=$((attempt + 1))
    sleep $((delay < remaining ? delay : remaining))
  done

  if [ -z "$poll_error" ] && { [ "$blocked" = review ] || [ "$status" = completed ]; }; then
    if answer=$("$HARNESS" diff "$run_id") && digest=$(field .digest "$answer") && [ -n "$digest" ] &&
      answer=$("$HARNESS" accept "$run_id" --digest "$digest" \
        --note "foreign corpus: accepted for the resolution check"); then
      accepted=true
    else
      echo "foreign-run: $id could not be accepted: $(field .error "$answer")" >&2
    fi
  fi

  if [ "$accepted" = true ] &&
    git -C "$repo" worktree add -q --detach "$WORK/$id/check" "$branch" >/dev/null 2>&1; then
    if bash "$dir/check.sh" "$WORK/$id/check" >"$WORK/$id/check.log" 2>&1; then
      resolved=true
    fi
  fi

  # Read the run again: an acceptance completes a run that waited in review.
  if answer=$("$HARNESS" status "$run_id"); then
    status=$(field .status "$answer")
    blocked=$(field .blocked_on "$answer")
    tool_calls=$(field .tool_calls "$answer")
    error_code=$(field .error_code "$answer")
  else
    tool_calls=""
    error_code=""
  fi
  tokens=""
  if answer=$("$HARNESS" verdict "$run_id"); then
    tokens=$(field .cost.tokens "$answer")
  fi

  row "$id" "$resolved" "${status:-unknown}" "${blocked:-unknown}" "$tool_calls" "$tokens" \
    "${error_code:-$poll_error}"

  if terminal "$status"; then
    "$HARNESS" release "$run_id" >/dev/null 2>&1 ||
      echo "foreign-run: $id: release of $run_id failed; its checkout stays" >&2
  else
    left_waiting=$((left_waiting + 1))
    echo "foreign-run: $id: run $run_id left $status (blocked_on $blocked) for a person" >&2
  fi
}

for id in "${ids[@]}"; do
  run_task "$id"
done

if [ "$left_waiting" -eq 0 ] && [ -z "${FOREIGN_WORK:-}" ]; then
  rm -rf "$WORK"
else
  echo "foreign-run: temporary repositories kept in $WORK" >&2
fi
echo "foreign-run: rows appended to $OUT" >&2
