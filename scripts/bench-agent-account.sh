#!/usr/bin/env bash
# Prepare a separate operating-system account for bench agents.
#
# Run as root on the bench host; review this file before running. Nothing here changes
# the running driver until the driver is pointed at /usr/local/lib/ash-bench/run-as-agent
# and its private directories. Undo with --remove.
#
#   bench-agent-account.sh --driver USER --repo PATH --model-ip IP --model-port PORT
#   bench-agent-account.sh --driver USER --repo PATH --verify
#   bench-agent-account.sh --remove
#
# The driver (USER) keeps scoring, baseline manifests and reference material in
# /var/lib/ash-bench/driver (0700 USER). The agent runs as ash-bench-agent with:
#   - no password, no sudo, no docker/lxd groups, home 0700;
#   - write access only to a fresh worktree under /var/lib/ash-bench/work;
#   - an empty environment plus the model endpoint variables from
#     /etc/ash-bench/agent.env (root-owned; no credentials);
#   - network output dropped except to the named model endpoint when nft is available.
# The pristine checkout PATH is denied to ash-bench-agent by one ACL entry so reference
# solutions outside the worktree are unreachable; /var/lib/ash-bench/driver is 0700.
# Starting and stopping: driver -> sudo -u ash-bench-agent .../run-as-agent; stop via
# sudo .../stop-agent, which kills every process owned by ash-bench-agent and verifies none remain.
set -euo pipefail

AGENT_USER="ash-bench-agent"
BENCH_GROUP="ash-bench"
BASE_DIR="/var/lib/ash-bench"
PRIVATE_DIR="$BASE_DIR/driver"
WORK_DIR="$BASE_DIR/work"
ETC_DIR="/etc/ash-bench"
HELPER_DIR="/usr/local/lib/ash-bench"
SUDOERS="/etc/sudoers.d/ash-bench-agent"
NFT_TABLE="ash_bench_agent"
MODEL_IP=""
MODEL_PORT=""
DRIVER_USER="${SUDO_USER:-}"
REPO_PATH=""
REMOVE=0
VERIFY=0

usage() { sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; }

fail() { echo "bench-agent-account: $*" >&2; exit 1; }
need_root() { [ "$(id -u)" -eq 0 ] || fail "must run as root"; }

cleanup_nft() {
  command -v nft >/dev/null 2>&1 || return 0
  nft list table inet "$NFT_TABLE" >/dev/null 2>&1 && nft delete table inet "$NFT_TABLE" || true
}

setup_nft() {
  command -v nft >/dev/null 2>&1 || { echo "note: nft not installed; network restriction not installed"; return 0; }
  [ -n "$MODEL_IP" ] && [ -n "$MODEL_PORT" ] || { echo "note: no model endpoint given; network restriction not installed"; return 0; }
  cleanup_nft
  nft -f - <<EOF
table inet $NFT_TABLE {
  chain output {
    type filter hook output priority 0; policy accept;
    meta skuid "$AGENT_USER" ip daddr $MODEL_IP tcp dport $MODEL_PORT accept
    meta skuid "$AGENT_USER" drop
  }
}
EOF
}

remove_all() {
  need_root
  cleanup_nft || true
  if command -v pkill >/dev/null 2>&1; then
    pkill -TERM -u "$AGENT_USER" 2>/dev/null || true
    sleep 1
    pkill -KILL -u "$AGENT_USER" 2>/dev/null || true
  fi
  rm -f "$SUDOERS" "$ETC_DIR/agent.env" "$HELPER_DIR/run-as-agent" "$HELPER_DIR/stop-agent"
  rmdir "$HELPER_DIR" "$ETC_DIR" 2>/dev/null || true
  if [ -n "$REPO_PATH" ] && command -v setfacl >/dev/null 2>&1; then
    setfacl -x "u:$AGENT_USER" "$REPO_PATH" 2>/dev/null || true
  fi
  if id "$AGENT_USER" >/dev/null 2>&1; then
    userdel -r "$AGENT_USER" 2>/dev/null || userdel "$AGENT_USER" || true
  fi
  getent group "$BENCH_GROUP" >/dev/null 2>&1 && groupdel "$BENCH_GROUP" 2>/dev/null || true
  rm -rf "$BASE_DIR"
  echo "removed $AGENT_USER, helpers, sudoers, network table and $BASE_DIR"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --driver) DRIVER_USER=${2:?}; shift 2 ;;
    --repo) REPO_PATH=${2:?}; shift 2 ;;
    --model-ip) MODEL_IP=${2:?}; shift 2 ;;
    --model-port) MODEL_PORT=${2:?}; shift 2 ;;
    --remove) REMOVE=1; shift ;;
    --verify) VERIFY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) fail "unknown argument: $1" ;;
  esac
done

[ -n "$DRIVER_USER" ] || fail "--driver USER is required"
id "$DRIVER_USER" >/dev/null 2>&1 || fail "driver user does not exist: $DRIVER_USER"
[ "$DRIVER_USER" != "$AGENT_USER" ] || fail "driver and agent users must differ"

if [ "$REMOVE" = 1 ]; then
  remove_all
  exit 0
fi

[ -n "$REPO_PATH" ] || fail "--repo PATH is required (for the access check)"
[ -d "$REPO_PATH" ] || fail "repo path is not a directory: $REPO_PATH"
[ -n "$MODEL_IP" ] && [ -n "$MODEL_PORT" ] || {
  [ "$VERIFY" = 1 ] || fail "--model-ip and --model-port are required for setup"
}

