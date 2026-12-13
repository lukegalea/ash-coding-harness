#!/usr/bin/env bash
# The chaos suite (docs/design/test-suite/chaos.md). Child BEAMs (:peer) run the real application
# against a database of their own and are killed at named kill points (Harness.Faults); a successor
# must carry the run to a terminal state. Tagged :chaos, excluded from `mix test` and the gate
# (test/test_helper.exs). Minutes, not seconds.
#
#   scripts/chaos.sh [--repeat N] [--only-tag TAG] [mix test args...]
#
#   --repeat N      run the whole suite N times and print the flake rate (pass/fail per run); the
#                   exit status is non-zero if any run failed. A failed run is a finding: this
#                   script never retries it.
#   --only-tag TAG  run the tests carrying TAG instead of every `:chaos` test, e.g.
#                   `point:mid_execute` (a second `--only` in the extra arguments is ADDED to
#                   `--only chaos`, not an intersection)
#
# Extra arguments go to `mix test` after `--only chaos`, e.g. a file or `--seed 42`. Run it from a
# checkout inside the devenv. Needs Postgres reachable as Harness.Repo is in the test environment
# (the suite creates and drops its own `harness_chaos_*` databases). Output lines `CHAOS point=...`
# carry the measured recovery times; the last line is `CHAOS_RESULT runs=... failed=...`.
set -uo pipefail

REPEAT=1; TAG=chaos
while [ $# -gt 0 ]; do
  case "$1" in
    --repeat) REPEAT="$2"; shift 2 ;;
    --only-tag) TAG="$2"; shift 2 ;;
    *) break ;;
  esac
done

cd "$(dirname "${BASH_SOURCE[0]}")/../harness"
export MIX_ENV=test

fail=0; pass=0; i=1
while [ "$i" -le "$REPEAT" ]; do
  echo "== chaos run $i/$REPEAT ($(date -u +%FT%TZ))"
  if mix test --only "$TAG" "$@"; then pass=$((pass+1)); else fail=$((fail+1)); fi
  i=$((i+1))
done
echo "CHAOS_RESULT runs=$REPEAT passed=$pass failed=$fail flake_rate=$fail/$REPEAT"
[ "$fail" -eq 0 ]
