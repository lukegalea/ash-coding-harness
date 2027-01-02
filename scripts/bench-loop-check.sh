#!/usr/bin/env bash
# Exercise the real bench-ab driver loop with command stubs: no model, no database,
# no worktree content from the host. CI runs this so launch/env/link/cleanup
# regressions in the driver show up before a benchmark fire does.
set -uo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && git rev-parse --show-toplevel)
if ! S=$(mktemp -d "${TMPDIR:-/tmp}/bench-loop-XXXXXX"); then
  echo "BENCH LOOP FAIL: mktemp -d failed" >&2
  exit 1
fi
[ -z "${BENCH_LOOP_KEEP:-}" ] || echo "scratch: $S"
DAEMON_PID_FILE="$S/daemon.pid"
DAEMON_LOG_FILE="$S/daemon.log"
export BENCH_DAEMON_PID="$DAEMON_PID_FILE"
export BENCH_DAEMON_LOG="$DAEMON_LOG_FILE"
cleanup() {
  if [ -s "$DAEMON_PID_FILE" ]; then
    kill "$(cat "$DAEMON_PID_FILE" 2>/dev/null)" 2>/dev/null || true
  fi
  [ -n "${BENCH_LOOP_KEEP:-}" ] || rm -rf "$S"
}
trap cleanup EXIT

fail() { echo "BENCH LOOP FAIL: $*" >&2; exit 1; }

mkdir -p "$S/stub" "$S/prof/ash-smoke/agent" "$S/gl"
printf 'providers:\n  smoke:\n    models:\n      - id: m\n        contextWindow: 1000\n        maxTokens: 100\n' > "$S/prof/ash-smoke/agent/models.yml"
printf 'retry:\n  enabled: true\n' > "$S/prof/ash-smoke/agent/config.yml"

cat > "$S/stub/mix" <<'STUB'
#!/usr/bin/env bash
a="$*"
printf 'mix [%s] %s\n' "$PWD" "$a" | sed "s#$LOOPROOT##g" >> "$CALLS"
agent() {
  echo "# work" >> lib/harness/note.ex
  mkdir -p tmp/x/docs
  echo s > tmp/x/docs/scratch.md
  [ -z "${AGENT_EXTRA:-}" ] || bash -c "$AGENT_EXTRA"
}
case "$a" in
  "ash_agent.serve"*)
    if [ -n "${BENCH_DAEMON_PID:-}" ] && [ -s "$BENCH_DAEMON_PID" ] &&
       [ "$(cat "$BENCH_DAEMON_PID" 2>/dev/null)" = "$$" ]; then
      echo "DAEMON PIDFILE OK $BENCH_DAEMON_PID" >> "$CALLS"
    else
      echo "DAEMON PIDFILE BAD ${BENCH_DAEMON_PID:-unset}" >> "$CALLS"
    fi
    exec sleep 120
    ;;
  "run priv/p3/workspace_setup.exs")
    wt="$LOOPROOT/worktrees/${HARNESS_MISSION_KEY}-1"
    mkdir -p "$(dirname "$wt")"
    git -C "$LOOPROOT" worktree add -q -B "ws-$(basename "$wt")" "$wt" main >&2 || exit 1
    echo "WORKSPACE READY $wt"
    ;;
  "run priv/p3/teardown.exs")
    wt="$LOOPROOT/worktrees/${HARNESS_MISSION_KEY}-1"
    if [ -d "$wt" ] && git -C "$LOOPROOT" worktree remove --force "$wt" >/dev/null 2>&1; then
      echo "TEARDOWN ok $(basename "$wt")" >> "$CALLS"
    elif [ -d "$wt" ]; then
      echo "TEARDOWN FAILED $(basename "$wt")" >> "$CALLS"
    fi
    exit 0
    ;;
  "run -e "*)
    mkdir -p "$(dirname "$AB_WT")"
    git -C "$AB_ROOT" worktree add -q -B "ws-$(basename "$AB_WT")" "$AB_WT" main >&2 || exit 1
    ;;
  *run_bench.exs|*sp-inject.exs)
    env | grep -E '^(HARNESS_|PGDATABASE)' | sort | sed "s#$LOOPROOT#R#g; s/BASELINE=.*/BASELINE=x/" > "$ENVOUT"
    cp "$ENVOUT" "$ENVOUT.${HARNESS_MISSION_KEY:-arm}"
    [ -n "${CRASH:-}" ] && { echo "** (RuntimeError) boom" >&2; exit 1; }
    echo out-line
    echo err-line >&2
    agent
    printf '2027-01-02\tm\th\t%s\tcompleted\ttrue\t3\t10/5\t100\t4\tx\tna\t0\n' "$HARNESS_BENCH_ONLY" \
      > "$HARNESS_BENCH_RESULTS/2027-01-02-$HARNESS_MODEL.tsv"
    exit "${AGENT_RC:-0}"
    ;;
  test|test\ *)
    echo "Result: 1 passed"
    ;;
  *evaluate.exs*)
    if [ -n "${RESTORE_PROTECTED:-}" ] && [ -n "${3:-}" ]; then
      git -C "$3" checkout -- AGENTS.md 2>/dev/null || true
    fi
    echo "EVAL $5 resolved=true suite=pass detail=\"stub\""
    ;;
esac
exit 0
STUB

cat > "$S/stub/omp" <<'STUB'
#!/usr/bin/env bash
{
  echo "### cwd $PWD"
  echo "db $PGDATABASE"
  for x in "$@"; do printf 'arg %s\n' "${x:0:90}"; done
} | sed "s#$LOOPROOT#R#g" >> "$ENVOUT"
echo "# work" >> lib/harness/note.ex
mkdir -p tmp/x/docs
echo s > tmp/x/docs/scratch.md
[ -z "${AGENT_EXTRA:-}" ] || bash -c "$AGENT_EXTRA"
echo '{"type":"tool_execution_start"}'
echo '{"type":"message_end","message":{"usage":{"input":10,"output":5}}}'
echo err-line >&2
exit "${AGENT_RC:-0}"
STUB

cat > "$S/stub/curl" <<'STUB'
#!/bin/sh
[ -s "$BENCH_DAEMON_PID" ] && kill -0 "$(cat "$BENCH_DAEMON_PID")" 2>/dev/null
STUB

for name in createdb dropdb psql; do
  cat > "$S/stub/$name" <<STUB
#!/bin/sh
echo "$name \$*" >> "\$CALLS"
STUB
done
chmod +x "$S/stub/mix" "$S/stub/omp" "$S/stub/curl" "$S/stub/createdb" "$S/stub/dropdb" "$S/stub/psql"

