#!/usr/bin/env bash
# The port-contract check a K1 builder task is judged by (harness issue #197).
#
#   port-contract.sh shape   the contract's shape checks (the task's `test:` line)
#
# Runs inside the candidate checkout. `bin/p2p` is the only seam; the staged
# directory (priv/k1) is read-only. Standard output stays quiet except the
# final line, so a fire's log shows one verdict.
#
# The scored competency questions are NOT graded here: the bench grader grades
# them through the same port on the bench lane's fire (roundtable D5, #161) —
# expected answers never enter the builder's checkout.
set -uo pipefail

SLICE="priv/k1/slice"
WORDING="ask-wording.json"
fails=0

say() { printf '%s\n' "$*"; }
ok() { say "ok $1"; }
bad() { say "FAIL $1"; fails=$((fails + 1)); }

# One JSON document on stdout: the captured document must be exactly one line.
one_line() { # rc-expected command...
  local want="$1"; shift
  local out rc
  out="$("$@" 2>/dev/null)"; rc=$?
  [ "$rc" = "$want" ] || bad "exit $rc, want $want: $*"
  [ "$(printf '%s' "$out" | wc -l)" = "1" ] || bad "stdout is not one document: $*"
  [ -n "$out" ] || bad "empty stdout: $*"
}

setup_check() {
  local first second rc1 rc2
  first="$(bin/p2p setup 2>/dev/null)"; rc1=$?
  second="$(bin/p2p setup 2>/dev/null)"; rc2=$?
  [ $rc1 = 0 ] && [ $rc2 = 0 ] || bad "setup exits $rc1/$rc2, want 0/0"
  [ -n "$first" ] && [ "$first" = "$second" ] || bad "setup is not idempotent"
  ok "setup idempotent"
}

import_check() {
  local first second rc1 rc2
  first="$(bin/p2p import "$SLICE" 2>/dev/null)"; rc1=$?
  second="$(bin/p2p import "$SLICE" 2>/dev/null)"; rc2=$?
  [ $rc1 = 0 ] && [ $rc2 = 0 ] || bad "import exits $rc1/$rc2, want 0/0"
  [ -n "$first" ] && [ "$first" = "$second" ] || bad "second import differs"
  printf '%s' "$first" | grep -q '"rejected"' || bad "import report has no rejected field"
  ok "import twice identical, report has rejected"
}

ask_shape_check() {
  [ -f "$WORDING" ] || bad "the wording table $WORDING is missing at the root"
  one_line 2 bin/p2p ask
  one_line 2 bin/p2p ask --wording "$WORDING" --slice smoke --tenant smoke CQ-0.0 not-json
  ok "ask error codes and one-document stdout"
}

case "${1:-}" in
  shape)
    [ -x bin/p2p ] || { say "FAIL bin/p2p is not executable"; exit 1; }
    setup_check
    import_check
    ask_shape_check
    ;;
  *)
    say "usage: port-contract.sh shape"; exit 2 ;;
esac

if [ "$fails" -gt 0 ]; then
  say "$fails contract check(s) failed"
  exit 1
fi
say "port contract: ok"
