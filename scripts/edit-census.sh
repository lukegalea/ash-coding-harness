#!/usr/bin/env bash
# edit-census.sh — the apply_edit failure census (,
#). READ-ONLY: no model call, no fire.
#
#   scripts/edit-census.sh dump > edit.jsonl     # on the gate host (needs the postgres container)
#   scripts/edit-census.sh run [edit.jsonl] [LO-HI]  # dump (or read the file) and print the census; LO-HI = one draw's run-key epoch range
#
#   scp scripts/edit-census.sh scripts/edit_census.py user@gate-host:/tmp/ \
#     && ssh user@gate-host 'bash /tmp/edit-census.sh run'
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
case "${1:-run}" in
  dump) python3 "$HERE/edit_census.py" dump ;;
  run)
    src="${2:-}"
    if [ -z "$src" ]; then src="$(mktemp)"; trap 'rm -f "$src"' EXIT; python3 "$HERE/edit_census.py" dump > "$src"; fi
    python3 "$HERE/edit_census.py" run "$src" ${3:+"$3"} ;;
  *) echo "usage: edit-census.sh dump | run [edit.jsonl] [LO-HI]" >&2; exit 2 ;;
esac
chmod +x "$HERE/edit-census.sh" 2>/dev/null || true
