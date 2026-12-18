# Fan-out one bench ticket across child missions (Direction v2, delegation option A:
# the first real-ticket run). One parent catalogue item's criteria split into two
# subsets; each child is a full run under its own mission, on its own hidden,
# fixture-applied workspace:
#
#   child answer-check : AC-answer + AC-check  (the answer names the fix; the hidden check passes)
#   child suite-scope  : AC-suite + AC-scope   (the suite passes; only application code changed)
#
#   scripts/fanout-ticket.sh <ticket>
#   HARNESS_MODEL_KEY=deepseek-v41-flash HARNESS_CLOUD_APPROVED=openrouter \
#     scripts/fanout-ticket.sh h11-clause-dedupe
#
# From the repo root, inside the devenv. One driver at a time (no lock here: the
# bench's H1 scan is bench-ab's). The model environment is the caller's. The done-condition
# is the judge — no evaluator, no judge cascade: each child's verdict is its mission's.
# Prints `FANOUT ...` lines and a final `FANOUT_RESULT verdict=<folded> passing=x/y`;
# the exit status is the fan-out script's.
set -uo pipefail

TICKET=${1:?ticket required}
MODE=${2:-fanout}   # `solo`: one child, every criterion, the whole envelope (the baseline)
ROOT="$(git rev-parse --show-toplevel 2>/dev/null || echo /workspace)"
# shellcheck source=scripts/bench-lib.sh
source "$ROOT/scripts/bench-lib.sh"
MISSION="$ROOT/harness/missions/m1-ash-bench"

ticket_key() { grep -oP "^$1:\s*\K.*" "$2" 2>/dev/null | head -1; }

setup_key() { # <suffix> -> the workspace path on stdout
  local key="fanout-$TICKET-$1" log="/tmp/fanout-$TICKET-$1-setup.log"
  # A fresh worktree compiles every dependency; on a loaded box that alone has measured
  # past 15 minutes (twice on 2026-12-16). The two setups run in PARALLEL: serial
  # compiles double the wall for no benefit. HARNESS_WORKTREE_BUILD_MS (below) and this
  # outer timeout move together; 2400 s here, 40 min there.
  (cd "$ROOT/harness" && HARNESS_MISSION_KEY="$key" \
     HARNESS_WORKTREE_BUILD_MS=2400000 \
     HARNESS_MISSION_GOAL="Fan-out of $TICKET: criteria subsets as child missions" \
     timeout 2500 mix run priv/p3/workspace_setup.exs > "$log" 2>&1) \
    || { echo "REFUSE: workspace setup failed for $key (tail of $log):"; tail -5 "$log"; exit 2; }
  sed -nE 's/^WORKSPACE READY (.+)$/\1/p' "$log" | tail -1
}

setup_key a > /tmp/fanout-$$-a.path & PA=$!
if [ "$MODE" = solo ]; then
  PB=; RB=0; : > /tmp/fanout-$$-b.path
else
  setup_key b > /tmp/fanout-$$-b.path & PB=$!
fi
wait $PA; RA=$?; [ -z "$PB" ] || { wait $PB; RB=$?; }
[ "$RA" = 0 ] && [ "$RB" = 0 ] || exit 2
WT_A=$(cat /tmp/fanout-$$-a.path)
WT_B=$(cat /tmp/fanout-$$-b.path)
rm -f /tmp/fanout-$$-a.path /tmp/fanout-$$-b.path

# Teardown only on a green fan-out: a failed attempt keeps its READY workspaces so a
# re-run reuses them instead of paying the fresh-worktree compile again. Manual
# teardown after a failure you are not retrying:
#   HARNESS_MISSION_KEY=fanout-<ticket>-a mix run priv/p3/teardown.exs   (and -b)
teardown() {
  [ "${1:-0}" = 0 ] || return 0

  for suffix in a b; do
    [ "$suffix" = a ] || [ "$MODE" != solo ] || continue
    (cd "$ROOT/harness" && HARNESS_MISSION_KEY="fanout-$TICKET-$suffix" \
       timeout 600 mix run priv/p3/teardown.exs > "/tmp/fanout-$TICKET-$suffix-teardown.log" 2>&1) || true
  done
}
trap 'teardown "${RC:-1}"' EXIT

# The fixture and the hide, per worktree, as the bench's harness arm does: the agent
# sees a standalone repository whose one commit is the post-fixture tree, no bench
# files, no history.
for wt in "$WT_A" ${WT_B:+"$WT_B"}; do
  setup=$(ticket_key setup "$MISSION/tickets/$TICKET.md")
  if [ -n "$setup" ]; then
    # Idempotent: a reused workspace's standalone commit already carries the fixture
    # (`--reverse --check` succeeds on an applied patch).
    if git -C "$wt" apply --check "$MISSION/$setup" 2>/dev/null; then
      git -C "$wt" apply "$MISSION/$setup"
    elif git -C "$wt" apply --reverse --check "$MISSION/$setup" 2>/dev/null; then
      : # already applied by a previous attempt
    else
      echo "REFUSE: fixture apply failed in $wt"; exit 2
    fi
  fi

  bench_hide_and_baseline "$wt" > /dev/null || { echo "REFUSE: bench-hide failed in $wt"; exit 2; }
  echo "FANOUT_WORKSPACE $wt ready"
done

cd "$ROOT/harness"
mix run priv/bench/fanout_ticket.exs "$TICKET" ${MODE#fanout}
RC=$?
exit $RC
