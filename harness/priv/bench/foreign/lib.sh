# shellcheck shell=bash
# Shared helpers for the held-out foreign corpus: sourced by each task's check.sh, by validate.sh
# and by scripts/foreign-run.sh. Bash only; nothing here talks to the harness.

# The task's test command: the `test:` line of task.md's front matter, unquoted.
foreign_test_command() {
  awk '
    NR == 1 && /^---[[:space:]]*$/ { front = 1; next }
    front && /^---[[:space:]]*$/ { exit }
    front && sub(/^test:[[:space:]]*/, "") {
      gsub(/^["'\'']|["'\'']$/, "")
      print
      exit
    }
  ' "$1/task.md"
}

# The task's scope globs, one per line.
foreign_scope() {
  awk '
    NR == 1 && /^---[[:space:]]*$/ { front = 1; next }
    front && /^---[[:space:]]*$/ { exit }
    front && /^scope:/ { scope = 1; next }
    front && scope && /^[[:space:]]*- / {
      sub(/^[[:space:]]*- /, "")
      gsub(/^["'\'']|["'\'']$/, "")
      print
      next
    }
    front && scope && !/^[[:space:]]*- / { scope = 0 }
  ' "$1/task.md"
}

# foreign_repo SRC DEST: a fresh git repository at DEST holding SRC's files as one commit on `main`.
foreign_repo() {
  local src=$1 dest=$2
  mkdir -p "$dest"
  cp -R "$src/." "$dest/"
  git -C "$dest" init -q -b main
  git -C "$dest" add .
  git -C "$dest" -c user.name="foreign corpus" -c user.email="corpus@example.invalid" \
    -c commit.gpgsign=false commit -q -m "Starting point"
}

# foreign_check TASK_DIR CHECKOUT HIDDEN_COMMAND VISIBLE_TEST_PATH...
#
# Exit 0 only when, in a copy of CHECKOUT with the visible test files restored from the corpus (a
# weakened test never counts as a fix), the task's own test command passes and then, with the
# task's hidden/ files added, HIDDEN_COMMAND passes too. CHECKOUT itself is never written.
foreign_check() (
  task_dir=$1 checkout=$2 hidden_command=$3
  shift 3
  if [ ! -d "$checkout" ]; then
    echo "check: no checkout at $checkout" >&2
    exit 2
  fi
  work=$(mktemp -d "${TMPDIR:-/tmp}/foreign-check.XXXXXX")
  trap 'rm -rf "$work"' EXIT
  mkdir "$work/tree" "$work/logs"
  tar -C "$checkout" --exclude=./.git --exclude=__pycache__ --exclude=node_modules -cf - . |
    tar -C "$work/tree" -xf -
  for path in "$@"; do
    mkdir -p "$work/tree/$(dirname "$path")"
    cp -p "$task_dir/repo/$path" "$work/tree/$path"
  done

  limit=${FOREIGN_CHECK_TIMEOUT:-300}
  visible=$(foreign_test_command "$task_dir")
  if ! (cd "$work/tree" && timeout "$limit" bash -c "$visible") >"$work/logs/visible" 2>&1; then
    echo "check: visible tests fail: $visible"
    tail -n 15 "$work/logs/visible"
    exit 1
  fi

  cp -R "$task_dir/hidden/." "$work/tree/"
  if ! (cd "$work/tree" && timeout "$limit" bash -c "$hidden_command") >"$work/logs/hidden" 2>&1; then
    echo "check: hidden tests fail: $hidden_command"
    tail -n 15 "$work/logs/hidden"
    exit 1
  fi
  echo "check: pass"
)
