#!/usr/bin/env bash
# check.sh <checkout>: exit 0 only when the fix is present. Runs the task's test command with
# the visible tests restored from repo/, then the hidden tests in hidden/ (lib.sh foreign_check).
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/../lib.sh"
foreign_check "$here" "${1:?usage: check.sh <checkout>}" \
  'sh tests/run.sh tests/hidden-cases.txt' \
  Makefile \
  tests/run.sh \
  tests/cases.txt