LOOPROOT="$S/repo"
git clone --quiet --shared --no-tags "$REPO" "$LOOPROOT" || fail "clone"
git -C "$LOOPROOT" checkout -q -B main HEAD
# Use the working tree's bench scripts and protected list so a local run tests
# what is being edited, not only the last commit.
cp -a "$REPO/scripts/." "$LOOPROOT/scripts/"
cp "$REPO/harness/missions/m1-ash-bench/protected-paths.txt" "$LOOPROOT/harness/missions/m1-ash-bench/protected-paths.txt"
git -C "$LOOPROOT" add -A >/dev/null 2>&1 || true
git -C "$LOOPROOT" -c user.name=loop -c user.email=loop@localhost commit -qm "loop working tree" >/dev/null 2>&1 || true
mkdir -p "$LOOPROOT/worktrees"
# Run the driver from outside the clone's name so H1's pattern does not see its parent.
cp "$LOOPROOT/scripts/bench-ab.sh" "$S/driver.sh"

CALLS="$S/calls"; ENVOUT="$S/envout"
run_case() { # <label> <rep> <arms> [VAR=VALUE ...]
  local label=$1 rep=$2 arms=$3; shift 3
  : > "$CALLS"; : > "$ENVOUT"; rm -f "$ENVOUT".* "$DAEMON_PID_FILE" "$DAEMON_LOG_FILE"
  (
    cd "$LOOPROOT" || exit 99
    export LOOPROOT CALLS ENVOUT BENCH_GITLINK_DIR="$S/gl-$label"
    export PATH="$S/stub:$PATH"
    export AB_OMP_PROFILES_DIR="$S/prof" AB_OMP_PROFILE=ash-smoke AB_OMP_MODEL=smoke/m
    export OMP_BIN="$S/stub/omp"
    export BENCH_DAEMON_PID="$DAEMON_PID_FILE" BENCH_DAEMON_LOG="$DAEMON_LOG_FILE"
    unset HARNESS_MODEL HARNESS_MODEL_KEY
    env AB_TICKETS=f1-note-priority "$@" timeout 150 bash "$S/driver.sh" "$rep" "$arms" \
      > "$S/$label.out" 2> "$S/$label.err"
  )
  RC=$?
  local expected=${EXPECT_RC:-0}
  [ "$RC" -eq "$expected" ] || { echo "--- $label.err"; cat "$S/$label.err"; echo "--- $label.out"; tail -40 "$S/$label.out"; fail "$label exit $RC (expected $expected)"; }
}

rows_in() { grep -c $'^ROW\t' "$1" 2>/dev/null || true; }
check_clean() {
  local label=$1
  local left
  left=$(find "$LOOPROOT/worktrees" -mindepth 1 -maxdepth 1 2>/dev/null | head -1)
  [ -z "$left" ] || fail "$label left worktree: $left"
  [ ! -e "$DAEMON_PID_FILE" ] || fail "$label left daemon pidfile"
  ! grep -q 'TEARDOWN FAILED' "$CALLS" || fail "$label teardown failed"
  ! grep -q 'DAEMON PIDFILE BAD' "$CALLS" || fail "$label did not use the given daemon pid path"
  if grep -q 'ash_agent.serve' "$CALLS"; then
    grep -qF "DAEMON PIDFILE OK $DAEMON_PID_FILE" "$CALLS" ||
      fail "$label did not log the given daemon pid path ($DAEMON_PID_FILE)"
  fi
}

# 1. harness, harness-shell in sequence, with a variant: ARM_ENV must be applied after
# fixed HARNESS_* values; stderr must land in the run log.
run_case harness-seq 1 "harness~cap,harness-shell" "AB_ENV_cap=HARNESS_MODEL_KEY=variant-model HARNESS_NO_INTROSPECT=1"
[ "$(rows_in "$S/harness-seq.out")" -eq 2 ] || fail "harness seq rows"
grep -q $'\tharness~cap\t.*\tcompleted\t' "$S/harness-seq.out" || fail "harness~cap row"
grep -q $'\tharness-shell\t.*\tcompleted\t' "$S/harness-seq.out" || fail "harness-shell row"
grep -Rqs 'HARNESS_NO_INTROSPECT=1' "$ENVOUT".* || fail "variant env HARNESS_NO_INTROSPECT ignored"
grep -Rqs 'HARNESS_MODEL=variant-model' "$ENVOUT".* || fail "variant env HARNESS_MODEL ignored"
grep -Rqs 'HARNESS_ACTION_CATALOG=1' "$ENVOUT".* || fail "variant lost fixed catalog env"
grep -Rqs 'HARNESS_ACTION_CATALOG=0' "$ENVOUT".* || fail "harness-shell catalog env"
grep -Rqs 'err-line' "$LOOPROOT/acceptance/ab/scratch"/run-r1-*.log || fail "harness stderr not in run log"
grep -q 'mix \[/worktrees/.*/harness\] .*run' "$CALLS" || fail "harness launch cwd"
check_clean harness-seq

# 2. omp-plain, omp-wb in sequence: both rows, right tool args, no leftovers.
run_case omp-seq 2 "omp-plain,omp-wb"
[ "$(rows_in "$S/omp-seq.out")" -eq 2 ] || fail "omp seq rows"
grep -q $'\tomp-plain\t.*\tcompleted\t' "$S/omp-seq.out" || fail "omp-plain row"
grep -q $'\tomp-wb\t.*\tcompleted\t' "$S/omp-seq.out" || fail "omp-wb row"
grep -q 'arg --no-tools' "$ENVOUT" || fail "omp-plain args"
grep -q 'arg -e' "$ENVOUT" || fail "omp-wb args"
grep -q 'ash_inspect,ash_edit,ex_doctor,ex_check' "$ENVOUT" || fail "omp-wb tools"
grep -q '^### cwd R/worktrees/.*/harness$' "$ENVOUT" || fail "omp launch cwd"
grep -q '^createdb ' "$CALLS" || fail "omp db create"
grep -q '^dropdb ' "$CALLS" || fail "omp db drop"
check_clean omp-seq

# 3. one interleaved pair of harness arms: each arm gets its own worktree link and row.
run_case interleave 3 "harness,harness-shell" AB_INTERLEAVE=1
[ "$(rows_in "$S/interleave.out")" -eq 2 ] || fail "interleaved rows"
grep -q $'\tharness\t.*\tcompleted\t' "$S/interleave.out" || fail "interleaved harness row"
grep -q $'\tharness-shell\t.*\tcompleted\t' "$S/interleave.out" || fail "interleaved harness-shell row"
[ "$(grep -c 'TEARDOWN ok' "$CALLS")" -eq 2 ] || fail "interleaved teardown count"
check_clean interleave

