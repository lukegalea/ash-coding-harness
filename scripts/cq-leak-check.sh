#!/usr/bin/env bash
# Leak check for the competency-question challenges: does a builder transcript hold a sealed name?
#
#   scripts/cq-leak-check.sh --markers FILE <transcript-file-or-directory>...
#   scripts/cq-leak-check.sh --markers FILE journal [-d DATABASE] [--key-like PATTERN]
#                                                   [--since TIMESTAMP] [--until TIMESTAMP]
#
# FILE holds the markers: fixed strings, one per line, at least 6 characters, '#' starts a comment.
# The markers come from the sealed material (held-out and canary template ids, key file names, key
# fields the public dev split does not use), so this script runs on the grading side, and nothing
# public names them.
#
# Files: every regular file under a directory is read; a `.gz` file is decompressed. A transcript
# is any text the builder produced or was shown: an omp `--mode json` trace, a harness arm's
# exported tool calls, a shell log.
# Journal: the harness arms' tool calls (arguments and results) in the harness journal, one
# transcript per run whose run_key is LIKE PATTERN (default 'bench-%'), from the database named by
# -d or PGDATABASE (PGHOST, PGPORT and PGUSER as psql reads them).
#
# Matching is by fixed string, ignoring case, and also in the JSON-escaped form of a '/' ("\/").
# Output: one line per transcript, then a summary. A marker is named by its line number in FILE,
# never by its text, so this output can be shared without spreading the names.
#   CLEAN      <transcript>
#   LEAKED     <transcript> marker#<line>[,#<line>...]
#   UNCHECKED  <transcript> <reason>     (missing, unreadable, empty, corrupt)
# Exit 0: every transcript was read and none holds a marker.
# Exit 1: a marker was found (even if another transcript could not be read).
# Exit 2: nothing leaked, but something could not be checked: bad or missing markers, no
#         transcript, or a transcript that is missing, unreadable, empty or corrupt. An input that
#         could not be read never reads as CLEAN.
set -uo pipefail

die() { echo "cq-leak-check: $*" >&2; exit 2; }
usage() { echo "usage: cq-leak-check.sh --markers FILE <transcript>... | --markers FILE journal [options]" >&2; sed -n 2,30p "$0" >&2; exit 2; }

