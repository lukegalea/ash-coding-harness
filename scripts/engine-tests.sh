#!/usr/bin/env bash
# The engine layer (b) of the test suite: runs driven by the REAL Oban engine, stub model, every backstop off
# (docs/design/test-suite/engine.md). The gate runs only its two smoke tests; everything else is tagged :engine
# and is excluded from `mix test`. Use this on demand and nightly, inside the app container (the devenv):
#
#   scripts/engine-tests.sh                 the whole layer once (the smoke tests included)
#   scripts/engine-tests.sh --repeat 20     the whole layer 20 times on 20 printed seeds; stops at the FIRST red
#   scripts/engine-tests.sh <mix test args> extra arguments go to mix test (a file, --seed N, --trace)
#
# Equivalent by hand: `cd harness && MIX_ENV=test mix test --include engine test/engine`
# (`mix test --only engine` runs the tagged tests without the two untagged smoke tests).
#
# Hermetic by construction: its own database (`harness_test_engine`, or PGDATABASE_TEST), created and migrated
# here, so it never shares rows with a gate; no model is called (a scripted stub); nothing is read from the
# process environment except the database location. No test in this layer is retried and none is ever
# quarantined: a red run is a finding, and the printed seed + the failure's journal reproduce it.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../harness"
REPEAT=1
if [ "${1:-}" = "--repeat" ]; then REPEAT="${2:?--repeat needs a count}"; shift 2; fi
export MIX_ENV=test PGDATABASE_TEST="${PGDATABASE_TEST:-harness_test_engine}" PGUSER="${PGUSER:-${DB_USER:-postgres}}"
createdb "$PGDATABASE_TEST" 2>/dev/null && echo "created $PGDATABASE_TEST"
mix ecto.migrate >/dev/null || { echo "migrate failed" >&2; exit 2; }
TARGET="test/engine"
for a in "$@"; do case "$a" in *.exs*|test/*) TARGET="" ;; esac; done   # a file named on the command line replaces the directory
for i in $(seq 1 "$REPEAT"); do
  seed=$(( (RANDOM << 15 | RANDOM) % 1000000 ))
  echo "== engine layer, run $i of $REPEAT, seed $seed"
  start=$(date +%s)
  mix test --include engine --seed "$seed" "$@" $TARGET || {
    echo "== RED on run $i of $REPEAT (seed $seed): read the journal above; replay with: mix test --include engine --seed $seed test/engine" >&2
    exit 1
  }
  echo "== run $i green in $(( $(date +%s) - start )) s"
done
