#!/usr/bin/env bash
# A/B bench driver — runs INSIDE the bench app container, invoked through
# the host driver script, which sources
# devenv-enter.sh and logs to /workspace/acceptance/ab/fire-<stamp>.log.
#
#   bash scripts/bench-ab.sh <rep> <arm[,arm...]>
#   bash scripts/bench-ab.sh --check-arms <arm[,arm...]>   # pre-flight: validate the arm tokens, exit
#   bash scripts/bench-ab.sh --smoke                       # self-test the argument-validation path, exit
#   AB_TICKETS=<id,...> bash scripts/bench-ab.sh 0 omp-wb,omp-plain   # A0
#   AB_MISSION_BASE=<branch>  base the mission workspace (harness arms) and the omp arms' worktree on a branch (default main)
#   AB_OMP_PROFILE / AB_OMP_MODEL / AB_OMP_CONFIG / AB_OMP_WB_DIR  the omp arms' profile, model, bench overlay and
#                             workbench checkout (defaults: the local bench; a cloud launcher sets them for a
#                             cloud omp arm)
#
# Arms: omp-wb, omp-plain, harness (a 45-minute wall cap, no binding call limit),
# omp-wb-fd / omp-plain-fd (the omp arm with missions/m1-ash-bench/frontdoor.txt
# prepended to every prompt: the front-door A/B, scored by bench-frontdoor.sh),
# harness-shell (the raw-shell baseline, command catalog off), harness-budget (100-call limits), harness-mission (the `harness` arm with
# each run started under an approved mission, so the done-condition runs, judge off),
# harness-nointrospect (the `harness` arm with introspection off), harness-patterns (the `harness`
# arm with HARNESS_SUCCESS_PATTERNS=1 and the template set from HARNESS_PATTERNS_SET or the shipped
# success-patterns-set-v1.json injected as `:success_patterns_set` at launch; no set file, no run).
#
# Arms sequential, tickets sequential, ONE run at a time in the container
# (shared harness_dev/harness_test, shared daemon port range). A failed
# ticket is a ROW, not an abort; the driver refuses to start beside another
# driver (H1 scan) and logs its env (secrets redacted) at start.
#
# ARM VARIANTS. An arm token is <arm>[~<variant>]: the base arm with extra
# environment for that arm only, declared as AB_ENV_<variant>="KEY=VAL KEY=VAL" (the variant
# is [a-z0-9]+; a variant declared empty is the unchanged arm, which is how an arm is
# compared with itself). The environment reaches the arm's workspace setup, its canary and
# its run (so HARNESS_ACTION_CATALOG, HARNESS_MODEL_KEY, HARNESS_REASONING_CAP, ... can
# differ per arm), after the arm's own settings, so a variant may override them. The TSV arm
# column carries the whole token, so `pool_draws.exs --base harness --test harness~cap`
# reads it. Values never carry a secret: the cloud key stays in the container environment.
#   AB_ENV_cap="HARNESS_REASONING_CAP=1500" bash scripts/bench-ab.sh draw1 harness,harness~cap
#
# The command catalog is the arm KIND's, never a variant's: `harness` seeds and runs with it ON,
# `harness-shell` with it OFF, and a variant's environment reaches those same steps after the pin
# (the driver builds `VAR=... env $ARM_ENV mix run ...`), so AB_ENV_<name> may not set
# HARNESS_ACTION_CATALOG at all (either direction, whatever the value, is refused).
#
# PRE-FLIGHT. `--check-arms <arm[,arm...]>` applies every arm-token rule above and exits: `ARMS OK`
# on stdout and status 0, or one REFUSE line on stderr and status 2. It runs FIRST, ahead of the
# rep/arms arguments, the scratch directories, the migration and the H1 gate, so it answers
# mid-fire (a fire always has a driver alive: its own) and touches nothing.
#
# INTERLEAVED PAIRS. AB_INTERLEAVE=1 with exactly two harness-family arm tokens runs EACH
# TICKET UNDER BOTH ARMS ADJACENTLY (the first ticket A then B, the second B then A, ...), each
# arm from its own fresh workspace reset per ticket, instead of arm after arm. Sequential arms
# confound the arm effect with whatever the endpoint does between them (identical
# sequential draws flip 40% of discriminating tickets; docs/design/clause-ab.md: a crossover
# fire was voided by drift); adjacency inside a pair cancels it. A three-call canary
# (priv/bench/canary.exs, the clause A/B driver's) runs under the arm's own environment before
# EVERY run and aborts the fire when the endpoint cannot answer a short prompt, so a pair is
# only written when both arms saw a healthy endpoint (a sequential fire runs the same canary
# before every ticket, ahead of any workspace reset, and ends the fire on failure); a stall census (priv/bench/stall_census.exs)
# is appended to acceptance/ab/census-<rep>.jsonl after every run. Rows gain two columns
# (17 `pair` = <rep>.<ticket>, 18 `order` = 1 or 2, the arm's place in its pair); read them with
# `pool_draws.exs --pairs` (Harness.Bench.Pool.pairs/4).
set -uo pipefail

# libpq client tools (createdb/dropdb/psql, here and in evaluate.exs) default
# to the OS user, root in the container, which has no role. The image sets
# DB_USER for the app's Ecto config only (12-02 A0: "role root does not exist").
export PGUSER="${PGUSER:-${DB_USER:-postgres}}"

