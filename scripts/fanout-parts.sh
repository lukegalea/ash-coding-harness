#!/usr/bin/env bash
# Fan a composite ticket out across its PARTS (direction note, #102): each part is an existing
# bench ticket with its own fixture, prompt, check and envelope, run as its own child mission in
# its own hidden, fixture-applied workspace. The children's diffs are then applied to a third
# workspace that carries the composite's fixture (every part's defect), and the composite's own
# checks run there: the parent's verdict is over the integrated tree, not over the children's.
#
#   HARNESS_MODEL_KEY=deepseek-v41-flash HARNESS_CLOUD_APPROVED=openrouter \
#     scripts/fanout-parts.sh c1-test-output-pair h3-suite-classifier h12-setup-error
#
# From the repo root, inside the devenv. Prints `PARTS ...` lines and a final
# `PARTS_RESULT children=<n>/<n> integrated=<pass|fail> ...`. A failed attempt keeps its workspaces.
set -uo pipefail

PARENT=${1:?composite ticket required}; shift
[ "$#" -ge 2 ] || { echo "REFUSE: at least two part tickets required"; exit 2; }
PARTS=("$@")
ROOT="$(git rev-parse --show-toplevel 2>/dev/null || echo /workspace)"
# shellcheck source=scripts/bench-lib.sh
source "$ROOT/scripts/bench-lib.sh"
MISSION="$ROOT/harness/missions/m1-ash-bench"
SUFFIXES=(a b c d)

ticket_key() { grep -oP "^$1:\s*\K.*" "$2" 2>/dev/null | head -1; }

setup_key() { # <suffix> -> the workspace path on stdout
  local key="fanout-$PARENT-$1" log="/tmp/fanout-$PARENT-$1-setup.log"
  (cd "$ROOT/harness" && HARNESS_MISSION_KEY="$key" HARNESS_WORKTREE_BUILD_MS=2400000 \
     HARNESS_MISSION_GOAL="Fan-out of $PARENT across its parts" \
     timeout 2500 mix run priv/p3/workspace_setup.exs > "$log" 2>&1) \
    || { echo "REFUSE: workspace setup failed for $key" >&2; tail -5 "$log" >&2; exit 2; }
  sed -nE 's/^WORKSPACE READY (.+)$/\1/p' "$log" | tail -1
}

# Fresh workspaces: a part's earlier edits must not leak into this attempt.
for s in "${SUFFIXES[@]:0:${#PARTS[@]}}" m; do
  (cd "$ROOT/harness" && HARNESS_MISSION_KEY="fanout-$PARENT-$s" timeout 600 mix run priv/p3/teardown.exs >/dev/null 2>&1) || true
done

declare -A WT
pids=()
for i in "${!PARTS[@]}"; do s=${SUFFIXES[$i]}; setup_key "$s" > "/tmp/fanout-$$-$s.path" & pids+=($!); done
setup_key m > "/tmp/fanout-$$-m.path" & pids+=($!)
rc=0; for p in "${pids[@]}"; do wait "$p" || rc=1; done
[ "$rc" = 0 ] || exit 2
for i in "${!PARTS[@]}"; do s=${SUFFIXES[$i]}; WT[$s]=$(cat "/tmp/fanout-$$-$s.path"); rm -f "/tmp/fanout-$$-$s.path"; done
WT[m]=$(cat "/tmp/fanout-$$-m.path"); rm -f "/tmp/fanout-$$-m.path"

apply_fixture() { # <worktree> <ticket id>
  local wt=$1 tf="$MISSION/tickets/$2.md" setup
  setup=$(ticket_key setup "$tf")
  if [ -n "$setup" ]; then
    git -C "$wt" apply "$MISSION/$setup" || { echo "REFUSE: fixture apply failed in $wt"; exit 2; }
  fi
  bench_hide_and_baseline "$wt" > /dev/null || { echo "REFUSE: bench-hide failed in $wt"; exit 2; }
}
for i in "${!PARTS[@]}"; do apply_fixture "${WT[${SUFFIXES[$i]}]}" "${PARTS[$i]}"; done
apply_fixture "${WT[m]}" "$PARENT"
for s in "${!WT[@]}"; do echo "PARTS_WORKSPACE $s ${WT[$s]} ready"; done

cd "$ROOT/harness"
mix run priv/bench/fanout_parts.exs "$PARENT" "${PARTS[@]}"
RC=$?
exit $RC
