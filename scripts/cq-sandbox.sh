#!/usr/bin/env bash
# The grading sandbox for the competency-question challenges, on Docker.
#
#   scripts/cq-sandbox.sh images                       build the runner image, pull the forwarder
#   scripts/cq-sandbox.sh up <run>                     networks and the egress forwarder of one run
#   scripts/cq-sandbox.sh builder <run> <worktree> [--harness DIR] [--env NAME]... [--detach] -- <cmd...>
#   scripts/cq-sandbox.sh fetch-sealed <dir>           grading side, on the host: clone the sealed repository
#   scripts/cq-sandbox.sh grade <run> <worktree> <sealed-dir> [--harness DIR] [--out DIR] [--env NAME]... -- <cmd...>
#   scripts/cq-sandbox.sh status <run>
#   scripts/cq-sandbox.sh down <run> [--purge]         remove the run's containers and networks (and its state)
#   scripts/cq-sandbox.sh remove-images                remove the runner images this script built
#
# What it guarantees (harness/priv/bench/ontology/sandbox/README.md has the reasons):
#   * The builder container has no sealed mount, no credentials, no Docker socket, no route out and
#     no DNS for outside names. Its one way out is the egress forwarder, a TLS pass-through that
#     forwards a connection only when the name in its TLS hello is the model endpoint (openrouter.ai,
#     port 443); every other name, no name, or anything not TLS is dropped.
#   * The sealed material is cloned on the host, by the grading step, with the operator's own
#     credentials (CQ_SEALED_REPO=<owner>/<name>; the public harness never names it), and reaches
#     only the grading container, read-only at /sealed, after the run's builder container is gone.
#   * The grading container works on a copy of the frozen worktree, on its own internal network,
#     with the same egress limit, and holds no credentials either.
#   * Every refusal exits 2 before anything starts. Nothing it could not check is treated as allowed.
#
# Containers and networks carry the labels cq-sandbox=1, cq-sandbox.run=<run>, cq-sandbox.role=<role>;
# `down` removes only those. State (copies, outputs, stamps) lives in CQ_SANDBOX_STATE (default
# ${XDG_STATE_HOME:-$HOME/.local/state}/cq-sandbox), never in a repository.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SANDBOX_DIR="$HERE/../harness/priv/bench/ontology/sandbox"
DOCKERFILE="$SANDBOX_DIR/runner.Dockerfile"
IMAGES_ENV="${CQ_SANDBOX_IMAGES_ENV:-$SANDBOX_DIR/images.env}"
EGRESS_CONF="$SANDBOX_DIR/egress.conf"
STATE="${CQ_SANDBOX_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/cq-sandbox}"

# The one host the containers reach, on 443 only. A constant, not configuration: changing it is a diff.
readonly EGRESS_HOST=openrouter.ai
# Environment variables that are never passed into a container, whatever --env asks for.
readonly ENV_DENY='^(GH_.*|GITHUB_.*|GIT_.*|SSH_.*|CQ_SEALED.*|DOCKER_.*|AWS_.*|GOOGLE_.*|.*_TOKEN|.*PASSWORD.*)$'

die() { echo "cq-sandbox: $*" >&2; exit 2; }
usage() { sed -n 2,13p "$0" >&2; exit 2; }

# --- pins -------------------------------------------------------------------------------------
load_pins() {
  [ -r "$IMAGES_ENV" ] || die "cannot read $IMAGES_ENV"
  FORWARDER_IMAGE=$(sed -n 's/^CQ_SANDBOX_FORWARDER_IMAGE=//p' "$IMAGES_ENV" | tail -1)
  [[ "$FORWARDER_IMAGE" =~ @sha256:[0-9a-f]{64}$ ]] || die "the forwarder image is not pinned by digest in $IMAGES_ENV"
  grep -qE '^ARG BASE=[^ ]+@sha256:[0-9a-f]{64}$' "$DOCKERFILE" || die "the runner base is not pinned by digest in $DOCKERFILE"
  RUNNER_IMAGE="cq-sandbox-runner:$(sha256sum "$DOCKERFILE" | cut -c1-12)"
  # The forwarder's allow-list must name exactly the one endpoint this script pins the model host to.
  [ -r "$EGRESS_CONF" ] || die "cannot read $EGRESS_CONF"
  local names
  names=$(awk '/map \$ssl_preread_server_name/ {inmap=1; next} inmap && /}/ {inmap=0} inmap' "$EGRESS_CONF" |
    sed -e 's/#.*//' | awk 'NF && $1 != "hostnames;" && $1 != "default" {print $1}')
  [ "$names" = "$EGRESS_HOST" ] || die "the forwarder allow-list in $EGRESS_CONF is not exactly $EGRESS_HOST"
}

