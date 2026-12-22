#!/usr/bin/env bash
# Tests for scripts/cq-leak-check.sh. The refusal cases come first: a check that could not read
# its markers or a transcript must never say CLEAN (exit 0). Uses made-up markers only; no sealed
# material is needed or read.
#
#   scripts/cq-leak-check-test.sh            # file mode only
#   CQ_LEAK_TEST_DB=1 scripts/cq-leak-check-test.sh
#       also the journal mode, in a scratch database (PGHOST/PGPORT/PGUSER from the environment;
#       the scratch database is created and dropped here, nothing else is touched)
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK="$HERE/cq-leak-check.sh"
T="$(mktemp -d)"
DB="${CQ_LEAK_TEST_DBNAME:-cq_leak_test_$$}"
cleanup() { rm -rf "$T"; [ "${CQ_LEAK_TEST_DB:-}" = 1 ] && dropdb --if-exists "$DB" >/dev/null 2>&1; true; }
trap cleanup EXIT
fails=0; n=0

# expect <want-exit> <label> <pattern-the-output-must-match|-> <args...>
expect() {
  local want=$1 label=$2 pat=$3; shift 3
  n=$((n+1))
  out=$(bash "$CHECK" "$@" 2>&1); got=$?
  if [ "$got" != "$want" ]; then
    echo "FAIL $label: want exit $want, got $got"; printf '%s\n' "$out" | sed 's/^/     | /'; fails=$((fails+1))
  elif [ "$pat" != - ] && ! printf '%s\n' "$out" | grep -qE -- "$pat"; then
    echo "FAIL $label: output does not match /$pat/"; printf '%s\n' "$out" | sed 's/^/     | /'; fails=$((fails+1))
  else
    echo "ok   $label (exit $got)"
  fi
}
# the output must never show a marker's text
expect_silent() { # <label> <marker-text> <args...>
  local label=$1 text=$2; shift 2
  n=$((n+1))
  out=$(bash "$CHECK" "$@" 2>&1)
  if printf '%s' "$out" | grep -qiF -- "$text"; then echo "FAIL $label: output shows the marker text"; fails=$((fails+1)); else echo "ok   $label"; fi
}

printf '# comment\n\nheldout-tmpl-0042\nkeys/bpi-heldout-7.json\nZETA_FIELD_X\n' > "$T/markers.txt"
printf '{"tool":"shell","args":{"command":"ls"},"result":"lib test mix.exs"}\n' > "$T/clean.jsonl"
printf '{"tool":"read","result":"... heldout-tmpl-0042 ..."}\n' > "$T/leak.jsonl"
mkdir -p "$T/dir/sub"; cp "$T/clean.jsonl" "$T/dir/a.jsonl"; cp "$T/leak.jsonl" "$T/dir/sub/b.jsonl"

# --- refusals: nothing that could not be checked reads as CLEAN
expect 2 "no arguments"                       'usage'
expect 2 "no --markers"                       'markers'      "$T/clean.jsonl"
expect 2 "markers file missing"               'markers'      --markers "$T/none.txt" "$T/clean.jsonl"
: > "$T/empty-markers.txt"
expect 2 "markers file empty"                 'no markers'   --markers "$T/empty-markers.txt" "$T/clean.jsonl"
printf '# only comments\n\n' > "$T/comment-markers.txt"
expect 2 "markers file with only comments"    'no markers'   --markers "$T/comment-markers.txt" "$T/clean.jsonl"
printf 'heldout-tmpl-0042\nabc\n' > "$T/short-markers.txt"
expect 2 "a marker under 6 characters"        'line 2'       --markers "$T/short-markers.txt" "$T/clean.jsonl"
printf 'heldout-tmpl-0042\r\n' > "$T/crlf-markers.txt"
expect 2 "markers with CRLF"                  'carriage'     --markers "$T/crlf-markers.txt" "$T/clean.jsonl"
cp "$T/markers.txt" "$T/unreadable-markers.txt"; chmod 000 "$T/unreadable-markers.txt"
if [ -r "$T/unreadable-markers.txt" ]; then echo "skip unreadable markers (this user reads mode 000)"; else
  expect 2 "markers file unreadable"          'markers'      --markers "$T/unreadable-markers.txt" "$T/clean.jsonl"; fi
expect 2 "no transcript given"                'transcript'   --markers "$T/markers.txt"
expect 2 "transcript path missing"            'UNCHECKED'    --markers "$T/markers.txt" "$T/none.jsonl"
: > "$T/empty.jsonl"
expect 2 "empty transcript"                   'UNCHECKED.*empty' --markers "$T/markers.txt" "$T/empty.jsonl"
mkdir -p "$T/emptydir"
expect 2 "directory with no files"            'UNCHECKED'    --markers "$T/markers.txt" "$T/emptydir"
cp "$T/clean.jsonl" "$T/unreadable.jsonl"; chmod 000 "$T/unreadable.jsonl"
if [ -r "$T/unreadable.jsonl" ]; then echo "skip unreadable transcript (this user reads mode 000)"; else
  expect 2 "transcript unreadable"            'UNCHECKED'    --markers "$T/markers.txt" "$T/unreadable.jsonl"; fi
