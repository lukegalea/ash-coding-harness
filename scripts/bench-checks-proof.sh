#!/usr/bin/env bash
# Proof that a ticket's check is sound, with no model call. Run inside the app container.
#
#   bash scripts/bench-checks-proof.sh <pristine-root> <agent-worktree> [variants-dir] [ticket-id ...]
#
#   <pristine-root>   a compiled checkout that still has harness/missions (the evaluator and the
#                     mission checks run from here, as in the bench)
#   <agent-worktree>  a second, compiled worktree of the same commit: it is hidden and committed as
#                     the baseline exactly as the bench does, then patched per variant, then reset
#   variants-dir      optional: <prefix>.<variant>.patch files (e.g. f1.ref.patch,
#                     f1.nomigration.patch), kept OUTSIDE the repository: a reference solution
#                     must never sit where an agent can read it
#
# For each ticket and variant (the untouched baseline always, then every patch file) it prints the
# evaluator's verdict and what the mission's done-check records for the same worktree:
#   <ticket> <variant>: EVAL resolved=.. suite=.. detail=".." | MISSION ticket-check exit=.. | MISSION suite exit=..
# A sound check FAILS the baseline, PASSES the reference, and FAILS each near-miss; the evaluator and
# the mission agree.
set -uo pipefail
PRISTINE=${1:?pristine root}; AGENT=${2:?agent worktree}; VARIANTS=${3:-}
shift 3 2>/dev/null || shift $#
ROOT="$PRISTINE"
# shellcheck source=scripts/bench-lib.sh
source "$ROOT/scripts/bench-lib.sh"
MISSION="$PRISTINE/harness/missions/m1-ash-bench"
export PGUSER="${PGUSER:-${DB_USER:-postgres}}"
PRE=$(git -C "$AGENT" rev-parse HEAD)
tickets=("$@")
[ "${#tickets[@]}" -gt 0 ] || tickets=(f1-note-priority f2-note-archive f3-note-age f4-note-by-tag r1-note-policy)

# Back to the pre-fixture commit means back to the shared repository (the baseline is a standalone repo, bench-lib.sh).
reset_to() { [ "$1" = "$PRE" ] && bench_attach "$AGENT"; git -C "$AGENT" reset -q --hard "$1" && git -C "$AGENT" clean -fdq; }
# the driver's variables the agent can see; set here as the mission arm sets them
export HARNESS_CATALOGUE_ROOT="$PRISTINE/harness/missions"

for t in "${tickets[@]}"; do
  prefix=${t%%-*}
  reset_to "$PRE"
  setup=$(sed -nE 's/^setup:[[:space:]]*(.*)$/\1/p' "$MISSION/tickets/$t.md")
  [ -n "$setup" ] && git -C "$AGENT" apply "$MISSION/$setup"
  baseline_info=$(bench_hide_and_baseline "$AGENT") || { echo "$t: baseline failed"; continue; }
  base=$(printf '%s\n' "$baseline_info" | sed -n '1p')
  BENCH_MANIFEST_HASH=$(printf '%s\n' "$baseline_info" | sed -n '2p')
  BENCH_GITLINK_TEXT=$(printf '%s\n' "$baseline_info" | sed -n '3p')
  variants=(baseline)
  [ -n "$VARIANTS" ] && for f in "$VARIANTS/$prefix".*.patch; do [ -e "$f" ] && variants+=("$(basename "$f" .patch | sed "s/^$prefix\.//")"); done
  for v in "${variants[@]}"; do
    reset_to "$base"
    if [ "$v" != baseline ]; then
      git -C "$AGENT" apply "$VARIANTS/$prefix.$v.patch" || { echo "$t $v: patch does not apply"; continue; }
    fi
    # A variant's solution may add migrations. The agent migrates its own test database (it has to, to
    # run the tests it wrote); the evaluator's suite step and the mission's suite probe then run against
    # that database. Do the same here, or a correct reference that adds a migration fails its own tests.
    (cd "$AGENT/harness" && MIX_ENV=test mix ecto.migrate >/dev/null 2>&1)
    ev=$(cd "$PRISTINE/harness" && env -u HARNESS_CATALOGUE_ROOT timeout 1500 mix run priv/bench/evaluate.exs "$AGENT" "$MISSION" "$t" 2>/dev/null | grep '^EVAL ' | tail -1 | sed 's/^EVAL [^ ]* //')
    ms=$(cd "$PRISTINE/harness" && timeout 1500 mix run priv/bench/mission_checks.exs "$AGENT" "${t}" 2>/dev/null | grep '^MISSION ' | sed 's/^MISSION [^ ]* //' | tr '\n' ';')
    printf '%-20s %-14s EVAL %s | MISSION %s\n' "$t" "$v" "${ev:-<none>}" "${ms:-<none>}"
  done
done
reset_to "$PRE"