markers=""; mode=files; db="${PGDATABASE:-}"; key_like='bench-%'
since='1970-01-01 00:00'; until='2999-01-01 00:00'
paths=()
[ $# -gt 0 ] || usage
while [ $# -gt 0 ]; do
  case "$1" in
    --markers) [ $# -ge 2 ] || die "--markers needs a file"; markers=$2; shift 2 ;;
    journal) [ "$mode" = files ] && [ ${#paths[@]} -eq 0 ] || die "journal takes no transcript paths"; mode=journal; shift ;;
    -d) [ $# -ge 2 ] || die "-d needs a database"; db=$2; shift 2 ;;
    --key-like) [ $# -ge 2 ] || die "--key-like needs a pattern"; key_like=$2; shift 2 ;;
    --since) [ $# -ge 2 ] || die "--since needs a timestamp"; since=$2; shift 2 ;;
    --until) [ $# -ge 2 ] || die "--until needs a timestamp"; until=$2; shift 2 ;;
    -*) die "unknown option $1" ;;
    *) [ "$mode" = files ] || die "journal takes no transcript paths"; paths+=("$1"); shift ;;
  esac
done

[ -n "$markers" ] || die "no --markers file given"
[ -f "$markers" ] || die "markers file not found: $markers"
[ -r "$markers" ] || die "markers file not readable: $markers"
if [ "$mode" = files ] && [ ${#paths[@]} -eq 0 ]; then die "no transcript given"; fi

WORK="$(mktemp -d)" || die "cannot make a scratch directory"
trap 'rm -rf "$WORK"' EXIT

# --- markers -> a pattern file (lower case) and a pattern -> line-number map
declare -A line_of=()
: > "$WORK/patterns"
lineno=0; count=0
while IFS= read -r raw || [ -n "$raw" ]; do
  lineno=$((lineno + 1))
  case "$raw" in *$'\r'*) die "markers line $lineno has a carriage return (CRLF file?)" ;; esac
  m="${raw#"${raw%%[![:space:]]*}"}"; m="${m%"${m##*[![:space:]]}"}"
  [ -z "$m" ] && continue
  [ "${m:0:1}" = "#" ] && continue
  [ ${#m} -ge 6 ] || die "markers line $lineno is shorter than 6 characters"
  lower=$(printf '%s' "$m" | tr '[:upper:]' '[:lower:]')
  for p in "$lower" "${lower//\//\\/}"; do
    [ -n "${line_of[$p]:-}" ] && continue
    line_of[$p]=$lineno
    printf '%s\n' "$p" >> "$WORK/patterns"
  done
  count=$((count + 1))
done < "$markers"
[ "$count" -gt 0 ] || die "no markers in $markers"

clean=0; leaked=0; unchecked=0

report_unchecked() { printf 'UNCHECKED  %s %s\n' "$1" "$2"; unchecked=$((unchecked + 1)); }

# check_text <label> <file>: the file is already plain text
check_text() {
  local label=$1 f=$2 hits
  if [ ! -s "$f" ]; then report_unchecked "$label" "empty"; return; fi
  # grep exits 1 for "no match" and 2 for an error; only 0 and 1 are answers.
  hits=$(grep -a -o -i -F -f "$WORK/patterns" -- "$f" | tr '[:upper:]' '[:lower:]' | sort -u)
  local rc=${PIPESTATUS[0]}
  if [ "$rc" -gt 1 ]; then report_unchecked "$label" "unreadable"; return; fi
  if [ -z "$hits" ]; then printf 'CLEAN      %s\n' "$label"; clean=$((clean + 1)); return; fi
  local ids=() h
  while IFS= read -r h; do ids+=("${line_of[$h]:-?}"); done <<< "$hits"
  local list
  list=$(printf '%s\n' "${ids[@]}" | sort -n -u | sed 's/^/#/' | paste -sd, -)
  printf 'LEAKED     %s marker%s\n' "$label" "$list"
  leaked=$((leaked + 1))
}

check_file() { # <label> <path>
  local label=$1 f=$2
  if [ ! -r "$f" ]; then report_unchecked "$label" "unreadable"; return; fi
  case "$f" in
    *.gz)
      local plain="$WORK/gz.$$.$RANDOM"
      if ! gzip -dc -- "$f" > "$plain" 2>/dev/null; then report_unchecked "$label" "corrupt gzip"; return; fi
      check_text "$label" "$plain"; rm -f "$plain" ;;
    *) check_text "$label" "$f" ;;
  esac
}

if [ "$mode" = files ]; then
  for p in "${paths[@]}"; do
    if [ -d "$p" ]; then
      found=0
      while IFS= read -r -d '' f; do found=1; check_file "$f" "$f"; done < <(find "$p" -type f -print0 | sort -z)
      [ "$found" = 1 ] || report_unchecked "$p" "directory holds no files"
    elif [ -e "$p" ]; then
      check_file "$p" "$p"
    else
      report_unchecked "$p" "missing"
    fi
  done
else
  [ -n "$db" ] || die "journal mode needs -d DATABASE or PGDATABASE"
  export PGUSER="${PGUSER:-${DB_USER:-postgres}}"
  runs=$(psql -X -At -v ON_ERROR_STOP=1 -d "$db" -v key_like="$key_like" -v since="$since" -v until="$until" <<'SQL' 2>"$WORK/psql.err"
SELECT run_key FROM runs
WHERE run_key LIKE :'key_like'
  AND deadline_at >= :'since'::timestamp AND deadline_at <= :'until'::timestamp
ORDER BY run_key;
SQL
  ) || { echo "cq-leak-check: cannot read the journal in '$db': $(head -1 "$WORK/psql.err")" >&2; echo "UNCHECKED  journal:$db cannot read"; exit 2; }
  [ -n "$runs" ] || die "no runs match '$key_like' in '$db' (nothing was checked)"
  i=0
  while IFS= read -r key; do
    i=$((i + 1)); out="$WORK/run.$i"
    if ! psql -X -At -v ON_ERROR_STOP=1 -d "$db" -v key="$key" > "$out" 2>"$WORK/psql.err" <<'SQL'
SELECT t.tool || ' ' || coalesce(t.args::text, '') || ' ' || coalesce(t.result::text, '')
FROM tool_calls t JOIN runs r ON r.id = t.run_id
WHERE r.run_key = :'key';
SQL
    then report_unchecked "$key" "cannot read its tool calls"; continue; fi
    check_text "$key" "$out"
  done <<< "$runs"
fi

printf 'SUMMARY    clean=%d leaked=%d unchecked=%d\n' "$clean" "$leaked" "$unchecked"
if [ "$leaked" -gt 0 ]; then exit 1; fi
if [ "$unchecked" -gt 0 ] || [ "$clean" -eq 0 ]; then exit 2; fi
exit 0
