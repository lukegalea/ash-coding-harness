#!/usr/bin/env bash
# Judge-prompt clause A/B: run the bench twice — two self-check prompt
# variants — and record every judged outcome per variant, so the induction
# kernel ranks the variants on recorded evidence.
#
#   scripts/clause-ab.sh <mission-key> [limit]
#
# Env inherited by run_bench.exs applies (HARNESS_BENCH_TICKETS,
# HARNESS_CATALOGUE_ROOT, HARNESS_BENCH_MISSION, HARNESS_MODEL,
# HARNESS_LOCAL_URL, ...). Variant A is the prompt as written (all three
# clauses); variant B names its subset in CLAUSE_B (default "check_each").
#
# Needs what the bench needs: a migrated database, a reachable model serve
# at HARNESS_LOCAL_URL, and (in mission mode) the catalogue root. Evidence
# lands in $HARNESS_BENCH_RESULTS/clause-ab/{a,b}.jsonl; the report reads
# both files and proposes. Whole missions run to their own envelope, so
# give this far more wall time than a smoke.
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

echo "== arm A: the prompt as written"
export HARNESS_SELF_CHECK_CLAUSES="check_each,keep_working_or_finish,judged_by_hidden_checks"
export HARNESS_SELF_CHECK_EVIDENCE="$AB_DIR/a.jsonl"
export HARNESS_BENCH_STAMP="ab-a-$(date +%s)"
(cd "$ROOT" && devenv shell -- bash -c 'cd harness && mix run priv/bench/run_bench.exs')

echo "== arm B: $CLAUSE_B"
export HARNESS_SELF_CHECK_CLAUSES="$CLAUSE_B"
export HARNESS_SELF_CHECK_EVIDENCE="$AB_DIR/b.jsonl"
export HARNESS_BENCH_STAMP="ab-b-$(date +%s)"
(cd "$ROOT" && devenv shell -- bash -c 'cd harness && mix run priv/bench/run_bench.exs')

echo "== report: what the kernel ranks on the recorded evidence"
cat "$AB_DIR/a.jsonl" "$AB_DIR/b.jsonl" > "$AB_DIR/combined.jsonl"
export HARNESS_SELF_CHECK_EVIDENCE="$AB_DIR/combined.jsonl"
(cd "$ROOT" && devenv shell -- bash -c 'cd harness && mix run priv/bench/clause_ab_report.exs')
