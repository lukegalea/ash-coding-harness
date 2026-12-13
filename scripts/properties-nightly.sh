#!/usr/bin/env bash
# The property layer, deep and stateful (docs/design/test-suite/properties.md): every property of
# harness/test/properties at 500 examples under ExUnit's own seed, plus the stateful run machine
# (`@moduletag :nightly`, 500 command sequences, about a minute).
#
#   scripts/properties-nightly.sh [seed]
#
# Run it from a checkout inside the devenv. The seed is ExUnit's (printed first, "Randomized with
# seed N", and by every property as "[properties] <name>: seed=N max_runs=500"); pass one to replay a
# failure exactly. The gate runs the same properties at small max_runs under a FIXED seed and without
# the stateful one; this is where a new seed gets its chance. A red nightly is replayed by its seed
# before it is called anything (a failure prints the shrunk case).
#
# Uses its own database (`harness_test_properties`, or PGDATABASE_TEST), created and migrated here, so
# it never shares rows with a gate. Exit status is `mix test`'s.
set -uo pipefail
SEED="${1:-}"
cd "$(dirname "${BASH_SOURCE[0]}")/../harness"
export MIX_ENV=test PGDATABASE_TEST="${PGDATABASE_TEST:-harness_test_properties}" PGUSER="${PGUSER:-${DB_USER:-postgres}}"
createdb "$PGDATABASE_TEST" 2>/dev/null && echo "created $PGDATABASE_TEST"
mix ecto.migrate >/dev/null || { echo "migrate failed" >&2; exit 2; }
date -u +"TEST_START %FT%TZ"
# --include nightly: the stateful machine, and the deep setting of every property.
mix test --include nightly test/properties ${SEED:+--seed "$SEED"}
code=$?
echo "TEST_EXIT=$code"
date -u +"DONE %FT%TZ"
exit "$code"