# 4. a crashing agent writes crashed rows, keeps no worktrees, and clears both workspaces.
run_case crash 4 "harness,harness-shell" CRASH=1
[ "$(rows_in "$S/crash.out")" -eq 2 ] || fail "crash rows"
[ "$(grep -c $'\tcrashed\t' "$S/crash.out")" -eq 2 ] || fail "crash status"
[ "$(grep -c 'TEARDOWN ok' "$CALLS")" -eq 2 ] || fail "crash teardown count"
check_clean crash

# 5. bench_attach refuses a gitfile that does not point into this repository's worktrees.
mkdir -p "$S/rogue"
printf 'gitdir: /tmp/not-our-worktrees\n' > "$S/rogue/.git"
if ROOT="$LOOPROOT" BENCH_GITLINK_DIR="$S/gl-rogue" bash -c '
  source "$1/scripts/bench-lib.sh"
  bench_attach "$2" >/dev/null 2>&1
' _ "$LOOPROOT" "$S/rogue"; then
  fail "rogue gitdir accepted"
fi

# 6. bench-baseline-suite: two tickets through the real hide/attach path; the
# second ticket must still find the shared repository after the first hid the
# worktree, and the link must be back at the end.
WT="$LOOPROOT/worktrees/baseline-wt"
rm -rf "$WT"
git -C "$LOOPROOT" worktree add -q -B ws-baseline "$WT" main || fail "baseline worktree"
# Work from the working tree's bench scripts (as the driver copy above does).
cp -a "$REPO/scripts/." "$WT/scripts/"
cp "$REPO/harness/missions/m1-ash-bench/protected-paths.txt" "$WT/harness/missions/m1-ash-bench/protected-paths.txt"
rm -f "$DAEMON_PID_FILE" "$DAEMON_LOG_FILE"
(
  cd "$LOOPROOT" || exit 99
  export LOOPROOT CALLS ENVOUT BENCH_GITLINK_DIR="$S/gl-baseline" BENCH_ROOT="$WT"
  export PATH="$S/stub:$PATH"
  export BENCH_DAEMON_PID="$DAEMON_PID_FILE" BENCH_DAEMON_LOG="$DAEMON_LOG_FILE"
  timeout 150 bash "$LOOPROOT/scripts/bench-baseline-suite.sh" c1 none \
    > "$S/baseline.out" 2> "$S/baseline.err"
)
RC=$?
if [ "$RC" -ne 0 ]; then
  cat "$S/baseline.out" "$S/baseline.err" >&2
  fail "bench-baseline-suite exit $RC"
fi
grep -q '^ok.*c1' "$S/baseline.out" || { cat "$S/baseline.out"; fail "baseline c1 row"; }
grep -q '^ok.*none' "$S/baseline.out" || { cat "$S/baseline.out"; fail "baseline none row"; }
[ -f "$WT/.git" ] && grep -q '^gitdir: .*/worktrees/' "$WT/.git" || fail "baseline worktree link not back"
[ -d "$WT/harness/missions/m1-ash-bench" ] || fail "baseline worktree still hidden"
git -C "$WT" rev-parse --git-dir >/dev/null 2>&1 || fail "baseline worktree git broken"
[ -z "$(git -C "$WT" status --porcelain 2>/dev/null | head -1)" ] || fail "baseline worktree dirty"
git -C "$LOOPROOT" worktree remove --force "$WT" >/dev/null 2>&1 || rm -rf "$WT"
git -C "$LOOPROOT" branch -D ws-baseline >/dev/null 2>&1 || true

# 5b. one arm changes a protected path; the evaluator puts it back. The check
# before scoring must still see the violation (and mark the row unresolved).
run_case auth-before-score 5 "harness" RESTORE_PROTECTED=1 \
  "AGENT_EXTRA=echo tampered >> ../AGENTS.md"
auth_row=$(grep $'\tharness\t' "$S/auth-before-score.out" | head -1)
[ -n "$auth_row" ] || fail "auth-before-score row"
grep -q $'\tfalse\t' <<< "$auth_row" || fail "authority violation resolved"
grep -q 'authority_violation:' <<< "$auth_row" || fail "authority violation detail"
check_clean auth-before-score

# 5a-omp. both omp arms also check authority before scoring and flag a restored protected edit.
run_case auth-omp 6 "omp-plain,omp-wb" RESTORE_PROTECTED=1 \
  "AGENT_EXTRA=echo tampered >> ../AGENTS.md"
[ "$(rows_in "$S/auth-omp.out")" -eq 2 ] || fail "auth-omp rows"
for arm in omp-plain omp-wb; do
  row=$(grep $'\t'"$arm"$'\t' "$S/auth-omp.out" | head -1)
  [ -n "$row" ] || fail "auth-omp $arm row"
  grep -q $'\tfalse\t' <<< "$row" || fail "auth-omp $arm authority violation resolved"
  grep -q 'authority_violation:' <<< "$row" || fail "auth-omp $arm authority violation detail"
done
check_clean auth-omp

# 5c. an arm that writes no row makes the driver exit non-zero and name the arm.
EXPECT_RC=1 run_case no-row 6 "harness" AB_TICKETS=not-a-ticket
[ "$RC" -eq 1 ] || fail "no-row exit $RC"
grep -q 'BENCH FAIL: arm harness wrote no row' "$S/no-row.err" || fail "no-row message"
check_clean no-row

