#!/usr/bin/env bash
# Interleaved judge-prompt clause A/B: the paired design. For each ticket both
# variants run adjacently, each from a fresh workspace off current main, with
# the starting arm alternating by ticket (first ticket: A then B; second: B
# then A; ...). Adjacency inside a pair cancels the endpoint drift that
# invalidated the sequential crossover fire (docs/design/clause-ab.md).
#
#   scripts/clause-ab-interleaved.sh <mission-key> [limit]
#
# Env inherited by run_bench.exs applies (HARNESS_MODEL, HARNESS_LOCAL_URL, ...).
# Variant A is the prompt as written; variant B names its subset in CLAUSE_B
# (default "check_each", the adopted default).
#
# A three-call canary runs before every ticket: a failing endpoint aborts the
# fire rather than writing a pair whose two arms saw different endpoints.
# After every run a stall census is appended to census.jsonl beside the
# evidence, so a failure that is a stall reads differently from an answer.
#
# Needs what the bench needs: a migrated database, a reachable model serve at
# HARNESS_LOCAL_URL, and the mission's goal.txt. Evidence lands in
# $HARNESS_BENCH_RESULTS/clause-ab-interleaved/{a,b}.jsonl; the report ranks
# the variants and the paired readout prints each ticket's two outcomes.
set -euo pipefail

MISSION=${1:?usage: clause-ab-interleaved.sh <mission-key> [limit]}
LIMIT=${2:-}
CLAUSE_A="check_each,keep_working_or_finish,judged_by_hidden_checks"
CLAUSE_B=${CLAUSE_B:-check_each}

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RESULTS=${HARNESS_BENCH_RESULTS:-"$ROOT/harness/bench_results"}
AB_DIR="$RESULTS/clause-ab-interleaved"
mkdir -p "$AB_DIR"

TICKETS_DIR=${HARNESS_BENCH_TICKETS:-"$ROOT/harness/missions/$MISSION/tickets"}
GOAL=$(cat "$ROOT/harness/missions/$MISSION/goal.txt")

export HARNESS_MISSION_KEY="$MISSION"
export HARNESS_BENCH_MISSION=1
export HARNESS_BENCH_AGENT=${HARNESS_BENCH_AGENT:-coder-bench-wall}
export HARNESS_BENCH_TICKETS="$TICKETS_DIR"
export HARNESS_CATALOGUE_ROOT=${HARNESS_CATALOGUE_ROOT:-"$ROOT/harness/missions"}

tickets=$(cd "$TICKETS_DIR" && ls *.md | sed 's/\.md$//' | sort)
if [ -n "$LIMIT" ]; then
  tickets=$(printf '%s\n' "$tickets" | head -n "$LIMIT")
fi
if [ -z "$tickets" ]; then
  echo "no ticket files in $TICKETS_DIR"
  exit 1
fi

clauses_for () {
  case "$1" in
    a) echo "$CLAUSE_A" ;;
    b) echo "$CLAUSE_B" ;;
  esac
}

setup_workspace () {
  local tag=$1
  (cd "$ROOT" && HARNESS_MISSION_KEY="$MISSION" \
    devenv shell -- bash -c 'cd harness && mix run priv/p3/teardown.exs') \
    > "$AB_DIR/teardown-$tag.log" 2>&1 || true
  (cd "$ROOT" && HARNESS_MISSION_KEY="$MISSION" HARNESS_MISSION_GOAL="$GOAL" \
    HARNESS_MISSION_BASE="${HARNESS_MISSION_BASE:-main}" \
    devenv shell -- bash -c 'cd harness && mix run priv/p3/workspace_setup.exs') \
    > "$AB_DIR/setup-$tag.log" 2>&1
  grep -q 'WORKSPACE READY' "$AB_DIR/setup-$tag.log" || {
    echo "workspace_setup failed for $tag (see $AB_DIR/setup-$tag.log)"
    exit 1
  }
}

canary () {
  local tag=$1
  (cd "$ROOT" && devenv shell -- bash -c 'cd harness && mix run priv/bench/canary.exs') \
    > "$AB_DIR/canary-$tag.log" 2>&1 || {
    echo "endpoint canary failed before $tag (see $AB_DIR/canary-$tag.log)"
    echo "aborting: a pair must share one healthy endpoint"
    exit 1
  }
}

census () {
  local tag=$1 since=$2
  (cd "$ROOT" && HARNESS_BENCH_CENSUS_SINCE="$since" HARNESS_BENCH_CENSUS_TAG="$tag" \
    HARNESS_BENCH_CENSUS_PATH="$AB_DIR/census.jsonl" \
    devenv shell -- bash -c 'cd harness && mix run priv/bench/stall_census.exs') \
    > "$AB_DIR/census-$tag.log" 2>&1 || echo "stall census failed for $tag (see $AB_DIR/census-$tag.log)"
}

run_one () {
  local ticket=$1 arm=$2
  local tag="$ticket-$arm"
  echo "== $tag (clauses: $(clauses_for "$arm"))"
  canary "$tag"
  setup_workspace "$tag"
  local started
  started=$(date +%s)
  export HARNESS_BENCH_ONLY="$ticket"
  export HARNESS_SELF_CHECK_CLAUSES="$(clauses_for "$arm")"
  export HARNESS_SELF_CHECK_EVIDENCE="$AB_DIR/$arm.jsonl"
  export HARNESS_BENCH_STAMP="ab-$arm-$(date +%s)"
  (cd "$ROOT" && devenv shell -- bash -c 'cd harness && mix run priv/bench/run_bench.exs') \
    > "$AB_DIR/run-$tag.log" 2>&1
  census "$tag" "$started"
}

index=0
while IFS= read -r ticket; do
  index=$((index + 1))
  if [ $((index % 2)) -eq 1 ]; then
    run_one "$ticket" a
    run_one "$ticket" b
  else
    run_one "$ticket" b
    run_one "$ticket" a
  fi
done <<< "$tickets"

echo "== report: what the kernel ranks on the recorded evidence"
cat "$AB_DIR/a.jsonl" "$AB_DIR/b.jsonl" > "$AB_DIR/combined.jsonl"
export HARNESS_SELF_CHECK_EVIDENCE="$AB_DIR/combined.jsonl"
(cd "$ROOT" && devenv shell -- bash -c 'cd harness && mix run priv/bench/clause_ab_report.exs')

echo "== paired readout: each ticket's two outcomes"
(cd "$ROOT" && devenv shell -- bash -c 'cd harness && mix run priv/bench/clause_ab_paired.exs')
