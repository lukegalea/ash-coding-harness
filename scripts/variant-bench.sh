#!/usr/bin/env bash
# Discriminator driver: run inside the 1.20.5/28.5.0.9 variant
# container (docker compose -f docker-compose.yml -f docker-compose.1205-285.yml
# run --rm app bash /workspace/scripts/variant-bench.sh).
#
# Tests the bench-compile flake class against the newer
# toolchain pair:
#   PHASE 0: cold full-tree compile — the vendor-documented 1.20.4-class
#            crash probe (type checker non-determinism on this dep tree).
#   PHASE 1: 15x fresh-BEAM compile of priv/bench/run_bench.exs — the
#            exact flake unit. Code.compile_file/1 compiles AND executes
#            the script: the bench raises at the mission check
#            in a fresh pg ("no mission row for m0-locator") and never
#            runs tickets — that raise is the EXPECTED clean-draw marker.
#
#   the bang form is gone. Code.compile_file!/1 does not exist in
#   Elixir 1.20.x (added in 1.21); on the 1.20.3/1.20.5 hexpm images every
#   draw died with UndefinedFunctionError — 15/15 fail, deterministic,
#   not a flake. The non-bang compile_file/1 returns {:error, _} instead of
#   raising and exists in both 1.20.x and 1.21+, so this file works on
#   either toolchain image. Same 1.21-only trap on Code.put_env/3 (use
#   Application.put_env/3); and compile_file/1 EXECUTES the script, so the
#   expected mission raise must be rescued, not treated as a crash.
#
# Verdict lines: PHASE0-OK/FAIL, per-draw OK/FAIL, VARIANT-RESULT n/15.
#
# Run with --user <host uid>:<host gid> (compose run --rm -u ... app bash
# /workspace/scripts/variant-bench.sh). The image has no USER and mix runs
# as root by default: root-owned writes into the bind-mounted /workspace
# (harness/_build, deps/) then break the host's nix devenv, which runs as
# that uid and cannot unlink root-owned build artifacts.
set -uo pipefail
cd /workspace/harness

# Optional first arg: number of draws (default 15). Pre-validation
# runs use `bash variant-bench.sh 1` to test the draw machinery alone.
N=${1:-15}

# /workspace is host-uid-owned (a --user 1000:1000 run: /tmp is
# root-only in the image, so the uid-1000 mkdir there failed at line 46).
LOG=/workspace/.vbench-1205
mkdir -p "$LOG"

# erl -noshell does not exit on its own, even with -eval: 28.5.0.9 boots the
# BEAM, runs the eval, then idles forever.
# Explicit halt(0) in the eval is the only reliable one-shot form.
echo "TOOLCHAIN: $(elixir -v 2>&1 | tail -1) | $(erl -noshell -eval 'io:format("OTP ~s~n", [erlang:system_info(otp_release)]), halt(0)' 2>&1 | head -1)"
echo "GIT-REV: $(git -C /workspace -c safe.directory=/workspace rev-parse --short HEAD 2>/dev/null || echo unknown)"

echo "=== PHASE 0: cold full-tree compile ==="
mix deps.get > "$LOG/deps.log" 2>&1 || { echo "PHASE0-FAIL deps.get"; tail -8 "$LOG/deps.log"; exit 3; }
if mix compile > "$LOG/compile.log" 2>&1; then
  echo "PHASE0-OK"
  tail -4 "$LOG/compile.log"
else
  echo "PHASE0-FAIL"
  tail -20 "$LOG/compile.log"
  exit 3
fi

echo "=== PHASE 1: 15x bench-file compile (fresh BEAM per draw) ==="
FAIL=0
for i in $(seq 1 "$N"); do
  # The bench file is executed (not just compiled) by Code.compile_file/1;
  # the design relies on that: it raises at the mission check
  # ("no mission row for m0-locator") in a fresh pg and never runs tickets.
  # Non-bang for 1.20.x: `!` is 1.21+ only, and the bang crashed every draw
  #. A clean draw
  # therefore LOGS the BENCH-RAISED rescue line; flake classes appear as compile errors/crashes in the log. Classify on log
  # content, not exit code: the expected mission raise is a normal exit.
  mix run -e 'db = System.get_env("HARNESS_BENCH_DB", "postgres://bench:bench@postgres:5432/bench_15x")
  pg = System.get_env("HARNESS_BENCH_PG", "postgres:5432")
  Application.put_env(:harness, :bench_db, db)
  Application.put_env(:harness, :bench_pg, pg)
  try do
    r = Code.compile_file("priv/bench/run_bench.exs")
    case r do
      {:error, e} -> IO.puts("DRAW-COMPILE-ERR " <> inspect(e))
      _ -> IO.puts("DRAW-COMPILED")
    end
  rescue
    e -> IO.puts("BENCH-RAISED " <> inspect(e))
  end' > "$LOG/draw-$i.log" 2>&1
  if grep -qaE 'error: |DRAW-COMPILE-ERR|CompileError|UndefinedFunction|segfault|beam/sctp' "$LOG/draw-$i.log"; then
    FAIL=$((FAIL + 1))
    echo "draw $i: FAIL"
    grep -aE 'error: |UndefinedFunction|workspace|is/1|crash' "$LOG/draw-$i.log" | head -5
  else
    echo "draw $i: OK"
  fi
  sleep 5
done
echo "VARIANT-RESULT: $FAIL/$N failed"