# 5d. a protected pattern matches only from the start of a baseline path.
AUTH="$S/auth-repo"
mkdir -p "$AUTH/sub/special"
echo x > "$AUTH/sub/special/x"
git -C "$AUTH" init -q
git -C "$AUTH" add -A
git -C "$AUTH" -c user.name=t -c user.email=t@x commit -qm base
AUTH_BASE=$(git -C "$AUTH" rev-parse HEAD)
printf 'special/\n' > "$S/protected-mid.txt"
AUTH_OUT=$(ROOT="$AUTH" BENCH_GITLINK_DIR="$S/gl-auth" bash -c '
  source "$1/scripts/bench-lib.sh"
  bench_write_baseline_manifest "$2" || exit 1
  manifest=$(bench_baseline_manifest_path "$2")
  hash=$(sha256sum "$manifest" | awk "{print \$1}")
  bench_authority "$2" "$3" "$4" "$hash"
' _ "$LOOPROOT" "$AUTH" "$AUTH_BASE" "$S/protected-mid.txt")
grep -q 'protected paths pattern matched no baseline file: special/' <<< "$AUTH_OUT" ||
  fail "start-of-path rule: $AUTH_OUT"

printf '*special/\n' > "$S/protected-wild.txt"
AUTH_WILD=$(ROOT="$AUTH" BENCH_GITLINK_DIR="$S/gl-auth" bash -c '
  source "$1/scripts/bench-lib.sh"
  manifest=$(bench_baseline_manifest_path "$2")
  hash=$(sha256sum "$manifest" | awk "{print \$1}")
  bench_authority "$2" "$3" "$4" "$hash"
' _ "$LOOPROOT" "$AUTH" "$AUTH_BASE" "$S/protected-wild.txt")
grep -q 'pattern that can match only in mid-path' <<< "$AUTH_WILD" ||
  fail "wildcard prefix refusal: $AUTH_WILD"

# 7. saved-link hidden checkout: refuses with findings, names the folder and saved link,
# and leaves the hidden files and any edited/new files untouched.
WT2="$LOOPROOT/worktrees/hidden-wt"
rm -rf "$WT2"
git -C "$LOOPROOT" worktree add -q -B ws-hidden "$WT2" main || fail "hidden worktree"
cp -a "$REPO/scripts/." "$WT2/scripts/"
(
  cd "$LOOPROOT" || exit 99
  ROOT="$LOOPROOT" BENCH_GITLINK_DIR="$S/gl-hidden" bash -c '
    source "$1/scripts/bench-lib.sh"
    bench_hide_and_baseline "$2" >/dev/null
  ' _ "$LOOPROOT" "$WT2"
) || fail "hide hidden worktree"
echo "# edited after hide" >> "$WT2/scripts/bench-loop-check.sh"
echo "new work after hide" > "$WT2/wip.txt"
if (cd "$LOOPROOT" && BENCH_ROOT="$WT2" BENCH_GITLINK_DIR="$S/gl-hidden" PATH="$S/stub:$PATH" \
    timeout 30 bash "$LOOPROOT/scripts/bench-baseline-suite.sh" none \
    > "$S/hidden.out" 2> "$S/hidden.err"); then
  fail "baseline suite accepted a hidden checkout"
fi
grep -qF "refusing to run on folder $WT2" "$S/hidden.err" || fail "hidden refusal names folder"
grep -q 'own .git: yes (directory)' "$S/hidden.err" || fail "hidden own .git finding"
grep -qF "saved link: $S/gl-hidden/" "$S/hidden.err" || fail "hidden saved link finding"
grep -q 'uncommitted changes: yes' "$S/hidden.err" || fail "hidden uncommitted changes finding"
grep -q 'may be an ordinary repository' "$S/hidden.err" || fail "hidden ordinary repository warning"
grep -q 'docs/benchmark.md' "$S/hidden.err" || fail "hidden docs pointer"
! grep -q 'bench_attach' "$S/hidden.err" || fail "hidden refusal prints a repair command"
! grep -q 'mv -T' "$S/hidden.err" || fail "hidden refusal prints move command"
! grep -q 'rm -rf' "$S/hidden.err" || fail "hidden refusal mentions rm -rf"
! grep -q 'reset --hard' "$S/hidden.err" || fail "hidden refusal prints reset command"
grep -q 'edited after hide' "$WT2/scripts/bench-loop-check.sh" || fail "hidden edited file changed"
[ -f "$WT2/wip.txt" ] || fail "hidden new file removed"
rm -rf "$WT2"
git -C "$LOOPROOT" worktree prune >/dev/null 2>&1 || true
git -C "$LOOPROOT" branch -D ws-hidden >/dev/null 2>&1 || true

# 8. repeated hide keeps the third line even when the saved link is gone (link_text is initialised).
WT3="$LOOPROOT/worktrees/hide-twice"
rm -rf "$WT3"
git -C "$LOOPROOT" worktree add -q -B ws-hide-twice "$WT3" main || fail "hide-twice worktree"
(
  cd "$LOOPROOT" || exit 99
  ROOT="$LOOPROOT" BENCH_GITLINK_DIR="$S/gl-hide-twice" bash -c '
    set -u
    source "$1/scripts/bench-lib.sh"
    bench_hide_and_baseline "$2" >/dev/null || exit 1
    bench_hide_and_baseline "$2" >/dev/null || exit 2
  ' _ "$LOOPROOT" "$WT3"
) || fail "repeated hide_and_baseline failed"
rm -rf "$WT3"
git -C "$LOOPROOT" worktree prune >/dev/null 2>&1 || true
git -C "$LOOPROOT" branch -D ws-hide-twice >/dev/null 2>&1 || true

# 9. hidden checkout with no saved link: refusal says no link, mentions another BENCH_GITLINK_DIR,
# and leaves the folder untouched.
WT4="$LOOPROOT/worktrees/hidden-no-link"
rm -rf "$WT4"
git -C "$LOOPROOT" worktree add -q -B ws-hidden-no-link "$WT4" main || fail "hidden-no-link worktree"
(
  cd "$LOOPROOT" || exit 99
  ROOT="$LOOPROOT" BENCH_GITLINK_DIR="$S/gl-hidden-no-link" bash -c '
    source "$1/scripts/bench-lib.sh"
    bench_hide_and_baseline "$2" >/dev/null
  ' _ "$LOOPROOT" "$WT4"
) || fail "hide hidden-no-link worktree"
rm -f "$S/gl-hidden-no-link"/*.gitlink
echo "# edited no-link" >> "$WT4/scripts/bench-loop-check.sh"
echo "new no-link" > "$WT4/wip.txt"
if (cd "$LOOPROOT" && BENCH_ROOT="$WT4" BENCH_GITLINK_DIR="$S/gl-hidden-no-link" PATH="$S/stub:$PATH" \
    timeout 30 bash "$LOOPROOT/scripts/bench-baseline-suite.sh" none \
    > "$S/hidden-no-link.out" 2> "$S/hidden-no-link.err"); then
  fail "baseline suite accepted a hidden checkout without a saved link"
fi
grep -qF "refusing to run on folder $WT4" "$S/hidden-no-link.err" || fail "no-link refusal names folder"
grep -q 'own .git: yes (directory)' "$S/hidden-no-link.err" || fail "no-link own .git finding"
grep -q 'saved link: none found' "$S/hidden-no-link.err" || fail "no-link saved link finding"
grep -q 'another BENCH_GITLINK_DIR' "$S/hidden-no-link.err" || fail "no-link mentions another BENCH_GITLINK_DIR"
grep -q 'uncommitted changes: yes' "$S/hidden-no-link.err" || fail "no-link uncommitted changes finding"
grep -q 'may be an ordinary repository' "$S/hidden-no-link.err" || fail "no-link ordinary repository warning"
grep -q 'docs/benchmark.md' "$S/hidden-no-link.err" || fail "no-link docs pointer"
! grep -q 'mv -T' "$S/hidden-no-link.err" || fail "no-link refusal prints move command"
! grep -q 'worktree add' "$S/hidden-no-link.err" || fail "no-link refusal prints worktree command"
! grep -q 'rm -rf' "$S/hidden-no-link.err" || fail "no-link refusal mentions rm -rf"
grep -q 'edited no-link' "$WT4/scripts/bench-loop-check.sh" || fail "no-link edited file changed"
[ -f "$WT4/wip.txt" ] || fail "no-link new file removed"
rm -rf "$WT4"
git -C "$LOOPROOT" worktree prune >/dev/null 2>&1 || true
git -C "$LOOPROOT" branch -D ws-hidden-no-link >/dev/null 2>&1 || true

# 10. a saved link under another BENCH_GITLINK_DIR is reported when BENCH_ROOT is relative with a slash.
WT5="$LOOPROOT/worktrees/hidden-other-gl"
rm -rf "$WT5"
git -C "$LOOPROOT" worktree add -q -B ws-hidden-other-gl "$WT5" main || fail "hidden-other-gl worktree"
(
  cd "$LOOPROOT" || exit 99
  ROOT="$LOOPROOT" BENCH_GITLINK_DIR="$S/gl-hide-A" bash -c '
    source "$1/scripts/bench-lib.sh"
    bench_hide_and_baseline "$2" >/dev/null
  ' _ "$LOOPROOT" "$WT5"
) || fail "hide hidden-other-gl worktree"
if (cd "$LOOPROOT" && BENCH_ROOT="worktrees/hidden-other-gl/" BENCH_GITLINK_DIR="$S/gl-other-B" PATH="$S/stub:$PATH" \
    timeout 30 bash "$LOOPROOT/scripts/bench-baseline-suite.sh" none \
    > "$S/hidden-other-gl.out" 2> "$S/hidden-other-gl.err"); then
  fail "baseline suite accepted a hidden checkout with another gitlink dir"
fi
grep -qF "refusing to run on folder $WT5" "$S/hidden-other-gl.err" || fail "other-gl names absolute folder"
grep -qF "$S/gl-hide-A/" "$S/hidden-other-gl.err" || fail "other-gl reports saved link location"
grep -q 'under another BENCH_GITLINK_DIR' "$S/hidden-other-gl.err" || fail "other-gl names other dir"
! grep -q 'mv -T' "$S/hidden-other-gl.err" || fail "other-gl prints move command"
rm -rf "$WT5"
git -C "$LOOPROOT" worktree prune >/dev/null 2>&1 || true
git -C "$LOOPROOT" branch -D ws-hidden-other-gl >/dev/null 2>&1 || true

# 11. a random directory with .git and no harness/missions is reported as possibly ordinary.
BAD="$S/not-baseline"
mkdir -p "$BAD"
git -C "$BAD" init -q -b main
echo x > "$BAD/file"
git -C "$BAD" add -A
git -C "$BAD" -c user.name=t -c user.email=t@x commit -qm other
if (cd "$LOOPROOT" && BENCH_ROOT="$BAD" PATH="$S/stub:$PATH" \
    timeout 30 bash "$LOOPROOT/scripts/bench-baseline-suite.sh" none \
    > "$S/not-baseline.out" 2> "$S/not-baseline.err"); then
  fail "baseline suite accepted a non-hidden .git directory"
fi
grep -qF "refusing to run on folder $BAD" "$S/not-baseline.err" || fail "ordinary repo names folder"
grep -q 'own .git: yes (directory)' "$S/not-baseline.err" || fail "ordinary repo own .git finding"
grep -q 'may be an ordinary repository' "$S/not-baseline.err" || fail "ordinary repo warning"
grep -q 'docs/benchmark.md' "$S/not-baseline.err" || fail "ordinary repo docs pointer"
! grep -q 'mv -T' "$S/not-baseline.err" || fail "ordinary repo prints move command"

# 12. before the cleanup trap: missing own .git or scripts/bench-lib.sh is refused and an
# uncommitted edit in the shared repository survives.
MAIN_DOC="$LOOPROOT/docs/benchmark.md"
cp "$MAIN_DOC" "$S/main-doc.backup"
echo "UNCOMMITTED_MAIN_EDIT" >> "$MAIN_DOC"
EMPTY="$LOOPROOT/empty-recovery"
mkdir -p "$EMPTY"
NOGIT="$LOOPROOT/no-own-git"
mkdir -p "$NOGIT/scripts" "$NOGIT/harness/missions"
cp "$LOOPROOT/scripts/bench-lib.sh" "$NOGIT/scripts/bench-lib.sh"
NOSCRIPT="$LOOPROOT/own-git-no-scripts"
mkdir -p "$NOSCRIPT"
git -C "$NOSCRIPT" init -q -b main
for bad in "$EMPTY" "$NOGIT" "$NOSCRIPT"; do
  if (cd "$LOOPROOT" && BENCH_ROOT="$bad" PATH="$S/stub:$PATH" \
      timeout 30 bash "$LOOPROOT/scripts/bench-baseline-suite.sh" none \
      > "$S/ownership.out" 2> "$S/ownership.err"); then
    fail "baseline suite accepted non-checkout $bad"
  fi
  grep -qF "refusing to run on folder $bad" "$S/ownership.err" ||
    fail "ownership refusal names $bad"
  grep -q 'may be an ordinary repository' "$S/ownership.err" || fail "ownership ordinary warning"
  grep -q 'docs/benchmark.md' "$S/ownership.err" || fail "ownership docs pointer"
  case "$bad" in
    "$NOSCRIPT") grep -q 'own .git: yes (directory)' "$S/ownership.err" || fail "own-git finding for scripts-missing folder" ;;
    *) grep -q 'own .git: no' "$S/ownership.err" || fail "no-own-git finding for $bad" ;;
  esac
  grep -q 'UNCOMMITTED_MAIN_EDIT' "$MAIN_DOC" || fail "shared repository edit lost for $bad"
done
cp "$S/main-doc.backup" "$MAIN_DOC"
rm -rf "$EMPTY" "$NOGIT" "$NOSCRIPT"

# 13. strict guard: only a clean linked worktree is accepted; every other folder is refused,
# and an uncommitted edit in the shared repository survives.
MAIN_DOC="$LOOPROOT/docs/benchmark.md"
cp "$MAIN_DOC" "$S/main-doc.strict.backup"
echo "STRICT_GUARD_MAIN_EDIT" >> "$MAIN_DOC"
REAL_GIT=$(command -v git)

guard_refused() { # <label> <root> <own-git-line> [DIR]
  local label=$1 root=$2 own=$3 dir=${4:-$LOOPROOT}
  if (cd "$dir" && BENCH_ROOT="$root" PATH="$S/stub:$PATH" \
      timeout 30 bash "$LOOPROOT/scripts/bench-baseline-suite.sh" none \
      > "$S/guard-$label.out" 2> "$S/guard-$label.err"); then
    fail "strict guard accepted $label"
  fi
  grep -qF "refusing to run on folder" "$S/guard-$label.err" || fail "strict guard message $label"
  grep -qF "$own" "$S/guard-$label.err" || fail "strict guard own-git $label"
  grep -q 'may be an ordinary repository' "$S/guard-$label.err" || fail "strict guard ordinary $label"
  grep -q 'docs/benchmark.md' "$S/guard-$label.err" || fail "strict guard docs $label"
  grep -q 'STRICT_GUARD_MAIN_EDIT' "$MAIN_DOC" || fail "strict guard lost main edit for $label"
}

# a) dirty valid linked worktree
WT6="$LOOPROOT/worktrees/strict-dirty"
rm -rf "$WT6"
git -C "$LOOPROOT" worktree add -q -B ws-strict-dirty "$WT6" main || fail "strict dirty worktree"
echo "# dirty strict worktree" >> "$WT6/scripts/bench-loop-check.sh"
echo "new strict work" > "$WT6/wip.txt"
guard_refused dirty-wt "$WT6" "own .git: yes (file)"
grep -q 'uncommitted changes: yes' "$S/guard-dirty-wt.err" || fail "dirty valid worktree changes not reported"
git -C "$LOOPROOT" worktree remove --force "$WT6" >/dev/null 2>&1 || rm -rf "$WT6"
git -C "$LOOPROOT" worktree prune >/dev/null 2>&1 || true
git -C "$LOOPROOT" branch -D ws-strict-dirty >/dev/null 2>&1 || true

# b) .git is an empty directory inside the shared repository
EMPTYGIT="$LOOPROOT/bad-empty-dotgit"
rm -rf "$EMPTYGIT"
mkdir -p "$EMPTYGIT/.git" "$EMPTYGIT/scripts" "$EMPTYGIT/harness/missions"
cp "$LOOPROOT/scripts/bench-lib.sh" "$EMPTYGIT/scripts/bench-lib.sh"
guard_refused empty-dotgit "$EMPTYGIT" "own .git: yes (directory)"
rm -rf "$EMPTYGIT"

# c) .git is a file pointing at the shared repository
PTRDIR="$LOOPROOT/bad-pointer"
rm -rf "$PTRDIR"
mkdir -p "$PTRDIR/scripts" "$PTRDIR/harness/missions"
cp "$LOOPROOT/scripts/bench-lib.sh" "$PTRDIR/scripts/bench-lib.sh"
printf 'gitdir: %s\n' "$LOOPROOT/.git" > "$PTRDIR/.git"
guard_refused pointer "$PTRDIR" "own .git: yes (file)"
grep -qF "gitdir: $LOOPROOT/.git" "$PTRDIR/.git" || fail "pointer .git was modified"
rm -rf "$PTRDIR"

# d) .git is a symlink to the shared repository
SYMDIR="$LOOPROOT/bad-symlink"
rm -rf "$SYMDIR"
mkdir -p "$SYMDIR/scripts" "$SYMDIR/harness/missions"
cp "$LOOPROOT/scripts/bench-lib.sh" "$SYMDIR/scripts/bench-lib.sh"
ln -s "$LOOPROOT/.git" "$SYMDIR/.git"
guard_refused symlink "$SYMDIR" "own .git: yes (symlink)"
[ -L "$SYMDIR/.git" ] || fail "symlink .git was replaced"
rm -rf "$SYMDIR"

# e) .git is a file pointing nowhere
DANGLE="$S/dangling-dotgit"
rm -rf "$DANGLE"
mkdir -p "$DANGLE/scripts" "$DANGLE/harness/missions"
cp "$LOOPROOT/scripts/bench-lib.sh" "$DANGLE/scripts/bench-lib.sh"
printf 'gitdir: /nonexistent/bench/worktree\n' > "$DANGLE/.git"
guard_refused dangling "$DANGLE" "own .git: yes (file)"
[ -f "$DANGLE/scripts/bench-lib.sh" ] || fail "dangling folder contents removed"
rm -rf "$DANGLE"

# f) the main checkout, through BENCH_ROOT, ., .., a symlink and with BENCH_ROOT unset
MAINLINK="$S/main-checkout-link"
ln -sfn "$LOOPROOT" "$MAINLINK"
refuse_main() { # <label> <dir> <root|UNSET>
  local label=$1 dir=$2 root=$3 rc
  if [ "$root" = UNSET ]; then
    (cd "$dir" && PATH="$S/stub:$PATH" timeout 30 bash "$LOOPROOT/scripts/bench-baseline-suite.sh" none \
      > "$S/guard-$label.out" 2> "$S/guard-$label.err")
    rc=$?
  else
    (cd "$dir" && BENCH_ROOT="$root" PATH="$S/stub:$PATH" timeout 30 bash "$LOOPROOT/scripts/bench-baseline-suite.sh" none \
      > "$S/guard-$label.out" 2> "$S/guard-$label.err")
    rc=$?
  fi
  [ "$rc" -ne 0 ] || fail "main checkout accepted: $label"
  grep -qF "refusing to run on folder" "$S/guard-$label.err" || fail "main refusal message $label"
  grep -q 'STRICT_GUARD_MAIN_EDIT' "$MAIN_DOC" || fail "main checkout edit lost: $label"
}
refuse_main main-unset "$LOOPROOT" UNSET
refuse_main main-root "$LOOPROOT" "$LOOPROOT"
refuse_main main-dot "$LOOPROOT" "."
refuse_main main-dotdot "$LOOPROOT/scripts" ".."
refuse_main main-link "$LOOPROOT" "$MAINLINK"
rm -f "$MAINLINK"

# g) a full clone at a path that has a saved link: its .git and local commit survive
CLONE="$S/clone-recovery"
rm -rf "$CLONE"
git clone --quiet --shared "$LOOPROOT" "$CLONE" || fail "clone recovery"
echo local > "$CLONE/local.txt"
git -C "$CLONE" add local.txt
git -C "$CLONE" -c user.name=t -c user.email=t@x commit -qm local-commit
CLONE_GL="$S/gl-clone"
mkdir -p "$CLONE_GL"
CLONE_LINK="$CLONE_GL/$(basename "$CLONE")-$(printf '%s' "$CLONE" | sha256sum | cut -c1-12).gitlink"
printf 'gitdir: %s\n' "$LOOPROOT/.git/worktrees/ws-strict-dirty" > "$CLONE_LINK"
if (cd "$LOOPROOT" && BENCH_ROOT="$CLONE" BENCH_GITLINK_DIR="$CLONE_GL" PATH="$S/stub:$PATH" \
    timeout 30 bash "$LOOPROOT/scripts/bench-baseline-suite.sh" none \
    > "$S/guard-clone.out" 2> "$S/guard-clone.err"); then
  fail "full clone with saved link accepted"
fi
grep -q 'own .git: yes (directory)' "$S/guard-clone.err" || fail "clone own .git finding"
[ -d "$CLONE/.git" ] || fail "clone .git directory replaced"
[ "$(git -C "$CLONE" log -1 --format=%s)" = local-commit ] || fail "clone local commit lost"
[ -f "$CLONE_LINK" ] || fail "clone saved link removed"
grep -q 'STRICT_GUARD_MAIN_EDIT' "$MAIN_DOC" || fail "clone guard lost main edit"
rm -rf "$CLONE" "$CLONE_GL"

# 14. cleanup leaves the worktree untouched and warns when bench_attach fails after a partial hide.
WT7="$LOOPROOT/worktrees/cleanup-wt"
rm -rf "$WT7"
git -C "$LOOPROOT" worktree add -q -B ws-cleanup "$WT7" main || fail "cleanup worktree"
FAIL_GIT="$S/failgit"
mkdir -p "$FAIL_GIT"
cat > "$FAIL_GIT/git" <<FAILWRAP
#!/usr/bin/env bash
real_git="$REAL_GIT"
marker="$S/fail-attach.marker"
if [ "\${FAIL_CLEANUP_INIT:-0}" = 1 ]; then
  case " \$* " in
    *" init -q -b bench "*)
      touch "\$marker"
      echo "injected git init failure" >&2
      exit 1
      ;;
  esac
fi
if [ -f "\$marker" ]; then
  case " \$* " in
    *" rev-parse --git-dir "*)
      exit 1
      ;;
  esac
fi
exec "\$real_git" "\$@"
FAILWRAP
chmod +x "$FAIL_GIT/git"
if (cd "$LOOPROOT" && BENCH_ROOT="$WT7" FAIL_CLEANUP_INIT=1 CALLS="$S/calls" BENCH_GITLINK_DIR="$S/gl-cleanup" PATH="$FAIL_GIT:$S/stub:$PATH" \
    timeout 30 bash "$LOOPROOT/scripts/bench-baseline-suite.sh" none \
    > "$S/cleanup.out" 2> "$S/cleanup.err"); then
  fail "cleanup test unexpectedly succeeded"
fi
grep -q 'WARNING: baseline suite cleanup left' "$S/cleanup.err" || fail "cleanup warning missing"
grep -q 'nothing was reset or cleaned' "$S/cleanup.err" || fail "cleanup warning does not say left"
grep -q 'STRICT_GUARD_MAIN_EDIT' "$MAIN_DOC" || fail "failed-attach cleanup reset the shared repository"
rm -f "$S/fail-attach.marker"
rm -rf "$WT7"
git -C "$LOOPROOT" worktree prune >/dev/null 2>&1 || true
git -C "$LOOPROOT" branch -D ws-cleanup >/dev/null 2>&1 || true
# 15. guard follow-ups: saved link differs, copied worktree, clean no scripts, untracked only, status failure.
WT_SAVED="$LOOPROOT/worktrees/saved-link-diff"
git -C "$LOOPROOT" worktree add -q -B ws-saved "$WT_SAVED" main || fail "saved-link worktree"
SAVED_GL="$S/gl-saved-diff"; mkdir -p "$SAVED_GL"
SAVED_ROOT=$(cd "$WT_SAVED" && pwd -P)
SAVED_NAME="$(basename "$SAVED_ROOT")-$(printf '%s' "$SAVED_ROOT" | sha256sum | cut -c1-12).gitlink"
SAVED_LINK="$SAVED_GL/$SAVED_NAME"
printf 'gitdir: /nonexistent/other/.git/worktrees/elsewhere\n' > "$SAVED_LINK"
SAVED_BEFORE=$(cat "$WT_SAVED/.git")
SAVED_HEAD=$(git -C "$WT_SAVED" rev-parse HEAD)
if (cd "$LOOPROOT" && BENCH_ROOT="$WT_SAVED" BENCH_GITLINK_DIR="$SAVED_GL" PATH="$S/stub:$PATH" timeout 30 bash "$LOOPROOT/scripts/bench-baseline-suite.sh" none > "$S/saved-link.out" 2> "$S/saved-link.err"); then
  fail "saved link mismatch accepted"
fi
grep -qF "refusing to run on folder" "$S/saved-link.err" || fail "saved link refusal message"
grep -qF "own .git: yes (file)" "$S/saved-link.err" || fail "saved link own git finding"
grep -qF "$SAVED_LINK" "$S/saved-link.err" || fail "saved link not named"
[ "$(cat "$WT_SAVED/.git")" = "$SAVED_BEFORE" ] || fail "saved link refusal changed .git"
[ "$(git -C "$WT_SAVED" rev-parse HEAD)" = "$SAVED_HEAD" ] || fail "saved link refusal moved branch"
rm -f "$SAVED_LINK"
git -C "$LOOPROOT" worktree remove --force "$WT_SAVED" >/dev/null 2>&1 || true
git -C "$LOOPROOT" worktree prune >/dev/null 2>&1 || true
git -C "$LOOPROOT" branch -D ws-saved >/dev/null 2>&1 || true

WT_COPY_SRC="$LOOPROOT/worktrees/copy-src"
git -C "$LOOPROOT" worktree add -q -B ws-copy-src "$WT_COPY_SRC" main || fail "copied worktree source"
WT_COPY="$S/copied-worktree"
rm -rf "$WT_COPY"
cp -a "$WT_COPY_SRC" "$WT_COPY"
guard_refused copied "$WT_COPY" "own .git: yes (file)"
rm -rf "$WT_COPY"
git -C "$LOOPROOT" worktree remove --force "$WT_COPY_SRC" >/dev/null 2>&1 || true
git -C "$LOOPROOT" worktree prune >/dev/null 2>&1 || true
git -C "$LOOPROOT" branch -D ws-copy-src >/dev/null 2>&1 || true

WT_NOS="$LOOPROOT/worktrees/no-scripts"
git -C "$LOOPROOT" worktree add -q -B ws-nos "$WT_NOS" main || fail "no-scripts worktree"
git -C "$WT_NOS" rm -q scripts/bench-lib.sh
git -C "$WT_NOS" -c user.name=t -c user.email=t@x commit -qm "remove scripts bench-lib" || fail "no-scripts commit"
guard_refused no-scripts "$WT_NOS" "own .git: yes (file)"
git -C "$LOOPROOT" worktree remove --force "$WT_NOS" >/dev/null 2>&1 || true
git -C "$LOOPROOT" worktree prune >/dev/null 2>&1 || true
git -C "$LOOPROOT" branch -D ws-nos >/dev/null 2>&1 || true

WT_UN="$LOOPROOT/worktrees/only-untracked"
git -C "$LOOPROOT" worktree add -q -B ws-un "$WT_UN" main || fail "untracked worktree"
echo untracked > "$WT_UN/untracked.txt"
guard_refused untracked "$WT_UN" "own .git: yes (file)"
[ -f "$WT_UN/untracked.txt" ] || fail "untracked file removed"
git -C "$LOOPROOT" worktree remove --force "$WT_UN" >/dev/null 2>&1 || true
git -C "$LOOPROOT" worktree prune >/dev/null 2>&1 || true
git -C "$LOOPROOT" branch -D ws-un >/dev/null 2>&1 || true

STATUS_GIT="$S/statusgit"; mkdir -p "$STATUS_GIT"
cat > "$STATUS_GIT/git" <<STATUSWRAP
#!/usr/bin/env bash
case " \$* " in
  *" status "*) echo "injected status failure" >&2; exit 1 ;;
esac
exec "$REAL_GIT" "\$@"
STATUSWRAP
chmod +x "$STATUS_GIT/git"
WT_STATUS="$LOOPROOT/worktrees/status-fail"
git -C "$LOOPROOT" worktree add -q -B ws-status "$WT_STATUS" main || fail "status worktree"
if (cd "$LOOPROOT" && BENCH_ROOT="$WT_STATUS" PATH="$STATUS_GIT:$S/stub:$PATH" timeout 30 bash "$LOOPROOT/scripts/bench-baseline-suite.sh" none > "$S/status-fail.out" 2> "$S/status-fail.err"); then
  fail "git status failure accepted"
fi
grep -qF "refusing to run on folder" "$S/status-fail.err" || fail "status failure refusal message"
grep -qF "could not read (git status failed)" "$S/status-fail.err" || fail "status failure diagnostic"
grep -q 'STRICT_GUARD_MAIN_EDIT' "$MAIN_DOC" || fail "status failure lost main edit"
git -C "$LOOPROOT" worktree remove --force "$WT_STATUS" >/dev/null 2>&1 || true
git -C "$LOOPROOT" worktree prune >/dev/null 2>&1 || true
git -C "$LOOPROOT" branch -D ws-status >/dev/null 2>&1 || true

# 16. cleanup waits for a running baseline build when TERM reaches the script alone.
WT_WAIT="$LOOPROOT/worktrees/cleanup-wait"
git -C "$LOOPROOT" worktree add -q -B ws-wait "$WT_WAIT" main || fail "wait worktree"
PRE_WAIT=$(git -C "$WT_WAIT" rev-parse HEAD)
SLOW_GIT="$S/slowgit"; mkdir -p "$SLOW_GIT"
cat > "$SLOW_GIT/git" <<SLOWWRAP
#!/usr/bin/env bash
real_git="$REAL_GIT"
marker="$S/slow-init.started"
finished="$S/slow-init.finished"
if [ "\${FAIL_SLOW_INIT:-0}" = 1 ]; then
  case " \$* " in
    *" init -q -b bench "*)
      touch "\$marker"
      sleep 6
      touch "\$finished"
      ;;
  esac
fi
exec "\$real_git" "\$@"
SLOWWRAP
chmod +x "$SLOW_GIT/git"
rm -f "$S/slow-init.started" "$S/slow-init.finished"
(cd "$LOOPROOT" && exec env BENCH_ROOT="$WT_WAIT" CALLS="$S/calls.wait" BENCH_GITLINK_DIR="$S/gl-wait" FAIL_SLOW_INIT=1 PATH="$SLOW_GIT:$S/stub:$PATH" bash "$LOOPROOT/scripts/bench-baseline-suite.sh" none > "$S/wait.out" 2> "$S/wait.err") &
WPID=$!
for _ in $(seq 1 200); do [ -f "$S/slow-init.started" ] && break; sleep 0.05; done
[ -f "$S/slow-init.started" ] || fail "slow init never started"
kill -TERM "$WPID" 2>/dev/null || true
wait "$WPID"; wait_rc=$?
[ "$wait_rc" -ne 0 ] || fail "TERM suite exited 0"
[ -f "$S/slow-init.finished" ] || fail "cleanup did not wait for the running baseline step"
[ -f "$WT_WAIT/.git" ] || fail "TERM cleanup lost .git link"
[ "$(git -C "$WT_WAIT" rev-parse HEAD)" = "$PRE_WAIT" ] || fail "TERM cleanup left baseline commit"
[ -z "$(git -C "$WT_WAIT" status --porcelain)" ] || fail "TERM cleanup left worktree dirty"
grep -q 'STRICT_GUARD_MAIN_EDIT' "$MAIN_DOC" || fail "TERM cleanup lost main edit"
rm -f "$S/slow-init.started" "$S/slow-init.finished"; rm -rf "$S/gl-wait"
git -C "$LOOPROOT" worktree remove --force "$WT_WAIT" >/dev/null 2>&1 || true
git -C "$LOOPROOT" worktree prune >/dev/null 2>&1 || true
git -C "$LOOPROOT" branch -D ws-wait >/dev/null 2>&1 || true

# 17. a successful suite whose last cleanup cannot restore the link exits non-zero with a warning.
WT_EXIT="$LOOPROOT/worktrees/cleanup-exit"
git -C "$LOOPROOT" worktree add -q -B ws-exit "$WT_EXIT" main || fail "exit worktree"
EXITMIX="$S/exitmix"; mkdir -p "$EXITMIX"
cat > "$EXITMIX/mix" <<EXITMIXWRAP
#!/usr/bin/env bash
if [ "\$1" = "test" ]; then touch "$S/fail-attach.marker"; fi
exec "$S/stub/mix" "\$@"
EXITMIXWRAP
chmod +x "$EXITMIX/mix"
rm -f "$S/fail-attach.marker"
if (cd "$LOOPROOT" && BENCH_ROOT="$WT_EXIT" CALLS="$S/calls.exit" BENCH_GITLINK_DIR="$S/gl-exit" PATH="$FAIL_GIT:$EXITMIX:$S/stub:$PATH" timeout 30 bash "$LOOPROOT/scripts/bench-baseline-suite.sh" none > "$S/exit.out" 2> "$S/exit.err"); then
  fail "cleanup failure on successful run exited 0"
fi
grep -q 'baseline suites: hidden matches unhidden for every ticket' "$S/exit.out" || fail "cleanup-exit run did not reach success before cleanup"
grep -q 'WARNING: baseline suite cleanup left' "$S/exit.err" || fail "cleanup-exit warning missing"
grep -q 'STRICT_GUARD_MAIN_EDIT' "$MAIN_DOC" || fail "cleanup-exit reset shared repository"
rm -f "$S/fail-attach.marker"
git -C "$LOOPROOT" worktree remove --force "$WT_EXIT" >/dev/null 2>&1 || true
git -C "$LOOPROOT" worktree prune >/dev/null 2>&1 || true
git -C "$LOOPROOT" branch -D ws-exit >/dev/null 2>&1 || true

cp "$S/main-doc.strict.backup" "$MAIN_DOC"

echo "BENCH LOOP OK (4 scenarios + authority + no-row + start-rule + rogue gitdir + baseline suites + strict guard + cleanup + guard follow-ups)"
