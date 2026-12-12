#!/usr/bin/env bash
# Judge-prompt clause A/B: run the bench twice — two self-check prompt
# variants — and record every judged outcome per variant, so the induction
# kernel ranks the variants on recorded evidence.
#
#   scripts/clause-ab.sh <mission-key> [limit]
#
# Env inherited by run_bench.exs applies (HARNESS_MODEL, HARNESS_LOCAL_URL, ...).
# Variant A is the prompt as written (all three clauses); variant B names its
# subset in CLAUSE_B (default "check_each").
#
# The A/B only exists in mission mode: the self-check turn whose clauses this
# varies is sent by the done-condition, and that only runs on a mission. This
# script therefore sets mission mode, the catalogue root and the tickets dir
# itself, and starts each arm on a fresh workspace off current main - a reused
# worktree runs the agent against old code, and an old done-condition records
# evidence through the ambient environment (2026-12-12).
#
# Needs what the bench needs: a migrated database, a reachable model serve
# at HARNESS_LOCAL_URL, and the mission's goal.txt. Evidence lands in
# $HARNESS_BENCH_RESULTS/clause-ab/{a,b}.jsonl; the report reads both files
# and proposes. Whole missions run to their own envelope, so give this far
# more wall time than a smoke.
set -euo pipefail
MISSION=${1:?usage: clause-ab.sh <mission-key> [limit]}
LIMIT=${2:-}
CLAUSE_B=${CLAUSE_B:-check_each}
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RESULTS=${HARNESS_BENCH_RESULTS:-"$ROOT/harness/bench_results"}
AB_DIR="$RESULTS/clause-ab"
mkdir -p "$AB_DIR"

export HARNESS_MISSION_KEY="$MISSION"
[ -n "$LIMIT" ] && export HARNESS_BENCH_LIMIT="$LIMIT"
export HARNESS_BENCH_MISSION=1
export HARNESS_BENCH_AGENT="${HARNESS_BENCH_AGENT:-coder-bench-wall}"
export HARNESS_BENCH_TICKETS="${HARNESS_BENCH_TICKETS:-$ROOT/harness/missions/$MISSION/tickets}"
export HARNESS_CATALOGUE_ROOT="${HARNESS_CATALOGUE_ROOT:-$ROOT/harness/missions}"
GOAL=$(cat "$ROOT/harness/missions/$MISSION/goal.txt")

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
    echo "workspace_setup failed for arm $tag (see $AB_DIR/setup-$tag.log)"
    exit 1
  }
}

run_arm () {
  local arm=$1 clauses=$2
  setup_workspace "$arm"
  export HARNESS_SELF_CHECK_CLAUSES="$clauses"
  export HARNESS_SELF_CHECK_EVIDENCE="$AB_DIR/$arm.jsonl"
  export HARNESS_BENCH_STAMP="ab-$arm-$(date +%s)"
  (cd "$ROOT" && devenv shell -- bash -c 'cd harness && mix run priv/bench/run_bench.exs')
}

echo "== arm A: the prompt as written"
run_arm a "check_each,keep_working_or_finish,judged_by_hidden_checks"
echo "== arm B: $CLAUSE_B"
run_arm b "$CLAUSE_B"
echo "== report: what the kernel ranks on the recorded evidence"
cat "$AB_DIR/a.jsonl" "$AB_DIR/b.jsonl" > "$AB_DIR/combined.jsonl"
export HARNESS_SELF_CHECK_EVIDENCE="$AB_DIR/combined.jsonl"
(cd "$ROOT" && devenv shell -- bash -c 'cd harness && mix run priv/bench/clause_ab_report.exs')