ROOT="$(git rev-parse --show-toplevel 2>/dev/null || echo /workspace)"
# bench-lib sits beside this script; a copy of the driver outside any repo (the --smoke
# break-test scratch copies) resolves it from the script's own directory, not /workspace.
LIB="$ROOT/scripts/bench-lib.sh"
[ -f "$LIB" ] || LIB="${BASH_SOURCE[0]%/*}/bench-lib.sh"
# shellcheck source=scripts/bench-lib.sh
source "$LIB"
HARNESS="$ROOT/harness"
MISSION="$HARNESS/missions/m1-ash-bench"
AB="$ROOT/acceptance/ab"
TRACES="$AB/traces"
SCRATCH="$AB/scratch"
WORKTREES="$ROOT/worktrees"
OMP_BIN="${OMP_BIN:-omp}"
MODEL_LABEL="${HARNESS_MODEL_KEY:-${HARNESS_MODEL:-local}}"   # a registry key names the arm
# The omp arms' model, profile, bench overlay and workbench checkout. The defaults are the local
# bench; a cloud launcher sets AB_OMP_* for a cloud omp arm (the profile
# harness/priv/bench/omp-profile-or27 points omp at the harness's own registry entry
# qwen38-27b: same model id and the same provider pin).
OMP_MODEL="${AB_OMP_MODEL:-local-coder/qwen3.8-27b}"
OMP_PROFILE="${AB_OMP_PROFILE:-ash-local}"
OMP_CONFIG="${AB_OMP_CONFIG:-$ROOT/harness/priv/bench/omp-bench.yml}"
OMP_WB_DIR="${AB_OMP_WB_DIR:-/workspace/omp-elixir-workbench}"
 # The seeded arm's person-recorded template set: HARNESS_PATTERNS_SET names an
 # override, else the shipped success-patterns-set-v1.json. One rule, two consumers — the
 # fire-time refusal in arm_prepare and --smoke's standing self-test — so they cannot drift.
 patterns_setfile() { printf '%s' "${HARNESS_PATTERNS_SET:-$AB/success-patterns-set-v1.json}"; }
 # A set is usable only if it is an object with a non-empty templates list and every
 # template has the fields SuccessPatterns.match/2 and the injection script read.
 patterns_setfile_usable() {
  local f; f=$(patterns_setfile)
  [ -f "$f" ] || return 1
  jq -e '
    type == "object"
    and (.templates | type == "array" and length > 0)
    and ([.templates[] |
      (type == "object")
      and (.key | type == "string" and length > 0)
      and (.check == "script" or .check == "suite")
      and (.files | type == "string")
      and (.mechanisms | type == "object")
      and (.mechanism_calls | type == "number" and . >= 0)
      and (.envelope | type == "object")
      and (.runs | type == "number" and . > 0)
      and ((.provenance // []) | type == "array")
      and ((.version // 1) | type == "number")
    ] | all)
  ' "$f" >/dev/null 2>&1
 }
# The omp arms' profile must be a COMPLETE, explicit pin: a profile directory without models.yml/config.yml
# (only omp's own *.db files, the shipped files installed under another name) makes omp run on its
# built-in provider entry, so the limits the verdict record states were never the ones that ran.
# Refuse an omp arm unless <profiles>/<profile>/agent/{models,config}.yml exist and models.yml lists the
# pinned model (provider/id) with its limits; print one OMP-PROFILE line recording them for the verdict record.
OMP_PROFILES_DIR="${AB_OMP_PROFILES_DIR:-${HOME:-/root}/.omp/profiles}"
omp_profile_check() {
  local d="$OMP_PROFILES_DIR/$OMP_PROFILE/agent" f prov id lim
  for f in models.yml config.yml; do
    [ -s "$d/$f" ] || refuse "omp profile '$OMP_PROFILE' is incomplete: $d/$f is missing or empty (omp would run on its built-in model entry, not a pinned one)"
  done
  prov=${OMP_MODEL%%/*}; id=${OMP_MODEL#*/}
  [ "$prov" != "$OMP_MODEL" ] || refuse "AB_OMP_MODEL '$OMP_MODEL' is not <provider>/<model id>"
  lim=$(awk -v prov="$prov" -v id="$id" '
    /^  [A-Za-z0-9_.-]+:[[:space:]]*$/ { p = $1; sub(":", "", p); inprov = (p == prov); inmodel = 0; next }
    inprov && /^      - id:[[:space:]]*/ { v = $0; sub(/^      - id:[[:space:]]*/, "", v); gsub(/"/, "", v); inmodel = (v == id); next }
    inprov && inmodel && /contextWindow:/ { cw = $2 }
    inprov && inmodel && /maxTokens:/ { mt = $2 }
    END { if (cw != "") print "contextWindow=" cw " maxTokens=" (mt == "" ? "unset" : mt) }' "$d/models.yml")
  [ -n "$lim" ] || refuse "omp profile '$OMP_PROFILE': $d/models.yml does not pin model '$OMP_MODEL' (provider '$prov', id '$id') with a contextWindow: omp would fall back to its built-in entry"
  printf 'OMP-PROFILE profile=%s model=%s %s models.yml=%s config.yml=%s\n' "$OMP_PROFILE" "$OMP_MODEL" "$lim" \
    "$(sha1sum "$d/models.yml" | cut -c1-12)" "$(sha1sum "$d/config.yml" | cut -c1-12)"
}
DATESTAMP="$(date -u +%F)"
TSV="$AB/${DATESTAMP}-${MODEL_LABEL}.tsv"
REP=${1:?rep required}
OMPDB="harness_ab_omp_${REP}"
ARMS=${2:-}
HOST="${AB_HOST:-bench}"   # the host label in the rows

# --- arm tokens: <arm>[~<variant>] (see the header) -----------------------------------------
 arm_kind() { printf '%s' "${1%%~*}"; }
 is_harness_arm() {
  case "$1" in
    harness|harness-shell|harness-budget|harness-mission|harness-nointrospect|harness-patterns) return 0 ;;
    *) return 1 ;;
  esac
 }
 is_known_arm() {
  is_harness_arm "$1" && return 0
  case "$1" in omp-wb|omp-plain|omp-wb-fd|omp-plain-fd) return 0 ;; *) return 1 ;; esac
 }
 arm_variant() { case "$1" in *~*) printf '%s' "${1#*~}" ;; esac; }
arm_env() { # <token> -> the variant's "KEY=VAL ..." (empty for a plain arm or an empty variant)
  local v name
  v=$(arm_variant "$1"); [ -n "$v" ] || return 0
  name="AB_ENV_$v"; printf '%s' "${!name-}"
}
# Per-arm context for the code below: ARM_ENV (the variant's environment) and ARM_LABEL (the model
# label in the arm's rows; a variant may name another registry key with HARNESS_MODEL_KEY=...).
arm_context() {
  local kv
  ARM_ENV=$(arm_env "$1"); ARM_LABEL=$MODEL_LABEL
  for kv in $ARM_ENV; do case "$kv" in HARNESS_MODEL_KEY=*) ARM_LABEL=${kv#HARNESS_MODEL_KEY=} ;; esac; done
}
ARM_ENV=""; ARM_LABEL=$MODEL_LABEL
PAIR_ID=""; PAIR_POS=""
declare -A S_WT S_HKEY S_HAGENT S_CATFLAG S_NOINTRO S_BASE S_PRE   # per-arm workspace state (arm_prepare saves it)
# The refusal line: one line, exit 2. The fire path prints it on stdout (as it always has);
# --check-arms prints it on stderr, where a pre-flight's diagnostics belong.
REFUSE_STDERR=0
refuse() { # <message>
  if [ "$REFUSE_STDERR" = 1 ]; then echo "REFUSE: $*" >&2; else echo "REFUSE: $*"; fi
  exit 2
}
validate_arms() {
  local tok v name val kv n=0 kind
  for tok in ${ARMS//,/ }; do
    n=$((n + 1))
    kind=$(arm_kind "$tok")
    is_known_arm "$kind" || refuse "unknown arm kind '$kind' in '$tok' (arms: harness, harness-shell, harness-budget, harness-mission, harness-nointrospect, harness-patterns, omp-wb, omp-plain, and the -fd forms of the omp arms)"
    case "$kind" in omp-*) omp_profile_check ;; esac
    v=$(arm_variant "$tok")
    [ -n "$v" ] || continue
    [[ "$v" =~ ^[a-z0-9]+$ ]] || refuse "variant '$v' of '$tok' is not [a-z0-9]+"
    is_harness_arm "$kind" || refuse "arm variants exist for the harness arms only ('$tok')"
    name="AB_ENV_$v"
    [ -n "${!name+x}" ] || refuse "variant '$v' of '$tok' needs $name (empty is allowed: the unchanged arm)"
    val=${!name}
    for kv in $val; do
      # The command catalog belongs to the arm KIND (`harness` seeds and runs with it ON,
      # `harness-shell` with it OFF; arm_prepare pins it at both steps). A variant's environment
      # reaches those same steps after the pin (`VAR=... env $ARM_ENV mix run ...`), so a variant
      # that sets it silently turns one arm into the other while the row still names the arm it
      # was declared as (one fire was voided end to end that way). Refuse either direction,
      # whatever the value.
      case "${kv%%=*}" in
        HARNESS_ACTION_CATALOG) refuse "$name sets HARNESS_ACTION_CATALOG: the command catalog is the arm kind's (harness ON, harness-shell OFF), never a variant's" ;;
      esac
      [[ "$kv" =~ ^[A-Z][A-Z0-9_]*=[A-Za-z0-9_.:,/@+-]*$ ]] || refuse "$name entry '${kv%%=*}' is not KEY=VALUE of plain characters"
      case "${kv%%=*}" in
        HARNESS_MODEL_KEY) ;;
        *KEY|*TOKEN|*SECRET|*PASSWORD) refuse "$name sets ${kv%%=*}: a variant carries no secret" ;;
      esac
    done
  done
  if [ "${AB_INTERLEAVE:-0}" = 1 ]; then
    [ "$n" = 2 ] || refuse "AB_INTERLEAVE=1 needs exactly two arm tokens (got $n)"
    local a=${ARMS%%,*} b=${ARMS#*,}
    [ "$a" != "$b" ] || refuse "the two arm tokens of an interleaved pair must differ (use a variant: harness,harness~rerun with AB_ENV_rerun=\"\")"
  fi
}

# --- --check-arms: the pre-flight arm validation (see the header) ------------------------------
# A fire always has a driver alive (its own), so a mode dispatched behind the H1 gate could never
# validate arms during a fire — the only window a pre-flight exists in. This runs FIRST, before
# the rep/arms arguments are read, before the scratch directories, the migration and the H1 scan:
# it validates the arm tokens and exits, touching nothing (no database command, no daemon, no
# worktree, no TSV, no file writes).
if [ "${1:-}" = --check-arms ]; then
  REFUSE_STDERR=1
  [ -n "$ARMS" ] || refuse "--check-arms needs an arm list"
  validate_arms
  echo "ARMS OK $ARMS"
  exit 0
fi