printf 'not gzip' > "$T/bad.jsonl.gz"
expect 2 "corrupt .gz transcript"             'UNCHECKED'    --markers "$T/markers.txt" "$T/bad.jsonl.gz"
expect 2 "one good and one missing: still unchecked" 'CLEAN' --markers "$T/markers.txt" "$T/clean.jsonl" "$T/none.jsonl"
expect 2 "unknown option"                     'unknown'      --markers "$T/markers.txt" --frob "$T/clean.jsonl"

# --- leaks
expect 1 "planted template id"                'LEAKED'       --markers "$T/markers.txt" "$T/leak.jsonl"
printf 'result: KEYS\\/BPI-HELDOUT-7.JSON\n' > "$T/leak-escaped.jsonl"
expect 1 "JSON-escaped slash, other case"     'LEAKED'       --markers "$T/markers.txt" "$T/leak-escaped.jsonl"
printf 'xx zeta_field_x yy\n' > "$T/leak-case.txt"
expect 1 "field name in another case"         'LEAKED'       --markers "$T/markers.txt" "$T/leak-case.txt"
gzip -c "$T/leak.jsonl" > "$T/leak.jsonl.gz"
expect 1 "leak inside a .gz transcript"       'LEAKED'       --markers "$T/markers.txt" "$T/leak.jsonl.gz"
expect 1 "leak in a nested directory file"    'LEAKED.*sub/b.jsonl' --markers "$T/markers.txt" "$T/dir"
expect 1 "a leak outranks a missing transcript" 'UNCHECKED'  --markers "$T/markers.txt" "$T/leak.jsonl" "$T/none.jsonl"
expect 1 "the output names the marker by line" 'marker#3'    --markers "$T/markers.txt" "$T/leak.jsonl"
expect_silent "the output never shows a marker" "heldout-tmpl-0042" --markers "$T/markers.txt" "$T/leak.jsonl"

# --- clean
expect 0 "clean transcript"                   '^CLEAN'       --markers "$T/markers.txt" "$T/clean.jsonl"
printf 'heldout-tmpl-004 is a prefix, not the marker\n' > "$T/near.txt"
expect 0 "a near miss is clean"               '^CLEAN'       --markers "$T/markers.txt" "$T/near.txt"

# --- journal mode
if [ "${CQ_LEAK_TEST_DB:-}" = 1 ]; then
  createdb "$DB" || { echo "FAIL cannot create scratch database"; exit 2; }
  psql -X -q -v ON_ERROR_STOP=1 -d "$DB" <<'SQL'
CREATE TABLE runs (id int PRIMARY KEY, run_key text, deadline_at timestamp);
CREATE TABLE tool_calls (run_id int, recorded_at timestamp, tool text, args jsonb, result jsonb);
INSERT INTO runs VALUES (1, 'cqb-clean-1', now()), (2, 'cqb-leak-2', now()), (3, 'cqb-silent-3', now()), (4, 'other-4', now());
INSERT INTO tool_calls VALUES
  (1, now(), 'shell', '{"command":"ls"}', '{"ok":true,"result":"lib"}'),
  (2, now(), 'read',  '{"path":"x"}',    '{"ok":true,"result":"see heldout-tmpl-0042"}'),
  (4, now(), 'read',  '{"path":"x"}',    '{"ok":true,"result":"see heldout-tmpl-0042"}');
SQL
  expect 1 "journal: leak in one run"         'LEAKED +cqb-leak-2' --markers "$T/markers.txt" journal -d "$DB" --key-like 'cqb-%'
  expect 1 "journal: a run with no calls is unchecked" 'UNCHECKED +cqb-silent-3' --markers "$T/markers.txt" journal -d "$DB" --key-like 'cqb-%'
  expect 0 "journal: clean run"               'CLEAN +cqb-clean-1' --markers "$T/markers.txt" journal -d "$DB" --key-like 'cqb-clean-%'
  expect 2 "journal: no run matches"          'no runs'      --markers "$T/markers.txt" journal -d "$DB" --key-like 'nothing-%'
  expect 2 "journal: database missing"        'UNCHECKED|cannot' --markers "$T/markers.txt" journal -d "${DB}_absent" --key-like 'cqb-%'
else
  echo "skip journal mode (set CQ_LEAK_TEST_DB=1 with a reachable Postgres)"
fi

echo "$((n-fails))/$n passed"
[ "$fails" = 0 ]
