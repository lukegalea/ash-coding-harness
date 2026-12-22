#!/usr/bin/env bash
# Refusal tests for scripts/cq-sandbox.sh. Every refusal must exit 2 and start nothing; the two
# positive cases at the end show the refusals are not just a sandbox that never runs. Needs Docker
# and the runner image (scripts/cq-sandbox.sh images). Uses its own run id and a scratch state
# directory, and removes only the containers and networks labelled with that run. No sealed material
# is read: the "sealed" directories here are fakes.
#
#   scripts/cq-sandbox-test.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SB="$HERE/cq-sandbox.sh"
T="$(mktemp -d)"
export CQ_SANDBOX_STATE="$T/state"
RUN="rt-$$"
fails=0; n=0
cleanup() { bash "$SB" down "$RUN" --purge >/dev/null 2>&1; rm -rf "$T"; }
trap cleanup EXIT

expect() { # <want-exit> <label> <pattern|-> <args...>
  local want=$1 label=$2 pat=$3; shift 3
  n=$((n+1))
  out=$("$@" 2>&1 </dev/null); got=$?
  if [ "$got" != "$want" ]; then
    echo "FAIL $label: want exit $want, got $got"; printf '%s\n' "$out" | tail -5 | sed 's/^/     | /'; fails=$((fails+1))
  elif [ "$pat" != - ] && ! printf '%s\n' "$out" | grep -qE -- "$pat"; then
    echo "FAIL $label: output does not match /$pat/"; printf '%s\n' "$out" | tail -5 | sed 's/^/     | /'; fails=$((fails+1))
  else echo "ok   $label (exit $got)"; fi
}
no_containers() { # <label> : the run has no container of any role
  n=$((n+1))
  if [ -z "$(docker ps -aq --filter "label=cq-sandbox.run=$RUN" --filter label=cq-sandbox.role=builder --filter label=cq-sandbox.role=grader)" ] &&
     [ -z "$(docker ps -aq --filter "label=cq-sandbox.run=$RUN" --filter label=cq-sandbox.role=grader)" ] &&
     [ -z "$(docker ps -aq --filter "label=cq-sandbox.run=$RUN" --filter label=cq-sandbox.role=builder)" ]; then
    echo "ok   $1"; else echo "FAIL $1: a builder or grading container exists"; fails=$((fails+1)); fi
}

docker version >/dev/null 2>&1 || { echo "FATAL docker is not reachable"; exit 2; }

WT="$T/wt"; mkdir -p "$WT"
FAKE="$T/sealed-fake"; mkdir -p "$FAKE/inner"
printf '# m\nfake-marker-000\n' > "$FAKE/markers.txt"
printf 'draw_id\tspent_at\treason\tchange_ref\treplaced_by\n' > "$FAKE/spent.tsv"
: > "$FAKE/.cq-sealed-clone"
mkdir -p "$CQ_SANDBOX_STATE"; realpath "$FAKE" > "$CQ_SANDBOX_STATE/sealed-dirs"
UNSTAMPED="$T/sealed-unstamped"; mkdir -p "$UNSTAMPED"; cp "$FAKE/markers.txt" "$FAKE/spent.tsv" "$UNSTAMPED/"
HOLDER="$T/holder"; mkdir -p "$HOLDER/a/b"; : > "$HOLDER/a/b/.cq-sealed-clone"

# --- argument refusals
expect 2 "no subcommand"                    'usage|cq-sandbox'  bash "$SB"
expect 2 "unknown subcommand"               -                   bash "$SB" frobnicate
expect 2 "run id with capitals"             'run id'            bash "$SB" up Bad_Id
expect 2 "run id too long"                  'run id'            bash "$SB" up "$(printf 'a%.0s' {1..40})"
expect 2 "empty run id"                     'run id'            bash "$SB" status ""
echo 'CQ_SANDBOX_FORWARDER_IMAGE=nginxinc/nginx-unprivileged:stable-alpine' > "$T/unpinned.env"
expect 2 "forwarder not pinned by digest"   'digest'            env CQ_SANDBOX_IMAGES_ENV="$T/unpinned.env" bash "$SB" up "$RUN"
expect 2 "fetch-sealed without the repo"    'CQ_SEALED_REPO'    env -u CQ_SEALED_REPO bash "$SB" fetch-sealed "$T/clone"
expect 2 "fetch-sealed with a malformed repo" 'owner'           env CQ_SEALED_REPO='not a repo' bash "$SB" fetch-sealed "$T/clone"
expect 2 "fetch-sealed into a non-empty dir" 'not empty'        env CQ_SEALED_REPO=owner/name bash "$SB" fetch-sealed "$FAKE"

# --- before the run is up
expect 2 "builder before up"                'not up'            bash "$SB" builder "$RUN" "$WT" -- true
expect 2 "grade before up"                  'not up'            bash "$SB" grade "$RUN" "$WT" "$FAKE" -- true
no_containers "nothing started before up"