if [ "$VERIFY" = 1 ]; then
  id "$AGENT_USER" >/dev/null 2>&1 || fail "agent user missing"
  if runuser -u "$AGENT_USER" -- test -r "$PRIVATE_DIR" 2>/dev/null; then
    fail "agent can read the driver private directory"
  fi
  if runuser -u "$AGENT_USER" -- test -r "$REPO_PATH/harness/priv/bench/foreign/go-ringbuf/reference.patch" 2>/dev/null; then
    fail "agent can reach reference material in the pristine checkout"
  fi
  if runuser -u "$AGENT_USER" -- sh -c 'test -r "$HOME/.ssh" 2>/dev/null || true' >/dev/null 2>&1; then :; fi
  echo "verify: agent cannot read driver private files or the pristine reference paths"
  exit 0
fi

need_root
if ! id "$AGENT_USER" >/dev/null 2>&1; then
  useradd --create-home --home-dir "$BASE_DIR/home" --shell /bin/bash --no-user-group "$AGENT_USER"
  passwd -l "$AGENT_USER" >/dev/null 2>&1 || true
fi
getent group "$BENCH_GROUP" >/dev/null 2>&1 || groupadd "$BENCH_GROUP"
usermod -a -G "$BENCH_GROUP" "$AGENT_USER"
usermod -a -G "$BENCH_GROUP" "$DRIVER_USER"
# Agent must not inherit administrative groups.
for grp in sudo wheel docker lxd adm; do
  if getent group "$grp" >/dev/null 2>&1; then gpasswd -d "$AGENT_USER" "$grp" >/dev/null 2>&1 || true; fi
done

install -d -m 0710 -o root -g "$BENCH_GROUP" "$BASE_DIR"
install -d -m 0700 -o "$DRIVER_USER" -g "$DRIVER_USER" "$PRIVATE_DIR"
install -d -m 0700 -o "$DRIVER_USER" -g "$DRIVER_USER" "$PRIVATE_DIR/gitlinks"
install -d -m 2770 -o "$AGENT_USER" -g "$BENCH_GROUP" "$WORK_DIR"
install -d -m 0700 -o "$AGENT_USER" -g "$AGENT_USER" "$BASE_DIR/home"
install -d -m 0755 -o root -g root "$HELPER_DIR"
install -d -m 0755 -o root -g root "$ETC_DIR"
printf 'HOME=%s\nTMPDIR=%s/tmp\nMODEL_ENDPOINT=http://%s:%s\n' \
  "$BASE_DIR/home" "$BASE_DIR/home" "$MODEL_IP" "$MODEL_PORT" > "$ETC_DIR/agent.env"
chmod 0644 "$ETC_DIR/agent.env"

cat > "$HELPER_DIR/run-as-agent" <<'EOF'
#!/usr/bin/env bash
# Run one command as the bench agent with no inherited driver environment.
set -euo pipefail
[ "$(id -u)" -eq "$(id -u ash-bench-agent)" ] || { echo "run-as-agent: wrong user" >&2; exit 126; }
exec env -i HOME="$HOME" TMPDIR="${TMPDIR:-$HOME/tmp}" PATH="/usr/local/bin:/usr/bin:/bin" \
  LANG=C.UTF-8 MODEL_ENDPOINT="${MODEL_ENDPOINT:-}" setsid "$@"
EOF
chmod 0755 "$HELPER_DIR/run-as-agent"
cat > "$HELPER_DIR/stop-agent" <<'EOF'
#!/usr/bin/env bash
# Stop every process owned by ash-bench-agent and verify none remain.
set -euo pipefail
pkill -TERM -u ash-bench-agent 2>/dev/null || true
for _ in 1 2 3 4 5; do pgrep -u ash-bench-agent >/dev/null 2>&1 || break; sleep 1; done
pkill -KILL -u ash-bench-agent 2>/dev/null || true
sleep 1
if pgrep -u ash-bench-agent >/dev/null 2>&1; then
  echo "stop-agent: processes still remain" >&2; exit 1
fi
EOF
chmod 0755 "$HELPER_DIR/stop-agent"

cat > "$SUDOERS" <<EOF
$DRIVER_USER ALL=($AGENT_USER) NOPASSWD: $HELPER_DIR/run-as-agent
$DRIVER_USER ALL=(root) NOPASSWD: $HELPER_DIR/stop-agent
EOF
chmod 0440 "$SUDOERS"
visudo -cf "$SUDOERS" >/dev/null || fail "sudoers validation failed"

# Keep the pristine checkout (including reference patches) unreachable to the agent.
if command -v setfacl >/dev/null 2>&1; then
  setfacl -m "u:$AGENT_USER:---" "$REPO_PATH"
else
  echo "note: setfacl missing; restrict $REPO_PATH manually so $AGENT_USER cannot traverse it"
fi

setup_nft
if id -nG "$DRIVER_USER" | grep -qw "$BENCH_GROUP"; then :; fi
echo "prepared $AGENT_USER; driver launches via: sudo -n -u $AGENT_USER $HELPER_DIR/run-as-agent CMD"
echo "driver private baseline/scoring dir: $PRIVATE_DIR; agent worktrees: $WORK_DIR"
echo "set BENCH_GITLINK_DIR=$PRIVATE_DIR/gitlinks in the driver so baselines stay outside /tmp"
echo "undo with: $0 --remove --repo '$REPO_PATH'"
