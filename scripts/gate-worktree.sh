#!/usr/bin/env bash
# The slice gate (AGENTS.md "Code slices"), run inside the app container:
# a fresh worktree of <ref>, compile --force (zero non-vendor warnings), an
# isolated test database, mix test. Compiled deps are seeded from the main
# checkout's _build (deps only, never the harness app), so a fresh worktree
# does not rebuild ~70 packages; `compile --force` still recompiles the
# harness itself.
#
#   gate-worktree.sh <ref> [codegen]      (GATE_STATE_DIR: where the lock and the step logs live, default /tmp/gate-state)
set -uo pipefail
REF="$1"; CODEGEN="${2:-}"
# The deps+_build seed below only covers lock-identical trees: a lock-touching PR compiles every dep from source, NIFs included (bcrypt_elixir via elixir_make), so the image must carry make/gcc (build-essential, .devcontainer/Dockerfile) — drift fails here, loudly, before any step runs.
command -v make >/dev/null && command -v gcc >/dev/null || { echo "gate: the container image lacks make/gcc — lock-touching PRs cannot compile NIF deps; rebuild the image with build-essential (see .devcontainer/Dockerfile)"; exit 3; }
# One gate at a time per host (memory): later gates queue here.
GATE_STATE="${GATE_STATE_DIR:-/tmp/gate-state}"   # the lock and the step logs; hosts that run other heavy jobs share it
mkdir -p "$GATE_STATE"; exec 9>"$GATE_STATE/gate.lock"; flock 9; date -u +"GATE_LOCK_ACQUIRED %FT%TZ"
cd /workspace
SAFE=$(printf '%s' "$REF" | tr -c 'a-zA-Z0-9' '_' | cut -c1-40)
WT=/workspace/.worktrees/gate-$SAFE
OUT="$GATE_STATE/gate-$SAFE"
TESTDB=harness_test_g_$(printf '%s' "$SAFE" | tr 'A-Z' 'a-z')
rm -rf "$OUT"; mkdir -p "$OUT"
# A global `git worktree prune` here would delete the admin entries of any
# concurrently running lane's worktrees whose `.git` is temporarily absent
# (the bench hides worktrees mid-run by stashing the gitfile), breaking
# those lanes out from under them. `worktree remove --force` on this gate's
# own path already cleans its own entry.
git worktree remove --force "$WT" 2>/dev/null; rm -rf "$WT"
git worktree add -q --detach "$WT" "$REF" || { echo "FATAL: no ref $REF"; exit 2; }
echo "worktree $(git -C "$WT" log --oneline -1)"
# Vendors: symlink the shared clone when the ref pins its current HEAD; when a
# lane's branch pins another SHA (vendor/PINS.md), give the worktree its own
# vendor worktree at that SHA (fetched from GitHub if missing).
mkdir -p "$WT/vendor"
for v in ash_agent ash_agent_tools ash_judgments ash_acceptance; do
  row=$(grep -E "^\| \`$v\` \|" "$WT/vendor/PINS.md" 2>/dev/null)
  [ -n "$row" ] || continue   # a vendor this ref does not pin
  # Pins may be full or abbreviated SHAs (public PINS.md writes short ones);
  # resolve through the shared clone so both work.
  pin=$(printf '%s' "$row" | sed -E 's/^[^|]*\|[^|]*\| `([0-9a-f]{7,40})`.*/\1/')
  url=$(printf '%s' "$row" | grep -oE 'https://github.com/[^`]+')
  # A vendor the main checkout does not have yet (pinned first on a branch).
  [ -d /workspace/vendor/$v/.git ] || git clone -q "$url" /workspace/vendor/$v
  cur=$(git -C /workspace/vendor/$v rev-parse HEAD)
  # A short pin resolves only if the object is already local: remotes refuse
  # fetch-by-short-SHA, so fall back to a full fetch of the default branch,
  # then verify. An unresolved pin stays short and fails the worktree add
  # cleanly below (no half-resolved junk echoing into the pin).
  if [ "${#pin}" -lt 40 ]; then
    git -C /workspace/vendor/$v fetch -q origin "$pin" 2>/dev/null ||
      git -C /workspace/vendor/$v fetch -q origin 2>/dev/null || true
    resolved=$(git -C /workspace/vendor/$v rev-parse --verify "${pin}^{commit}" 2>/dev/null) && pin="$resolved"
  fi
  if [ -z "$pin" ] || [ "$pin" = "$cur" ]; then
    ln -s /workspace/vendor/$v "$WT/vendor/$v"
  else
    git -C /workspace/vendor/$v cat-file -e "$pin^{commit}" 2>/dev/null || git -C /workspace/vendor/$v fetch -q origin "$pin" || git -C /workspace/vendor/$v fetch -q origin
    git -C /workspace/vendor/$v worktree prune
    git -C /workspace/vendor/$v worktree add -q --detach "$WT/vendor/$v" "$pin" && echo "VENDOR $v @ ${pin:0:10} (own worktree)"
  fi