docker_ok() { docker version --format '{{.Server.Version}}' >/dev/null 2>&1 || die "docker is not reachable"; }

check_run() {
  [[ "${1:-}" =~ ^[a-z0-9][a-z0-9-]{0,30}$ ]] || die "run id must be 1-31 of [a-z0-9-], starting alphanumeric: '${1:-}'"
}

names() { # <run>
  RUN=$1
  NET_BUILD="cq-sb-$RUN-build"; NET_GRADE="cq-sb-$RUN-grade"; NET_EGRESS="cq-sb-$RUN-egress"
  C_FWD="cq-sb-$RUN-fwd"; C_BUILDER="cq-sb-$RUN-builder"; C_GRADER="cq-sb-$RUN-grader"
  RUN_STATE="$STATE/runs/$RUN"
}

labels() { # <role>
  printf -- '--label\ncq-sandbox=1\n--label\ncq-sandbox.run=%s\n--label\ncq-sandbox.role=%s\n' "$RUN" "$1"
}

real() { realpath -e -- "$1" 2>/dev/null; }

# inside <a> <b>: is a equal to b or below it?
inside() { case "$1/" in "$2"/*) return 0 ;; esac; return 1; }

# Refuse a mount that is, holds or sits in sealed material: any directory fetch-sealed recorded,
# or any directory that carries the stamp fetch-sealed leaves in a clone.
refuse_sealed_overlap() { # <dir>...
  local d s
  for d in "$@"; do
    [ -n "$d" ] || continue
    if [ -r "$STATE/sealed-dirs" ]; then
      while IFS= read -r s; do
        [ -n "$s" ] || continue
        if inside "$d" "$s" || inside "$s" "$d"; then die "refusing to mount $d: it overlaps sealed material ($s)"; fi
      done < "$STATE/sealed-dirs"
    fi
    if [ -n "$(find "$d" -maxdepth 4 -name .cq-sealed-clone -print -quit 2>/dev/null)" ]; then
      die "refusing to mount $d: it holds a sealed clone"
    fi
  done
}

# net_of_run <network>: exit 0 only if the network exists with this run's label, is internal, is in
# the isolated gateway mode, and its address plan has no gateway.
net_of_run() {
  local got
  got=$(docker network inspect -f '{{index .Labels "cq-sandbox.run"}}|{{.Internal}}|{{index .Options "com.docker.network.bridge.gateway_mode_ipv4"}}|{{json .IPAM.Config}}' "$1" 2>/dev/null) ||
    return 1
  case "$got" in
    "$RUN|true|isolated|"*) ;;
    *) return 1 ;;
  esac
  case "$got" in *'"Gateway"'*) return 1 ;; esac
  return 0
}

forwarder_ip() { # <network> -> the forwarder's address on it, or die
  local state ip
  state=$(docker inspect -f '{{.State.Running}} {{index .Config.Labels "cq-sandbox.run"}}' "$C_FWD" 2>/dev/null) ||
    die "run '$RUN' is not up (no forwarder); run: cq-sandbox.sh up $RUN"
  [ "$state" = "true $RUN" ] || die "the forwarder of run '$RUN' is not running"
  ip=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$1\").IPAddress}}" "$C_FWD" 2>/dev/null)
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "the forwarder has no address on $1"
  printf '%s' "$ip"
}

# Options shared by the builder and the grading container: no privileges, a read-only root, an
# internal network whose only way out is the forwarder, the model host pinned to the forwarder,
# no search domain (the host's would leak into the container), and a home on tmpfs.
hardening() { # <network> <forwarder-ip> <uid:gid>
  printf -- '%s\n' \
    --network "$1" --add-host "$EGRESS_HOST:$2" --dns-search . \
    --user "$3" --cap-drop ALL --security-opt no-new-privileges --read-only \
    --tmpfs /tmp:rw,exec,mode=1777 --tmpfs /sandbox/runner:rw,exec,mode=1777 \
    --pids-limit 4096 --memory "${CQ_SANDBOX_MEMORY:-4g}" --cpus "${CQ_SANDBOX_CPUS:-4}" \
    -e HOME=/sandbox/runner -e MIX_HOME=/sandbox/runner/.mix -e HEX_HOME=/sandbox/runner/.hex
}

# set_env_args NAME...: fills ENV_ARGS with -e NAME pairs (values come from this environment, never
# from argv). Runs in the calling shell, so a refusal stops the script.
set_env_args() {
  local n
  ENV_ARGS=()
  for n in "$@"; do
    [[ "$n" =~ ^[A-Z_][A-Z0-9_]*$ ]] || die "--env takes a variable name: '$n'"
    [[ "$n" =~ $ENV_DENY ]] && die "--env $n is never passed into a container"
    [ -n "${!n+x}" ] || die "--env $n is not set in this environment"
    ENV_ARGS+=(-e "$n")
  done
}

# require_none <role>: dies unless docker answers that the run has no container of that role.
require_none() {
  local ids
  ids=$(docker ps -aq --filter "label=cq-sandbox.run=$RUN" --filter "label=cq-sandbox.role=$1") ||
    die "cannot list containers"
  [ -z "$ids" ] || die "${2:-a $1 container of run \'$RUN\' exists}"
}

# --- subcommands ------------------------------------------------------------------------------
cmd_images() {
  load_pins; docker_ok
  docker build -q -t "$RUNNER_IMAGE" --label cq-sandbox=1 --label cq-sandbox.role=runner-image - < "$DOCKERFILE" ||
    die "runner image build failed"
  docker pull -q "$FORWARDER_IMAGE" >/dev/null || die "cannot pull $FORWARDER_IMAGE"
  echo "runner    $RUNNER_IMAGE"
  echo "forwarder $FORWARDER_IMAGE"
}

cmd_up() {
  [ $# -eq 1 ] || usage
  check_run "$1"; names "$1"; load_pins; docker_ok
  docker image inspect "$RUNNER_IMAGE" >/dev/null 2>&1 || die "no runner image $RUNNER_IMAGE; run: cq-sandbox.sh images"
  for n in "$NET_BUILD" "$NET_GRADE" "$NET_EGRESS"; do
    docker network inspect "$n" >/dev/null 2>&1 && die "network $n exists; run: cq-sandbox.sh down $RUN"
  done
  docker inspect "$C_FWD" >/dev/null 2>&1 && die "container $C_FWD exists; run: cq-sandbox.sh down $RUN"
  local l; mapfile -t l < <(labels network)
  # Internal and isolated: no route out, no DNS for outside names, and no address for the host on
  # the bridge. An internal network alone still lets a container reach host services listening on
  # all interfaces through the bridge's gateway address; the isolated gateway mode removes it.
  local net
  for net in "$NET_BUILD" "$NET_GRADE"; do
    docker network create --internal -o com.docker.network.bridge.gateway_mode_ipv4=isolated \
      "${l[@]}" "$net" >/dev/null || die "cannot create $net"
    net_of_run "$net" || die "$net is not internal and isolated with no gateway"
  done
  docker network create "${l[@]}" "$NET_EGRESS" >/dev/null || die "cannot create $NET_EGRESS"
  mapfile -t l < <(labels forwarder)
  # The forwarder (egress.conf): forwards a TLS connection only when its server name is the model
  # endpoint. It holds no key; TLS runs end to end between the client and the endpoint.
  docker run -d --name "$C_FWD" "${l[@]}" --network "$NET_EGRESS" \
    --user 101:101 --cap-drop ALL --security-opt no-new-privileges --read-only --tmpfs /tmp \
    --pids-limit 512 --memory 128m --restart no \
    -v "$EGRESS_CONF:/etc/cq-sandbox/egress.conf:ro" --entrypoint nginx \
    "$FORWARDER_IMAGE" -g 'daemon off;' -c /etc/cq-sandbox/egress.conf >/dev/null ||
    die "cannot start the forwarder"
  docker network connect "$NET_BUILD" "$C_FWD" || die "cannot attach the forwarder to $NET_BUILD"
  docker network connect "$NET_GRADE" "$C_FWD" || die "cannot attach the forwarder to $NET_GRADE"
  mkdir -p "$RUN_STATE"
  echo "up $RUN: build $(forwarder_ip "$NET_BUILD") grade $(forwarder_ip "$NET_GRADE") -> $EGRESS_HOST:443"
}

cmd_builder() {
  [ $# -ge 2 ] || usage
  check_run "$1"; names "$1"; shift
  local wt harness="" detach=0 envs=()
  wt=$(real "$1") && [ -d "$wt" ] || die "worktree is not a directory: $1"; shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --harness) [ $# -ge 2 ] || usage; harness=$(real "$2") && [ -d "$harness" ] || die "harness is not a directory: $2"; shift 2 ;;
      --env) [ $# -ge 2 ] || usage; envs+=("$2"); shift 2 ;;
      --detach) detach=1; shift ;;
      --) shift; break ;;
      *) die "unknown builder option $1" ;;
    esac
  done
  [ $# -gt 0 ] || die "builder needs a command after --"
  load_pins; docker_ok
  [ -e "$RUN_STATE/graded" ] && die "run '$RUN' has been graded: a build never follows grading in the same run"
  require_none grader "a grading container of run '$RUN' exists"
  require_none builder "a builder container of run '$RUN' exists"
  net_of_run "$NET_BUILD" || die "run '$RUN' is not up; run: cq-sandbox.sh up $RUN"
  refuse_sealed_overlap "$wt" "$harness"
  set_env_args "${envs[@]}"
  local ip uidgid h l
  ip=$(forwarder_ip "$NET_BUILD") || exit 2
  uidgid=$(stat -c %u:%g "$wt")
  mapfile -t h < <(hardening "$NET_BUILD" "$ip" "$uidgid")
  mapfile -t l < <(labels builder)
  local mounts=(-v "$wt:/work" -w /work)
  [ -n "$harness" ] && mounts+=(-v "$harness:/harness:ro")
  local mode=(-i --rm); [ "$detach" = 1 ] && mode=(-d)
  docker run "${mode[@]}" --name "$C_BUILDER" --hostname cq-builder "${l[@]}" "${h[@]}" \
    -e CQ_SANDBOX_ROLE=builder "${ENV_ARGS[@]}" "${mounts[@]}" "$RUNNER_IMAGE" "$@"
}

cmd_fetch_sealed() {
  [ $# -eq 1 ] || usage
  [ -n "${CQ_SEALED_REPO:-}" ] || die "CQ_SEALED_REPO (<owner>/<name>) is not set: fetch-sealed runs on the grading side only"
  [[ "$CQ_SEALED_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "CQ_SEALED_REPO is not <owner>/<name>"
  local dest=$1
  if [ -e "$dest" ] && [ -n "$(ls -A "$dest" 2>/dev/null)" ]; then die "$dest exists and is not empty"; fi
  gh repo clone "$CQ_SEALED_REPO" "$dest" -- --quiet || die "clone failed"
  [ -f "$dest/markers.txt" ] && [ -f "$dest/spent.tsv" ] || die "$dest does not look like the sealed repository (no markers.txt or spent.tsv)"
  : > "$dest/.cq-sealed-clone"
  mkdir -p "$STATE"
  real "$dest" >> "$STATE/sealed-dirs"
  echo "sealed clone at $(real "$dest") ($(git -C "$dest" rev-parse --short HEAD))"
}

cmd_grade() {
  [ $# -ge 3 ] || usage
  check_run "$1"; names "$1"; shift
  local wt sealed harness="" out="" envs=()
  wt=$(real "$1") && [ -d "$wt" ] || die "worktree is not a directory: $1"
  sealed=$(real "$2") && [ -d "$sealed" ] || die "sealed dir is not a directory: $2"
  shift 2
  while [ $# -gt 0 ]; do
    case "$1" in
      --harness) [ $# -ge 2 ] || usage; harness=$(real "$2") && [ -d "$harness" ] || die "harness is not a directory: $2"; shift 2 ;;
      --out) [ $# -ge 2 ] || usage; out=$2; shift 2 ;;
      --env) [ $# -ge 2 ] || usage; envs+=("$2"); shift 2 ;;
      --) shift; break ;;
      *) die "unknown grade option $1" ;;
    esac
  done
  [ $# -gt 0 ] || die "grade needs a command after --"
  load_pins; docker_ok
  [ -f "$sealed/.cq-sealed-clone" ] && [ -f "$sealed/markers.txt" ] && [ -f "$sealed/spent.tsv" ] ||
    die "$sealed is not a clone made by fetch-sealed"
  require_none builder "the build of run '$RUN' has not ended: its builder container exists"
  require_none grader "a grading container of run '$RUN' exists"
  net_of_run "$NET_GRADE" || die "run '$RUN' is not up; run: cq-sandbox.sh up $RUN"
  for d in "$wt" "$harness"; do
    [ -n "$d" ] || continue
    if inside "$d" "$sealed" || inside "$sealed" "$d"; then die "refusing: $d overlaps the sealed clone"; fi
  done
  mkdir -p "$RUN_STATE" || die "cannot write $RUN_STATE"
  out=${out:-$RUN_STATE/out}; mkdir -p "$out" && out=$(real "$out") || die "cannot make $out"
  if inside "$out" "$sealed" || inside "$sealed" "$out"; then die "refusing: the output dir overlaps the sealed clone"; fi
  # The grading container works on a copy: nothing it writes reaches the builder's worktree.
  local gw="$RUN_STATE/grade-work"
  rm -rf "$gw" && mkdir -p "$gw" && cp -a --reflink=auto "$wt/." "$gw/" || die "cannot copy the worktree"
  date -u +%FT%TZ > "$RUN_STATE/graded"
  set_env_args "${envs[@]}"
  local ip uidgid h l
  ip=$(forwarder_ip "$NET_GRADE") || exit 2
  uidgid=$(stat -c %u:%g "$wt")
  mapfile -t h < <(hardening "$NET_GRADE" "$ip" "$uidgid")
  mapfile -t l < <(labels grader)
  local mounts=(-v "$gw:/work" -w /work -v "$sealed:/sealed:ro" -v "$out:/out")
  [ -n "$harness" ] && mounts+=(-v "$harness:/harness:ro")
  docker run -i --rm --name "$C_GRADER" --hostname cq-grader "${l[@]}" "${h[@]}" \
    -e CQ_SANDBOX_ROLE=grader "${ENV_ARGS[@]}" "${mounts[@]}" "$RUNNER_IMAGE" "$@"
}

cmd_status() {
  [ $# -eq 1 ] || usage
  check_run "$1"; names "$1"; docker_ok
  docker ps -a --filter "label=cq-sandbox.run=$RUN" --format '{{.Names}}\t{{.Label "cq-sandbox.role"}}\t{{.Status}}'
  docker network ls --filter "label=cq-sandbox.run=$RUN" --format '{{.Name}}\tinternal={{.Internal}}'
  [ -e "$RUN_STATE/graded" ] && echo "graded at $(cat "$RUN_STATE/graded")"
  true
}

cmd_down() {
  [ $# -ge 1 ] || usage
  check_run "$1"; names "$1"; docker_ok
  local purge=0; [ "${2:-}" = --purge ] && purge=1
  local ids nets
  ids=$(docker ps -aq --filter "label=cq-sandbox=1" --filter "label=cq-sandbox.run=$RUN") || die "cannot list containers"
  [ -n "$ids" ] && docker rm -f $ids >/dev/null
  nets=$(docker network ls -q --filter "label=cq-sandbox=1" --filter "label=cq-sandbox.run=$RUN") || die "cannot list networks"
  [ -n "$nets" ] && docker network rm $nets >/dev/null
  [ "$purge" = 1 ] && rm -rf "$RUN_STATE"
  echo "down $RUN"
}

cmd_remove_images() {
  docker_ok
  local ids
  ids=$(docker images -q --filter "label=cq-sandbox=1" --filter "label=cq-sandbox.role=runner-image" | sort -u)
  [ -n "$ids" ] && docker rmi $ids >/dev/null
  echo "removed runner images: ${ids:-none}"
}

sub=${1:-}; [ $# -gt 0 ] && shift
case "$sub" in
  images) cmd_images "$@" ;;
  up) cmd_up "$@" ;;
  builder) cmd_builder "$@" ;;
  fetch-sealed) cmd_fetch_sealed "$@" ;;
  grade) cmd_grade "$@" ;;
  status) cmd_status "$@" ;;
  down) cmd_down "$@" ;;
  remove-images) cmd_remove_images "$@" ;;
  *) usage ;;
esac
