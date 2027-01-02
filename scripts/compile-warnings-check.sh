#!/usr/bin/env bash
# Fail when an Elixir compile log carries a warning from the harness's own code.
#
# Elixir indents warning blocks and puts the source path in a later diagnostic line of the
# block (`└─ lib/harness/...:12:3` or `# from: lib/harness/...:12:3`), not next to `warning:`.
# Match source paths with a line number (so compile progress lines do not count) and ignore
# dependency/vendor paths.
set -euo pipefail

non_vendor_hits() {
  local log=$1 hits allow patterns
  allow="$(cd "$(dirname "$0")" && pwd)/compile-warnings-ignore.txt"
  hits=$(grep -E '(lib/harness/|lib/harness\.ex|lib/mix/tasks/harness\.[^[:space:]]*|test/|config/|priv/)[^[:space:]]*:[0-9]+' "$log" |
    grep -v -E '(deps|vendor)/' || true)

  if [ -n "$hits" ] && [ -r "$allow" ]; then
    patterns=$(mktemp)
    grep -vE '^[[:space:]]*(#|$)' "$allow" | sed 's/$/:/' > "$patterns" || true
    if [ -s "$patterns" ]; then
      hits=$(printf '%s\n' "$hits" | grep -v -F -f "$patterns" || true)
    fi
    rm -f "$patterns"
  fi

  printf '%s\n' "$hits"
}

check() {
  local log=$1 hits
  [ -r "$log" ] || { echo "compile log unreadable: $log" >&2; return 2; }
  hits=$(non_vendor_hits "$log")
  if [ -n "$hits" ]; then
    printf '%s\n' "$hits" >&2
    echo "non-vendor compile warnings above" >&2
    return 1
  fi
}

selftest() {
  local d log
  d=$(mktemp -d)
  trap "rm -rf '$d'" EXIT
  log="$d/compile.log"

  cat > "$log" <<'LOG'
Compiling 1 file (.ex)
    warning: deliberate warning:
      └─ lib/harness/example.ex:1:1: Example
LOG
  if check "$log" 2>/dev/null; then
    echo "FAIL: deliberate non-vendor warning was not detected" >&2
    exit 1
  fi

  cat > "$log" <<'LOG'
Compiling 1 file (.ex)
    warning: vendored warning:
      └─ deps/jason/lib/jason.ex:1:1: Jason
LOG
  check "$log" || { echo "FAIL: vendored warning should not fail the check" >&2; exit 1; }
  echo "OK compile warnings check"
}

case "${1:-}" in
  --self-test) selftest ;;
  "") echo "usage: $0 <compile-log> | --self-test" >&2; exit 2 ;;
  *) check "$1" ;;
esac