done
cd "$WT/harness"
date -u +"GATE_START %FT%TZ"
# Seed deps + compiled deps from the main checkout when its lock matches.
if cmp -s /workspace/harness/mix.lock mix.lock && [ -d /workspace/harness/deps ]; then
  cp -a /workspace/harness/deps ./deps
  for env in dev test; do
    [ -d /workspace/harness/_build/$env/lib ] || continue
    mkdir -p _build/$env/lib
    for d in /workspace/harness/_build/$env/lib/*; do
      case "$(basename "$d")" in harness|ash_agent|ash_agent_tools|ash_judgments|ash_acceptance) ;; *) cp -a "$d" _build/$env/lib/ ;; esac
    done
  done
  echo "SEEDED deps + _build from main checkout"
fi
timeout 900 mix deps.get > "$OUT/depsget.log" 2>&1; echo "DEPS_GET_EXIT=$?"
if [ "$CODEGEN" = codegen ]; then
  timeout 1800 mix ash.codegen --check > "$OUT/codegen.log" 2>&1; echo "CODEGEN_CHECK_EXIT=$?"
fi
timeout 2400 mix compile --force > "$OUT/compile.log" 2>&1; echo "COMPILE_EXIT=$?"
echo "WARNINGS_TOTAL=$(grep -c 'warning:' "$OUT/compile.log")"
echo "== non-vendor warnings:"
# The compiler puts the file location on its own └─ line, up to 5 lines
# below the warning text; match the location lines directly.
grep -E '^\s*└─ (lib|test|config)/' "$OUT/compile.log" | sort | uniq -c | head -40
grep -B2 -A12 -E '^\*\* \(|== Compilation error' "$OUT/compile.log" | head -60
# The domain map (harness/docs/DOMAIN-MAP.md) is generated from
# harness/docs/domain-map.json and the domains; a rendered map that drifted
# from its source fails the gate.
timeout 900 mix ash_agent.domain_map --check > "$OUT/domain-map.log" 2>&1; echo "DOMAIN_MAP_CHECK_EXIT=$?"
tail -3 "$OUT/domain-map.log"
export PGDATABASE_TEST=$TESTDB PGUSER=${DB_USER:-postgres}
dropdb --if-exists "$TESTDB" >/dev/null 2>&1; createdb "$TESTDB" && echo "TESTDB $TESTDB"
MIX_ENV=test timeout 900 mix ecto.migrate > "$OUT/migrate.log" 2>&1; echo "MIGRATE_EXIT=$?"
date -u +"TEST_START %FT%TZ"
timeout 3000 mix test > "$OUT/test.log" 2>&1; echo "TEST_EXIT=$?"
grep -E '^\s+[0-9]+\) test' "$OUT/test.log" | head -40
tail -6 "$OUT/test.log"
date -u +"GATE_DONE %FT%TZ"