bash "$SB" up "$RUN" >/dev/null || { echo "FATAL cannot bring the run up"; exit 2; }
expect 2 "up twice"                         'exists'            bash "$SB" up "$RUN"

# --- credentials and environment
export GH_TOKEN=fake GITHUB_TOKEN=fake SOME_TOKEN=fake OK_VAR=fine
unset NOT_SET_ANYWHERE
expect 2 "--env GH_TOKEN"                   'never passed'      bash "$SB" builder "$RUN" "$WT" --env GH_TOKEN -- true
expect 2 "--env GITHUB_TOKEN"               'never passed'      bash "$SB" builder "$RUN" "$WT" --env GITHUB_TOKEN -- true
expect 2 "--env *_TOKEN"                    'never passed'      bash "$SB" builder "$RUN" "$WT" --env SOME_TOKEN -- true
expect 2 "--env allowed then denied: still refused" 'never passed' bash "$SB" builder "$RUN" "$WT" --env OK_VAR --env GH_TOKEN -- true
expect 2 "--env of an unset variable"       'not set'           bash "$SB" builder "$RUN" "$WT" --env NOT_SET_ANYWHERE -- true
expect 2 "--env with a value, not a name"   'variable name'     bash "$SB" builder "$RUN" "$WT" --env OK_VAR=x -- true

# --- sealed material never reaches the builder
expect 2 "worktree inside a sealed clone"   'overlaps sealed'   bash "$SB" builder "$RUN" "$FAKE/inner" -- true
expect 2 "worktree holding a sealed clone"  'sealed'            bash "$SB" builder "$RUN" "$T" -- true
expect 2 "harness holding a sealed clone"   'holds a sealed clone' bash "$SB" builder "$RUN" "$WT" --harness "$HOLDER" -- true
expect 2 "builder with no command"          'command'           bash "$SB" builder "$RUN" "$WT" --
expect 2 "grade on a dir fetch-sealed did not make" 'not a clone made by fetch-sealed' bash "$SB" grade "$RUN" "$WT" "$UNSTAMPED" -- true
expect 2 "grade with the worktree inside the sealed clone" 'overlaps the sealed' bash "$SB" grade "$RUN" "$FAKE/inner" "$FAKE" -- true
no_containers "nothing started by a refusal"

# --- order: grading only after the build has ended
bash "$SB" builder "$RUN" "$WT" --detach -- sleep 300 >/dev/null || { echo "FATAL cannot start a detached builder"; exit 2; }
expect 2 "grade while the builder exists"   'has not ended'     bash "$SB" grade "$RUN" "$WT" "$FAKE" -- true
expect 2 "a second builder"                 'builder container' bash "$SB" builder "$RUN" "$WT" -- true
docker stop -t 1 "cq-sb-$RUN-builder" >/dev/null
expect 2 "grade while a stopped builder still exists" 'has not ended' bash "$SB" grade "$RUN" "$WT" "$FAKE" -- true
docker rm -f "cq-sb-$RUN-builder" >/dev/null
expect 0 "grade after the build ended"      -                   bash "$SB" grade "$RUN" "$WT" "$FAKE" -- true
expect 2 "builder after grading"            'has been graded'   bash "$SB" builder "$RUN" "$WT" -- true
rm -f "$CQ_SANDBOX_STATE/runs/$RUN/graded"

# --- a network that lost its isolation is refused
docker network disconnect -f "cq-sb-$RUN-build" "cq-sb-$RUN-fwd" >/dev/null
docker network rm "cq-sb-$RUN-build" >/dev/null
docker network create --internal --label cq-sandbox=1 --label "cq-sandbox.run=$RUN" --label cq-sandbox.role=network "cq-sb-$RUN-build" >/dev/null
docker network connect "cq-sb-$RUN-build" "cq-sb-$RUN-fwd"
expect 2 "build network with a host gateway" 'not up'           bash "$SB" builder "$RUN" "$WT" -- true
no_containers "nothing started on an unisolated network"

# --- positive: the sandbox does run
bash "$SB" down "$RUN" >/dev/null; bash "$SB" up "$RUN" >/dev/null
expect 0 "builder runs a command"           'cq-builder'        bash "$SB" builder "$RUN" "$WT" -- hostname

bash "$SB" down "$RUN" --purge >/dev/null
n=$((n+1))
if [ -z "$(docker ps -aq --filter "label=cq-sandbox.run=$RUN")$(docker network ls -q --filter "label=cq-sandbox.run=$RUN")" ]; then
  echo "ok   down removes the run's containers and networks"; else echo "FAIL down left containers or networks"; fails=$((fails+1)); fi

echo "$((n-fails))/$n passed"
[ "$fails" = 0 ]