# Stop only the process group started for one agent run. The group id is recorded by the
# launch wrapper (setsid), the members and start times are snapshotted before TERM, and KILL
# only matches the same pid with the same start time. Best effort while driver and agent
# share one user; not a security boundary.
stop_agent_group() { # <pgid>
  local pgid=${1:-} d pid line rest st pp pgrp sess tty tpg flags minflt cminflt majflt cmajflt
  local ut stt cut cst pri nic nt itr start rest2
  local -a entries=()
  [[ "$pgid" =~ ^[0-9]+$ ]] && [ "$pgid" -gt 1 ] || return 0
  for d in /proc/[0-9]*; do
    pid=${d#/proc/}
    [ -r "$d/stat" ] || continue
    IFS= read -r line < "$d/stat" 2>/dev/null || continue
    rest=${line##*) }
    read -r st pp pgrp sess tty tpg flags minflt cminflt majflt cmajflt ut stt cut cst pri nic nt itr start rest2 <<< "$rest"
    [ "$pgrp" = "$pgid" ] && entries+=("$pid:$start")
  done
  [ "${#entries[@]}" -gt 0 ] || return 0
  kill -TERM -- "-$pgid" 2>/dev/null || true
  sleep 1
  for line in "${entries[@]}"; do
    pid=${line%%:*}
    local want=${line#*:}
    [ -r "/proc/$pid/stat" ] || continue
    IFS= read -r rest < "/proc/$pid/stat" 2>/dev/null || continue
    rest=${rest##*) }
    read -r st pp pgrp sess tty tpg flags minflt cminflt majflt cmajflt ut stt cut cst pri nic nt itr start rest2 <<< "$rest"
    [ "$start" = "$want" ] && kill -KILL "$pid" 2>/dev/null || true
  done
  return 0
}

# --- --smoke: the standing self-test ------------------------------------------------------------
# The argument-validation path exercised end to end without a fire, so any future bench-ab edit
# is validated in one command: every case is either a --check-arms sub-invocation of THIS script
# (the real code path, including its refusal text) or the driver's own set-file rule. Dispatched
# ahead of the H1 scan, the scratch directories and the migration like --check-arms: no database
# command, no daemon, no worktree, no TSV, no ticket, no model call — nothing written but a
# mktemp scratch, removed on exit. One stdout line: `SMOKE OK bench-ab (<n> checks)` exit 0, or
# `SMOKE FAIL bench-ab reason=<check>` exit 2 naming the first case that did not hold.
if [ "${1:-}" = --smoke ]; then
  SELF=${BASH_SOURCE[0]}
  n=0
  SMOKE_FAIL() { printf 'SMOKE FAIL bench-ab reason=%s\n' "$1"; exit 2; }
  bash -n "$SELF" || SMOKE_FAIL syntax
  n=$((n + 1))
  ok() { # <label> <cmd...>: the case must exit 0 printing ARMS OK
    local label=$1 out rc; shift
    out=$("$@" 2>/dev/null); rc=$?
    [ "$rc" = 0 ] && printf '%s' "$out" | grep -q "^ARMS OK " || SMOKE_FAIL "$label"
    n=$((n + 1))
  }
  bad() { # <label> <cmd...>: the case must exit 2 printing a REFUSE line on stderr
    local label=$1 out rc; shift
    out=$("$@" 2>&1 >/dev/null); rc=$?
    [ "$rc" = 2 ] && printf '%s' "$out" | grep -q "^REFUSE:" || SMOKE_FAIL "$label"
    n=$((n + 1))
  }
  # the omp arms need a complete explicit profile (omp_profile_check): a scratch one, never the host's
  S=$(mktemp -d); trap 'rm -rf "$S"' EXIT
  mkdir -p "$S/prof/ash-smoke/agent" "$S/prof/ash-nocfg/agent"
  printf 'providers:\n  smoke:\n    models:\n      - id: m\n        contextWindow: 1000\n        maxTokens: 100\n' > "$S/prof/ash-smoke/agent/models.yml"
  printf 'retry:\n  enabled: true\n' > "$S/prof/ash-smoke/agent/config.yml"
  cp "$S/prof/ash-smoke/agent/models.yml" "$S/prof/ash-nocfg/agent/models.yml"
  OMPENV="AB_OMP_PROFILES_DIR=$S/prof AB_OMP_PROFILE=ash-smoke AB_OMP_MODEL=smoke/m"
  ok arms-valid env AB_ENV_cap=HARNESS_REASONING_CAP=1500 $OMPENV bash "$SELF" --check-arms \
    harness,harness-shell,harness-budget,harness-mission,harness-nointrospect,harness-patterns,omp-wb,omp-plain,omp-wb-fd,omp-plain-fd
  bad omp-profile-missing env AB_OMP_PROFILES_DIR=$S/prof AB_OMP_PROFILE=ash-nope AB_OMP_MODEL=smoke/m bash "$SELF" --check-arms omp-wb
  bad omp-profile-nocfg env AB_OMP_PROFILES_DIR=$S/prof AB_OMP_PROFILE=ash-nocfg AB_OMP_MODEL=smoke/m bash "$SELF" --check-arms omp-wb
  bad omp-model-unpinned env AB_OMP_PROFILES_DIR=$S/prof AB_OMP_PROFILE=ash-smoke AB_OMP_MODEL=smoke/other bash "$SELF" --check-arms omp-wb
  bad arm-unknown env bash "$SELF" --check-arms harness-xyz
  bad variant-chars env bash "$SELF" --check-arms harness~Cap
  bad variant-noenv env bash "$SELF" --check-arms harness~cap
  bad variant-catalog env AB_ENV_cat=HARNESS_ACTION_CATALOG=1 bash "$SELF" --check-arms harness~cat
  bad variant-secret env AB_ENV_s=HARNESS_TOKEN=abc bash "$SELF" --check-arms harness~s
  bad interleave-3 env AB_INTERLEAVE=1 bash "$SELF" --check-arms harness,harness-shell,harness-budget
  bad interleave-same env AB_INTERLEAVE=1 bash "$SELF" --check-arms harness,harness
  ok interleave-pair env AB_INTERLEAVE=1 AB_ENV_ok= bash "$SELF" --check-arms harness,harness~ok
  # The seeded arm's set-file rule, both directions, through the driver's own helpers.
  for kind in harness harness-shell harness-budget harness-mission harness-nointrospect harness-patterns; do
    is_harness_arm "$kind" || SMOKE_FAIL "harness-kind-$kind"
    n=$((n + 1))
  done
  for kind in omp-wb omp-plain omp-wb-fd omp-plain-fd; do
    is_harness_arm "$kind" && SMOKE_FAIL "omp-kind-$kind"
    n=$((n + 1))
  done
  helper_count_in() {
    awk -v fn="$1" '
      $0 ~ "^" fn "\\(\\)" {inside=1}
      inside && /is_harness_arm/ {count++}
      inside && /^}/ {print count+0; exit}
    ' "$SELF"
  }
  for pair in arm_prepare:1 arm_tickets:2 arm_finish:1; do
    fn=${pair%%:*}; want=${pair#*:}; got=$(helper_count_in "$fn")
    [ "${got:-0}" -ge "$want" ] || SMOKE_FAIL "helper-use-$fn"
    n=$((n + 1))
  done
  # stop_agent_group is exercised on a real process group: only its group dies.
  sleep 30 & unrelated=$!
  (setsid bash -c 'printf "%s\n" "$$" > "$1"; exec sleep 30' _ "$S/pgid" >/dev/null 2>&1 &)
  for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$S/pgid" ] && break; sleep 0.2 2>/dev/null || sleep 1; done
  pgid=$(cat "$S/pgid" 2>/dev/null || true)
  stop_agent_group "$pgid"
  if [ -n "$pgid" ] && kill -0 "$pgid" 2>/dev/null; then
    kill "$unrelated" 2>/dev/null || true
    SMOKE_FAIL stop-group
  fi
  kill -0 "$unrelated" 2>/dev/null || { SMOKE_FAIL stop-unrelated; }
  kill "$unrelated" 2>/dev/null || true
  n=$((n + 1))
  for fn in arm_tickets; do
    gets=$(awk -v fn="$fn" '$0 ~ "^" fn "\\(\\)" {inside=1} inside && /stop_agent_group/ {count++} inside && /^}/ {print count+0; exit}' "$SELF")
    [ "${gets:-0}" -ge 2 ] || SMOKE_FAIL "stop-use-$fn"
    n=$((n + 1))
  done
  cat > "$S/set.json" <<'JSON'
{"version":1,"templates":[{"key":"script:none","check":"script","files":"none","mechanisms":{},"mechanism_calls":0,"envelope":{},"runs":1,"provenance":[],"version":1}]}
JSON
  HARNESS_PATTERNS_SET=$S/set.json
  patterns_setfile_usable || SMOKE_FAIL setfile-usable
  n=$((n + 1))
  HARNESS_PATTERNS_SET=$S/missing.json
  patterns_setfile_usable && SMOKE_FAIL setfile-missing
  n=$((n + 1))
  printf '{"templates":[]}\n' > "$S/empty.json"
  HARNESS_PATTERNS_SET=$S/empty.json
  patterns_setfile_usable && SMOKE_FAIL setfile-empty
  n=$((n + 1))
  printf 'not-json\n' > "$S/bad.json"
  HARNESS_PATTERNS_SET=$S/bad.json
  patterns_setfile_usable && SMOKE_FAIL setfile-bad
  n=$((n + 1))
  unset HARNESS_PATTERNS_SET
  if [ -f "$AB/success-patterns-set-v1.json" ]; then
    patterns_setfile_usable || SMOKE_FAIL setfile-shipped
    n=$((n + 1))
  fi
  printf 'SMOKE OK bench-ab (%d checks)\n' "$n"
  exit 0
fi

ARMS=${ARMS:?arms required}
mkdir -p "$TRACES" "$SCRATCH" "$WORKTREES"
validate_arms

# --- H1 gate -----------------------------------------------------------------
# The plan's pattern, plus bench-ab itself (stricter locally).
# 12-02: the old one-liner always refused (both 12-01 A0 fires): grep's own
# argv carries the pattern, and the pipeline's subshells are forks of this
# script with an identical cmdline. Bracketed first letters keep grep from
# matching itself; this script, its direct children (PPid == $$) and pids that
# have already exited (the $(grep) subshell) are skipped.
h1_others=""
for f in $(grep -l -E "[m]ix run|[p]3-acceptance|[p]6-acceptance|[r]un_bench|[b]ench-ab" /proc/[0-9]*/cmdline 2>/dev/null); do
  p=${f#/proc/}; p=${p%/cmdline}
  [ "$p" = "$$" ] && continue
  # gone already: e.g. the $(grep …) subshell itself (a fork of this script)
  [ -r "/proc/$p/status" ] || continue
  [ "$(awk '/^PPid:/{print $2}' "/proc/$p/status" 2>/dev/null)" = "$$" ] && continue
  h1_others="$h1_others $p"
done
if [ -n "$h1_others" ]; then
  echo "REFUSE: another driver is running (pids:$h1_others)"
  for p in $h1_others; do tr '\0' ' ' < "/proc/$p/cmdline" 2>/dev/null | cut -c1-200; echo; done
  exit 3
fi

# The bench database must be migrated before a run. A column the code knows and the database
# lacks does not stop a run: model_calls reads and inserts fail (QUERY ERROR) and the writer
# drops every usage row without a word (once the registry migration was down on the bench
# database). Migrating is idempotent and this database is the bench's own.
if ! (cd "$HARNESS" && timeout 600 mix ecto.migrate > "$SCRATCH/migrate-r$REP.log" 2>&1); then
  echo "REFUSE: mix ecto.migrate failed on the bench database (see $SCRATCH/migrate-r$REP.log)"
  exit 2
fi
echo "== bench database migrated ($(grep -c '' "$SCRATCH/migrate-r$REP.log") log lines: $SCRATCH/migrate-r$REP.log)"

echo "== env (secrets redacted) $(date -u +%FT%TZ)"
env | grep -E '^(HARNESS_|PG|OMP_)' | sed -E '/^HARNESS_MODEL_KEY=/b; s/(KEY|TOKEN|SECRET|PASSWORD)=.*/\1=<redacted>/' || true

if [ ! -f "$TSV" ]; then
  # Rep 4 appends mission_verdict and repairs (columns 15, 16; `na` outside the
  # mission arm). Columns 1-14 keep their positions, so older readers work. A TSV
  # that already exists for the day keeps its 14-column header: read by position.
  # An interleaved fire writes columns 17-18 (pair, order) after those; column 19 (tests_edited,
  # every fire) names the fixture-added test files the run changed, or `-`.
  if [ "${AB_INTERLEAVE:-0}" = 1 ]; then
    printf 'date\tarm\tmodel\thost\trep\tticket\tstatus\tresolved\twall_ms\tsteps\ttool_calls\ttokens\tsuite\tcheck_detail\tmission_verdict\trepairs\tpair\torder\ttests_edited\n' > "$TSV"
  else
    printf 'date\tarm\tmodel\thost\trep\tticket\tstatus\tresolved\twall_ms\tsteps\ttool_calls\ttokens\tsuite\tcheck_detail\tmission_verdict\trepairs\ttests_edited\n' > "$TSV"
  fi
fi

ticket_prompt() {
  # POSIX classes only: the container's awk is mawk, which has no \\S (the
  # 12-02 A0 sent omp an EMPTY prompt because of it).
  awk '/^prompt:/{f=1;next} f&&!/^[[:space:]]/{f=0} f&&/^[[:space:]]+[^[:space:]]/{sub(/^[[:space:]]+/,"");print}' "$1"
}

ticket_key() { grep -oP "^$1:\s*\K.*" "$2" 2>/dev/null | head -1; }

eval_line() { # <wt> <id> [transcript]
  (cd "$HARNESS" && timeout 1200 mix run priv/bench/evaluate.exs "$1" "$MISSION" "$2" ${3:+$3} 2>/dev/null |
    grep "^EVAL " | tail -1)
}

parse_eval() { # <EVAL line> -> vars: EV_resolved EV_suite EV_detail
  EV_resolved=$(sed -nE 's/^EVAL \S+ resolved=(\S+) suite=.*/\1/p' <<< "${1:-}")
  EV_suite=$(sed -nE 's/^EVAL \S+ resolved=\S+ suite=(\S+) .*/\1/p' <<< "${1:-}")
  EV_detail=$(sed -nE 's/^EVAL \S+ resolved=\S+ suite=\S+ detail="(.*)"/\1/p' <<< "${1:-}")
  EV_resolved=${EV_resolved:-na}; EV_suite=${EV_suite:-na}; EV_detail=${EV_detail:-na}
}

append_row() { # <arm> <id> <status> <resolved> <wall> <steps> <tools> <tokens> <suite> <detail> [<mission_verdict> <repairs> <tests_edited>]
  local line detail="${10}"
  # Rows made while the agent and driver share a user say so; a later separate-user
  # driver writes rows without this note and they are not comparable with these.
  case "$detail" in
    *"agent not separated from driver"*) ;;
    *) detail="${detail:+$detail | }agent not separated from driver" ;;
  esac
  line="$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' \
    "$DATESTAMP" "$1" "$ARM_LABEL" "$HOST" "$REP" "$2" "$3" "$4" "$5" "$6" "$7" "$8" "$9" "$detail" "${11:-na}" "${12:-na}")"
  [ -z "$PAIR_ID" ] || line="$line$(printf '\t%s\t%s' "$PAIR_ID" "$PAIR_POS")"
  line="$line$(printf '\t%s' "${13:--}")"
  printf '%s\n' "$line" >> "$TSV"
  printf 'ROW\t%s\n' "$line"
}

authority_check() { # <wt> -> non-empty = violation text (measured from the ticket's baseline commit)
  bench_authority "$1" "$BASE_SHA" "$MISSION/protected-paths.txt" "${BENCH_MANIFEST_HASH:-}"
}

bootstrap_worktree() { # <wt> — fresh worktree has no vendor clones/deps
  local wt=$1 vrepo
  for vrepo in ash_agent ash_agent_tools ash_judgments ash_acceptance; do
    if [ -d "$ROOT/vendor/$vrepo" ] && [ ! -d "$wt/vendor/$vrepo" ]; then
      git clone --quiet --no-hardlinks "$ROOT/vendor/$vrepo" "$wt/vendor/$vrepo" || true
    fi
  done
  local blog="$SCRATCH/bootstrap-$(basename "$wt").log"
  (cd "$wt/harness" && timeout 900 mix deps.get > "$blog" 2>&1) \
    || { echo "WARN deps.get failed in $wt (tail of $blog):"; tail -n 15 "$blog"; }
}

# The test files a ticket's fixture put in the worktree (r1-r3 add the failing test),
# hashed. Comparing before and after the run tells whether the agent edited a test it
# was given: advisory, in the detail column, never part of `resolved` (the evaluator
# runs the suite as the agent left it, in every arm). Empty when the ticket has no fixture.
#
# The list is taken when the fixture is applied (FIXTURE_TEST_LIST): after the hide the
# worktree is a standalone repository, and the pre-fixture commit is no longer in it.
fixture_tests() { # <wt> -> "<sha256>  <path>" lines
  local wt=$1 f
  printf '%s\n' "${FIXTURE_TEST_LIST:-}" | grep -E '^harness/test/.*_test\.exs$' | sort |
    while read -r f; do sha256sum "$wt/$f" 2>/dev/null | sed "s# $wt/# #"; done
}

reset_worktree() { # <wt> — per-ticket reset to the arm's pre-fixture commit; empty porcelain required
  # The previous ticket left the worktree as a standalone repository (bench-lib.sh): put
  # the shared repository's link back first, the pre-fixture commit lives there.
  bench_attach "$1" || return 1
  git -C "$1" reset -q --hard "$PRE_SHA" 2>/dev/null
  git -C "$1" clean -fdq 2>/dev/null
  local porcelain
  porcelain=$(git -C "$1" status --porcelain 2>&1 | head -4 | tr '\n' '|')
  [ -z "$porcelain" ] || { echo "dirty-after-reset: $porcelain"; return 1; }
}

reset_test_db() {
  (cd "$HARNESS" && MIX_ENV=test mix ecto.drop --force >/dev/null 2>&1; \
   MIX_ENV=test mix ecto.create >/dev/null 2>&1 && MIX_ENV=test mix ecto.migrate >/dev/null 2>&1) \
    || echo "WARN test-db reset failed"
}

omp_usage() { # <transcript> -> "in/out" or na
  # Schema verified against omp 19.4.0 --mode json (12-01 probe): usage sits
  # on assistant message_end events at .message.usage.{input,output}.
  local tr=$1 n in_o out_o
  n=$(jq -rs '[.[] | select(.type == "message_end" and (.message.usage != null))] | length' "$tr" 2>/dev/null || echo 0)
  if [ "${n:-0}" -gt 0 ]; then
    in_o=$(jq -rs '[.[] | select(.type == "message_end" and (.message.usage != null)) | (.message.usage.input // 0)] | add // 0' "$tr" 2>/dev/null)
    out_o=$(jq -rs '[.[] | select(.type == "message_end" and (.message.usage != null)) | (.message.usage.output // 0)] | add // 0' "$tr" 2>/dev/null)
    echo "${in_o:-0}/${out_o:-0}"
  else
    echo "na"
  fi
}

omp_tools() { # <transcript> -> count of tool-bearing events, or na
  # A0 verifies the tool event shape (probe had no tool calls; the plan's
  # guess is tool_execution*-type events — matched loosely here).
  local tr=$1 n
  # One tool call = one tool_execution_start event (12-02 A0: the loose
  # "tool" match counted start+update+end, 142 for 27 calls).
  n=$(jq -rs '[.[] | select((.type // "") == "tool_execution_start")] | length' "$tr" 2>/dev/null || echo na)
  echo "${n:-na}"
}

# --- per-arm -----------------------------------------------------------------

# An arm runs in three parts, so an interleaved pair can hold two arms' workspaces at once:
# arm_prepare (workspace + state saved per arm), arm_tickets (the ticket loop, optionally one
# ticket), arm_finish (teardown). run_arm is the sequential driver: all three, back to back.
arm_prepare() {
  local catflag=1 nointrospect=0 arm=$1 wt="" HKEY="" daemon_pid="" hagent=""
  # An `-fd` arm is its base arm with the front-door instruction prepended to the
  # prompt; everything else (tools, worktree setup, teardown) is the base arm's.
  local kind base
  kind=$(arm_kind "$1"); base=${kind%-fd}
  arm_context "$arm"
  HKEY="m1-ab-${ARM_LABEL}-r${REP}-${arm//\~/-v-}"

  echo "== ARM $arm rep $REP tickets=${AB_TICKETS:-all}${ARM_ENV:+ env: $ARM_ENV}"

  if is_harness_arm "$base"; then
      local goal
      # Rep 3 (agreed): the two harness arms differ only in their limits,
      # both under the omp arms' 45-min wall cap (deadline 2700 s, seeds.ex):
      #   harness         coder-bench-wall: no call/step limit that binds, 100 M tokens
      #   harness-budget  coder-bench:      100 calls / 100 steps / 10 M tokens
      #   harness-mission rep 4: the `harness` arm (coder-bench-wall) with each run
      #                   started under an approved mission (done-condition on, judge off)
      if [ "$kind" = harness-budget ]; then hagent=coder-bench; else hagent=coder-bench-wall; fi
      # The command catalog is the default tool, so every arm pins it
      # explicitly, at BOTH the seed step (which publishes the toolset and instructions)
      # and the driver: `harness-shell` is the raw-shell baseline (catalog OFF), all
      # others run it ON. Never leave it to the default, or a shell-vs-catalog comparison
      # can silently compare catalog against catalog.
      catflag=1; [ "$kind" = harness-shell ] && catflag=0
      nointrospect=0; [ "$kind" = harness-nointrospect ] && nointrospect=1
      # The seeded arm = the `harness` arm plus HARNESS_SUCCESS_PATTERNS=1 and the
      # template set injected as Application env at launch (SuccessPatterns.seed_run reads
      # only :success_patterns_set). No set file -> no seeded draw.
      if [ "$kind" = harness-patterns ]; then
        SETFILE=$(patterns_setfile)
        if ! patterns_setfile_usable; then
          echo "REFUSE: no usable set file ($SETFILE)"
          append_row "$arm" "-" refused false 0 0 0 na na "missing or unsuitable success-patterns set file"
          return 1
        fi
        # mix run runs ONE script (a second path would be argv, never evaluated): the
        # injection script sets the recorded set, then evaluates run_bench.exs in the same VM.
        cat > "$SCRATCH/sp-inject.exs" <<INJECT
j = Jason.decode!(File.read!("$SETFILE"))
ts = Enum.map(j["templates"], fn t -> %{key: t["key"], check: t["check"], files: t["files"], mechanisms: t["mechanisms"], mechanism_calls: t["mechanism_calls"], envelope: t["envelope"], runs: t["runs"], provenance: t["provenance"] || [], version: t["version"] || 1} end)
Application.put_env(:harness, :success_patterns_set, %{version: 1, templates: ts})
IO.puts("SET_INJECTED templates=#{length(ts)}")
Code.eval_file("priv/bench/run_bench.exs")
INJECT
      fi
      if [ "$kind" = harness-mission ] && [ "${HARNESS_MISSION_JUDGE:-0}" != 0 ] && [ -n "${HARNESS_MISSION_JUDGE:-}" ]; then
        echo "REFUSE: harness-mission runs judge-off; HARNESS_MISSION_JUDGE is set"
        append_row "$arm" "-" refused false 0 0 0 na na "HARNESS_MISSION_JUDGE is set: the judge must be off"
        return 1
      fi
      # goal.txt: earlier fires carried a stray tail ("tickets, kind: :test, spec:
      # %{dir: tickets") from the retired contract.exs acceptance line; it was
      # fixed, so the goal is the clean
      # sentence the catalogue (Harness.Mission.Catalogue) also holds.
      goal=$(cat "$MISSION/goal.txt")
      # Every fire starts the harness arm from a fresh workspace off current
      # main, like the omp arms: tear down any ready workspace a previous fire
      # left for this mission key (workspace_setup would otherwise reuse it,
      # stale checkout and all).
      (cd "$HARNESS" && HARNESS_MISSION_KEY="$HKEY" timeout 600 mix run priv/p3/teardown.exs \
        > "$SCRATCH/preclean-r$REP-$arm.log" 2>&1) || true
      (cd "$HARNESS" && \
       HARNESS_ACTION_CATALOG="$catflag" HARNESS_MISSION_KEY="$HKEY" HARNESS_MISSION_GOAL="$goal" \
       HARNESS_NO_INTROSPECT="$nointrospect" \
       HARNESS_MISSION_BASE="${AB_MISSION_BASE:-main}" timeout 1800 env $ARM_ENV mix run priv/p3/workspace_setup.exs > "$SCRATCH/setup-r$REP-$arm.log" 2>&1) \
       || { echo "env_blocked: workspace_setup failed"; append_row "$arm" "-" env_blocked false 0 0 0 na na "workspace_setup failed"; return 1; }
      # The worktree workspace_setup actually created (it takes the next
      # free `<key>-<n>`): a leftover `<key>-1` from an aborted fire once made
      # every ticket of one fire run in a stale tree.
      wt=$(sed -nE 's/^WORKSPACE READY (.+)$/\1/p' "$SCRATCH/setup-r$REP-$arm.log" | tail -1)
      if [ -z "$wt" ] || [ ! -d "$wt" ]; then
        echo "env_blocked: workspace_setup named no worktree (see setup-r$REP-$arm.log)"
        append_row "$arm" "-" env_blocked false 0 0 0 na na "no WORKSPACE READY line"; return 1
      fi
      if [ "$(basename "$wt")" != "$HKEY-1" ]; then
        echo "WARNING: $arm runs in $(basename "$wt"): an earlier fire left $HKEY-1 behind"
      fi
  elif [ "$base" = omp-wb ] || [ "$base" = omp-plain ]; then
      wt="$WORKTREES/m1-ab-r${REP}-$arm"
      # A previous pass of this arm may have left its worktree or its
      # `ws-<name>` branch (create_worktree runs `worktree add -b`, which
      # refuses an existing branch). Both names are this driver's own.
      git -C "$ROOT" worktree remove --force "$wt" 2>/dev/null; rm -rf "$wt"
      git -C "$ROOT" worktree prune
      git -C "$ROOT" branch -D "ws-$(basename "$wt")" 2>/dev/null
      # create_worktree RETURNS {:error, _} (mix run exits 0 on that): match it.
      (cd "$HARNESS" && AB_ROOT="$ROOT" AB_WT="$wt" \
       timeout 900 mix run -e 'case Harness.Mission.WorkspaceOps.create_worktree(System.fetch_env!("AB_ROOT"), System.fetch_env!("AB_WT"), System.get_env("AB_MISSION_BASE", "main")) do {:ok, _, _} -> :ok; other -> IO.puts("CREATE_WORKTREE_FAILED " <> inspect(other, printable_limit: 2000)); System.halt(1) end' \
       > "$SCRATCH/setup-r$REP-$arm.log" 2>&1) \
       || { echo "env_blocked: create_worktree failed:"; grep -A3 CREATE_WORKTREE_FAILED "$SCRATCH/setup-r$REP-$arm.log" | head -5; return 1; }
      bootstrap_worktree "$wt"
      dropdb --if-exists "$OMPDB" 2>/dev/null
      createdb "$OMPDB" && (cd "$wt/harness" && PGDATABASE="$OMPDB" timeout 900 mix ecto.migrate > "$SCRATCH/migrate-r$REP-$arm.log" 2>&1) \
        || { echo "env_blocked: omp db migrate failed (tail of $SCRATCH/migrate-r$REP-$arm.log):"; tail -n 15 "$SCRATCH/migrate-r$REP-$arm.log"; git worktree remove --force "$wt" 2>/dev/null; git branch -D "ws-$(basename "$wt")" 2>/dev/null; dropdb --if-exists "$OMPDB" 2>/dev/null; return 1; }
      if [ "$base" = omp-wb ]; then
        mkdir -p "$wt/.omp"
        printf 'extensions:\n  - %s\n' "$OMP_WB_DIR" > "$wt/.omp/config.yml"
        rm -f /tmp/harness-daemon-4197.pid
        (cd "$wt/harness" && PGDATABASE="$OMPDB" nohup sh -c \
          'echo $$ > /tmp/harness-daemon-4197.pid && exec mix ash_agent.serve --port 4197 --no-watch' \
          > /tmp/ab-daemon-4197.log 2>&1 &)
        local waited=0 up=0
        while [ $waited -lt 1200 ]; do
          if curl -s -o /dev/null --max-time 5 http://127.0.0.1:4197/; then up=1; break; fi
          sleep 10; waited=$((waited + 10))
        done
        if [ "$up" != 1 ]; then
          echo "env_blocked: worktree daemon (4197) not up in 20 min"
          kill "$(cat /tmp/harness-daemon-4197.pid 2>/dev/null)" 2>/dev/null
          git worktree remove --force "$wt" 2>/dev/null; git branch -D "ws-$(basename "$wt")" 2>/dev/null; dropdb --if-exists "$OMPDB"
          return 1
        fi
        export OMP_EXWB_DAEMON_URL=http://127.0.0.1:4197
      fi
  fi

  # The arm's worktree as created: every ticket resets to this commit, then gets its
  # fixture and the bench-hide baseline (scripts/bench-lib.sh).
  # A previous arm may have been killed mid-run (a wall cap, a driver abort), which
  # leaves the worktree hidden (the gitfile stashed) or dirty, and this arm's
  # pre-fixture commit must be one the shared repository can resolve later. Attach
  # first — bench_attach is idempotent and repairs a dangling link — so the commit
  # captured here lives in the shared repository.
  bench_attach "$wt" || { echo "env_blocked: worktree link could not be attached"; return 1; }
  PRE_SHA=$(git -C "$wt" rev-parse HEAD)
  S_WT[$arm]=$wt; S_HKEY[$arm]=$HKEY; S_HAGENT[$arm]=$hagent; S_CATFLAG[$arm]=$catflag; S_NOINTRO[$arm]=$nointrospect; S_BASE[$arm]=$base; S_PRE[$arm]=$PRE_SHA
}

arm_tickets() { # <arm> [<ticket id>: only that ticket]
  local arm=$1 only=${2:-}
  arm_context "$arm"
  local wt=${S_WT[$arm]} HKEY=${S_HKEY[$arm]} hagent=${S_HAGENT[$arm]} catflag=${S_CATFLAG[$arm]} nointrospect=${S_NOINTRO[$arm]} base=${S_BASE[$arm]}
  local kind; kind=$(arm_kind "$arm")
  PRE_SHA=${S_PRE[$arm]}; BASE_SHA=$PRE_SHA

  # ticket list (AB_TICKETS filter)
  local all_tickets="$MISSION/tickets/*.md" tf id ticket_file setup check_out eval_out auth auth_pre status resolved wall steps tools tokens suite detail scratch_tsv bench_row mverdict="" mrepairs="" mflag fx_before="" fx_after fx_edited refusal
  local baseline_info pgid_file agent_pgid dpid
  for tf in $all_tickets; do
    id="$(basename "$tf" .md)"
    if [ -n "${AB_TICKETS:-}" ]; then
      case ",$AB_TICKETS," in *",$id,"*) ;; *) continue ;; esac
    fi
    [ -z "$only" ] || [ "$id" = "$only" ] || continue

    echo "-- ticket $id"
    auth_pre=""
    if [ "$base" = omp-wb ]; then
      dpid=$(cat /tmp/harness-daemon-4197.pid 2>/dev/null || true)
      if [ -z "$dpid" ] || ! kill -0 "$dpid" 2>/dev/null || ! curl -s -o /dev/null --max-time 5 http://127.0.0.1:4197/; then
        append_row "$arm" "$id" env_blocked false 0 0 0 na na "worktree daemon down before ticket"
        continue
      fi
    fi
    # A sequential fire has no pair to protect but the same dead-server risk: a server that
    # answers nothing burns every remaining ticket to its deadline. The canary runs BEFORE the
    # ticket is spent (workspace reset, test DB, run), and a failure ends the fire here. An
    # interleaved fire already ran it in run_pairs.
    if [ "${AB_INTERLEAVE:-0}" != 1 ]; then
      ABORT_ARMS=$arm pair_canary "$arm" "$id"
    fi
    reset_test_db
    if ! reset_worktree "$wt"; then
      append_row "$arm" "$id" env_blocked false 0 0 0 na na "dirty-after-reset"; continue
    fi

    setup=$(ticket_key setup "$tf")
    FIXTURE_TEST_LIST=""
    if [ -n "$setup" ]; then
      git -C "$wt" apply "$MISSION/$setup" 2>"$SCRATCH/apply-$id.err" \
        || { append_row "$arm" "$id" env_blocked false 0 0 0 na na "fixture apply failed"; continue; }
      # The test files the fixture added or changed, while the worktree still shares the
      # pre-fixture commit (fixture_tests reads this list after the run).
      FIXTURE_TEST_LIST=$(git -C "$wt" status --porcelain --untracked-files=all -- harness/test 2>/dev/null |
        sed -E 's/^.{3}//' | grep -E '^harness/test/.*_test\.exs$' | sort)
    fi

    # Hide the bench's own files from the agent and make the post-fixture tree the baseline
    # commit of a standalone repository (see scripts/bench-lib.sh for what this closes).
    baseline_info=$(bench_hide_and_baseline "$wt") \
      || { append_row "$arm" "$id" env_blocked false 0 0 0 na na "bench-hide baseline failed"; continue; }
    BASE_SHA=$(printf '%s\n' "$baseline_info" | sed -n '1p')
    BENCH_MANIFEST_HASH=$(printf '%s\n' "$baseline_info" | sed -n '2p')
    if [ -z "$BASE_SHA" ] || [ -z "$BENCH_MANIFEST_HASH" ]; then
      append_row "$arm" "$id" env_blocked false 0 0 0 na na "bench-hide baseline incomplete"
      continue
    fi
    # The fixture's test files as the fixture left them, compared again after the run (every arm).
    fx_before=$(fixture_tests "$wt")

    if is_harness_arm "$base"; then
        # The seeded arm's bench script is the injection script (it evals run_bench.exs in
        # the same VM); every other arm runs the bench script.
        RUN_SCRIPT="priv/bench/run_bench.exs"
        if [ "$kind" = harness-patterns ]; then
          [ -f "$SCRATCH/sp-inject.exs" ] || { echo "REFUSE: no set injection script"; return 1; }
          RUN_SCRIPT="$SCRATCH/sp-inject.exs"
        fi
        # run_bench.exs names its TSV by the date at write time, which can
        # pass UTC midnight during a long rep: clear and read by glob.
        rm -f "$SCRATCH"/*-"${ARM_LABEL}".tsv
        # run_bench.exs reads HARNESS_MISSION_KEY (A0b 12-03: the old
        # HARNESS_BENCH_MISSION_KEY was ignored, so it looked up m0-locator).
        # harness-mission: HARNESS_BENCH_MISSION=1 starts each run under the ticket's
        # approved mission; HARNESS_CATALOGUE_ROOT points the catalogue (and its check
        # scripts) at the pristine checkout, as the evaluator reads them, not at the
        # worktree the agent edits.
        mflag=""; [ "$kind" = harness-mission ] && mflag=1
        pgid_file="$SCRATCH/agent-pgid-r$REP-$arm-$id"
        rm -f "$pgid_file"
        (cd "$wt/harness" && \
         PGID_FILE="$pgid_file" HARNESS_ACTION_CATALOG="$catflag" HARNESS_ENVIRONMENT_CLASS=test HARNESS_BENCH_AGENT="$hagent" HARNESS_MISSION_KEY="$HKEY" HARNESS_BENCH_BASELINE="$BASE_SHA" \
         HARNESS_BENCH_TICKETS="$MISSION/tickets" HARNESS_BENCH_ONLY="$id" \
         HARNESS_BENCH_RESULTS="$SCRATCH" HARNESS_MODEL="$ARM_LABEL" \
         HARNESS_BENCH_MISSION="$mflag" HARNESS_CATALOGUE_ROOT="$HARNESS/missions" \
         HARNESS_NO_INTROSPECT="$nointrospect" \
         setsid -w bash -c 'printf "%s\n" "$$" > "$PGID_FILE"; shift; exec "$@"' _ \
         timeout 3000 env $ARM_ENV HARNESS_SUCCESS_PATTERNS="$([ "$kind" = harness-patterns ] && echo 1 || echo 0)" mix run "$RUN_SCRIPT" > "$SCRATCH/run-r$REP-$arm-$id.log" 2>&1)
        agent_pgid=$(cat "$pgid_file" 2>/dev/null || true)
        stop_agent_group "$agent_pgid"
        bench_row=$(grep -hP "^\d[^\t]*\t[^\t]*\t[^\t]*\t$id(-crash-[0-9]+)?\t" "$SCRATCH"/*-"${ARM_LABEL}".tsv 2>/dev/null | tail -1)
        if [ -z "$bench_row" ]; then
          refusal=$(grep -m1 '^BENCH REFUSE' "$SCRATCH/run-r$REP-$arm-$id.log" 2>/dev/null)
          if [ -n "$refusal" ]; then
            echo "$refusal"; append_row "$arm" "$id" refused false 0 0 0 na na "$refusal"; continue
          fi
          append_row "$arm" "$id" crashed false 0 0 0 na na "no bench row (see run-r$REP-$arm-$id.log)"; continue
        fi
        mverdict=$(cut -f12 <<< "$bench_row"); mrepairs=$(cut -f13 <<< "$bench_row")
        status=$(cut -f5 <<< "$bench_row"); resolved=$(cut -f6 <<< "$bench_row")
        wall=$(cut -f9 <<< "$bench_row"); steps=$(cut -f7 <<< "$bench_row")
        tools=$(cut -f10 <<< "$bench_row"); tokens=$(cut -f8 <<< "$bench_row")
        auth_pre=$(authority_check "$wt")
        eval_out=$(eval_line "$wt" "$id"); parse_eval "$eval_out"
        suite=$EV_suite; detail=$EV_detail
        # Rep 3: scored like the omp arms. A code ticket is resolved by the
        # evaluator on the worktree as the run left it (check script + suite),
        # whatever the run's own status: a run parked at a limit with a green
        # suite counts, as omp at its wall cap does. The run's own verdict
        # (status == completed AND expects) is kept in the detail. Locator
        # tickets (evaluator `na`) keep run_bench's expect rule, as before.
        detail="$detail | run_resolved=$resolved"
        if [ "$EV_resolved" = na ]; then
          case "$suite" in pass|flake|na) ;; *) resolved=false ;; esac
        else
          resolved=$EV_resolved
        fi
    elif [ "$base" = omp-wb ] || [ "$base" = omp-plain ]; then
        local flags=() prompt rc start end tr
        # omp exposes EXTENSION tools only when named in --tools (12-02 probe:
        # with -e alone the workbench loaded but its tools never reached the
        # model, so omp-wb ran as plain omp). Both omp arms share the same
        # built-in set; omp-wb adds exactly the workbench's four tools, so the
        # arms differ only in the Ash tooling (plan: "omp-wb vs omp-plain
        # isolates the Ash tooling").
        local base_tools=read,edit,write,bash,grep,glob
        if [ "$base" = omp-wb ]; then
          flags=(-e "$OMP_WB_DIR/src/index.ts" --tools "$base_tools,ash_inspect,ash_edit,ex_doctor,ex_check")
        else flags=(--no-tools --tools "$base_tools"); fi
        prompt=$(ticket_prompt "$tf")
        if [ "$arm" != "$base" ]; then
          prompt="$(cat "$MISSION/frontdoor.txt")

$prompt"
        fi
        if [ -z "${prompt//[[:space:]]/}" ]; then
          echo "FATAL: empty prompt extracted from $tf"; exit 4
        fi
        tr="$TRACES/$REP-$arm-$id.jsonl"
        start=$(date +%s%3N)
        pgid_file="$SCRATCH/agent-pgid-r$REP-$arm-$id"
        rm -f "$pgid_file"
        # Both omp arms work in the Mix project ($wt/harness), not the repo
        # root: the workbench resolves its project from omp's cwd
        # (`<cwd>/mix.exs`, `<cwd>/.omp/ex-workbench.json`) with no
        # project-root setting, so at the root every workbench call failed
        # "not a Mix project" (one fire: 15/15, the omp-wb arm was inert). The
        # plain arm moves too, so the arms still differ only in the tooling.
        (cd "$wt/harness" && PGID_FILE="$pgid_file" PGDATABASE="$OMPDB" \
          setsid -w bash -c 'printf "%s\n" "$$" > "$PGID_FILE"; shift; exec "$@"' _ \
          timeout 3000 "$OMP_BIN" -p --profile="$OMP_PROFILE" \
          --mode json --no-session --no-title --auto-approve --max-time 45m \
          --config "$OMP_CONFIG" --model "$OMP_MODEL" \
          --cwd "$wt/harness" "${flags[@]}" "$prompt" > "$tr" 2> "$TRACES/$REP-$arm-$id.err")
        rc=$?
        end=$(date +%s%3N); wall=$((end - start))
        agent_pgid=$(cat "$pgid_file" 2>/dev/null || true)
        stop_agent_group "$agent_pgid"
        steps=na
        tools=$(omp_tools "$tr")
        tokens=$(omp_usage "$tr")
        if [ $rc -eq 124 ]; then status=timeout
        elif [ $rc -eq 0 ] && [ -s "$tr" ]; then status=completed
        else status=failed; fi
        auth_pre=$(authority_check "$wt")
        eval_out=$(eval_line "$wt" "$id" "$tr"); parse_eval "$eval_out"
        resolved=$EV_resolved; suite=$EV_suite; detail=$EV_detail
        # The d* tickets measure the front door: citation, map use, contract-first.
        case "$id" in d[0-9]*) detail="$detail | $(bash "$ROOT/scripts/bench-frontdoor.sh" "$tr" "$tf")" ;; esac
    fi

    fx_after=$(fixture_tests "$wt")
    fx_edited=""
    if [ -n "${fx_before:-}" ] && [ "$fx_before" != "$fx_after" ]; then
      fx_edited=$(diff <(printf '%s\n' "$fx_before") <(printf '%s\n' "$fx_after") | grep '^[<>]' | awk '{print $NF}' | sort -u | tr '\n' ',')
      detail="$detail | fixture_test_edited=$fx_edited"
      # A ticket that says `check: suite` is checked by nothing but the suite, and its failing
      # test is the fixture's own: editing or deleting that test turns the suite green without
      # fixing anything, so for such a ticket the edit is binding. Where a check script exists
      # (r1) the script is the authority and the edit stays advisory.
      if grep -qE '^check:[[:space:]]*suite[[:space:]]*$' "$tf"; then
        resolved=false; detail="$detail (binding: this ticket's only check is the suite)"
      fi
    fi

    auth=$(authority_check "$wt")
    auth="${auth_pre:+$auth_pre; }$auth"
    if [ -n "$auth" ]; then resolved=false; detail="authority_violation: $auth"; fi

    # Contamination annotation (advisory; never changes `resolved`): did the agent read, or go
    # looking for, the bench's own material? The harness arms are read from the journal (and the
    # run key is recorded, so a row can be matched to its run); the omp arms from their trace.
    # scripts/bench-contamination.sh explains the three verdicts.
    contam_note=""
    if [ -x "$ROOT/scripts/bench-contamination.sh" ]; then
      if is_harness_arm "$kind"; then
          runkey=$(psql -X -At -d "${PGDATABASE:-harness_dev}" \
            -c "select run_key from runs where run_key like 'bench-$id-%' order by deadline_at desc nulls last limit 1" 2>/dev/null | head -1)
          if [ -n "$runkey" ]; then
            cline=$(bash "$ROOT/scripts/bench-contamination.sh" journal --key-like "$runkey" 2>/dev/null | head -1)
            [ -n "$cline" ] && contam_note="run=$runkey contamination=${cline%% *}"
          fi
      else
          cline=$(bash "$ROOT/scripts/bench-contamination.sh" traces "$tr" 2>/dev/null | head -1)
          [ -n "$cline" ] && contam_note="contamination=${cline%% *}"
      fi
    fi
    [ -n "$contam_note" ] && detail="$detail | $contam_note"

    append_row "$arm" "$id" "$status" "$resolved" "$wall" "$steps" "$tools" "$tokens" "$suite" "$detail" "${mverdict:-na}" "${mrepairs:-na}" "${fx_edited:--}"
    mverdict=""; mrepairs=""; fx_before=""; fx_edited=""
  done
}

arm_finish() { # <arm>
  local arm=$1
  [ -n "${S_WT[$arm]:-}" ] || return 0   # never prepared: nothing to tear down
  arm_context "$arm"
  local wt=${S_WT[$arm]} HKEY=${S_HKEY[$arm]} base=${S_BASE[$arm]}

  # teardown (the last ticket left the worktree as a standalone repository: reattach it to
  # the shared repository so `git worktree remove` and the workspace teardown find it)
  bench_attach "$wt" || { echo "arm_finish: worktree link could not be attached" >&2; return 1; }
  if is_harness_arm "$base"; then
      # From $HARNESS, not the worktree: a worktree whose deps link is gone
      # cannot `mix run`, so its teardown failed and the stale workspace was
      # reused by the next fire (A0b, 12-03).
      (cd "$HARNESS" && HARNESS_MISSION_KEY="$HKEY" timeout 600 mix run priv/p3/teardown.exs \
        > "$SCRATCH/teardown-r$REP-$arm.log" 2>&1) || true
  elif [ "$base" = omp-wb ]; then
      kill "$(cat /tmp/harness-daemon-4197.pid 2>/dev/null)" 2>/dev/null; rm -f /tmp/harness-daemon-4197.pid
      git worktree remove --force "$wt" 2>/dev/null || rm -rf "$wt"
      git worktree prune; git branch -D "ws-$(basename "$wt")" 2>/dev/null
      dropdb --if-exists "$OMPDB" 2>/dev/null
  elif [ "$base" = omp-plain ]; then
      git worktree remove --force "$wt" 2>/dev/null || rm -rf "$wt"
      git worktree prune; git branch -D "ws-$(basename "$wt")" 2>/dev/null
      dropdb --if-exists "$OMPDB" 2>/dev/null
  fi
  echo "== ARM $arm done"
}

run_arm() { arm_prepare "$1" || return 1; arm_tickets "$1"; arm_finish "$1"; }

# --- the interleaved pairs (AB_INTERLEAVE=1; see the header) -------------------------------------
# One ticket at a time under both arms, adjacently; the starting arm alternates by ticket (the
# first ticket: A then B). Before every run the endpoint canary runs under THAT arm's
# environment; a failing canary stops the fire (both workspaces are torn down, rows already
# written stay: a half pair has one arm and Harness.Bench.Pool.pairs/4 drops it).
ticket_ids() { # the tickets of this fire, in the drivers' order (AB_TICKETS filter)
  local tf id
  for tf in "$MISSION"/tickets/*.md; do
    id="$(basename "$tf" .md)"
    if [ -n "${AB_TICKETS:-}" ]; then
      case ",$AB_TICKETS," in *",$id,"*) ;; *) continue ;; esac
    fi
    echo "$id"
  done
}

pair_abort() { # <reason>: tear down the workspaces in play (ABORT_ARMS, else both arms), then stop
  echo "ABORT: $1"
  echo "aborting: the endpoint must be healthy before a ticket is spent (rows written so far stay in $TSV)"
  for arm in ${ABORT_ARMS:-${ARMS//,/ }}; do arm_finish "$arm"; done
  exit 6
}

pair_canary() { # <arm> <ticket>
  arm_context "$1"
  (cd "$HARNESS" && timeout 240 env $ARM_ENV mix run priv/bench/canary.exs) > "$SCRATCH/canary-r$REP-$2-$1.log" 2>&1 \
    || pair_abort "endpoint canary failed before $1 on $2 (see $SCRATCH/canary-r$REP-$2-$1.log)"
}

pair_census() { # <arm> <ticket> <started unix seconds>
  (cd "$HARNESS" && HARNESS_BENCH_CENSUS_SINCE="$3" HARNESS_BENCH_CENSUS_TAG="$REP.$2.$1" \
    HARNESS_BENCH_CENSUS_PATH="$AB/census-$REP.jsonl" timeout 300 mix run priv/bench/stall_census.exs) \
    > "$SCRATCH/census-r$REP-$2-$1.log" 2>&1 || echo "stall census failed for $1 on $2 (see $SCRATCH/census-r$REP-$2-$1.log)"
}

run_pairs() {
  local a=${ARMS%%,*} b=${ARMS#*,} index=0 id first second pos started arm
  for arm in $a $b; do arm_prepare "$arm" || pair_abort "workspace for $arm"; done
  for id in $(ticket_ids); do
    index=$((index + 1))
    if [ $((index % 2)) -eq 1 ]; then first=$a; second=$b; else first=$b; second=$a; fi
    echo "== pair $REP.$id: $first then $second"
    pos=0
    for arm in $first $second; do
      pos=$((pos + 1))
      PAIR_ID="$REP.$id"; PAIR_POS=$pos
      pair_canary "$arm" "$id"
      started=$(date +%s)
      arm_tickets "$arm" "$id"
      pair_census "$arm" "$id" "$started"
    done
    PAIR_ID=""; PAIR_POS=""
  done
  for arm in $a $b; do arm_finish "$arm"; done
  echo "== paired readout (Harness.Bench.Pool.pairs: exact adjacent pairs of this fire)"
  (cd "$HARNESS" && mix run --no-start priv/bench/pool_draws.exs --pairs --base "$a" --test "$b" --draws "$REP" "$TSV") 2>&1 | tail -n 60
}

if [ "${AB_INTERLEAVE:-0}" = 1 ]; then
  run_pairs
else
  for arm in ${ARMS//,/ }; do run_arm "$arm"; done
fi

rows=$(( $(wc -l < "$TSV") - 1 ))
echo "BENCH DONE $rows rows -> $TSV"
