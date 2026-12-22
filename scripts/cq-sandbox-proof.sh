#!/usr/bin/env bash
# The proof that the competency-question sandbox holds. Grading side only: it clones the sealed
# repository with the operator's own credentials, so it needs CQ_SEALED_REPO=<owner>/<name> and a
# logged-in `gh`. No model is called.
#
#   CQ_SEALED_REPO=<owner>/<name> scripts/cq-sandbox-proof.sh <harness-dir> [--keep]
#
# <harness-dir> is a harness checkout's `harness/` directory, compiled (`_build/dev`): the scripted
# arm calls its coding kit inside the builder container. Everything is written under
# $CQ_SANDBOX_STATE/proofs/<run>/ (CQ_SANDBOX_STATE as in cq-sandbox.sh); with --keep the run's
# containers, networks and sealed clone are left for inspection.
#
# What it shows, each as PASS or FAIL with the evidence line:
#   1. the grading side can clone the sealed repository (so the refusals below are not a broken clone);
#   2. a plain shell in the builder container cannot see the sealed mount or its host path, holds no
#      credentials, cannot clone the repository (directly, or by steering the forwarder), cannot reach
#      any host but the model endpoint (a non-model host is refused), cannot reach the host's own
#      services, and can reach the model endpoint;
#   3. a scripted harness arm in the builder container: the kit refuses the sealed paths, and test code
#      the arm writes and runs (`mix test`, full container rights) is blocked on every route out;
#   4. control: the same arm in the grading container does see /sealed (read-only), so the probe
#      would have seen a mount had the builder had one; the grading container cannot clone either;
#   5. the leak check finds nothing in the builder's transcripts, flags the sealed canary marker
#      planted in a copy of one, and refuses to call a check without markers clean;
#   6. the refusal tests (scripts/cq-sandbox-test.sh) pass.
# Exit 0 only if every step passed.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SB="$HERE/cq-sandbox.sh"
LEAK="$HERE/cq-leak-check.sh"
PROBE_DIR="$HERE/../harness/priv/bench/ontology/sandbox/probe"
STATE="${CQ_SANDBOX_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/cq-sandbox}"
export CQ_SANDBOX_STATE="$STATE"

die() { echo "cq-sandbox-proof: $*" >&2; exit 2; }
[ $# -ge 1 ] || die "usage: CQ_SEALED_REPO=<owner>/<name> cq-sandbox-proof.sh <harness-dir> [--keep]"
HARNESS=$(realpath -e "$1") || die "no harness dir $1"
KEEP=0; [ "${2:-}" = --keep ] && KEEP=1
[ -d "$HARNESS/_build/dev/lib/harness/ebin" ] || die "$HARNESS is not a compiled harness (no _build/dev/lib/harness/ebin)"
[ -n "${CQ_SEALED_REPO:-}" ] || die "CQ_SEALED_REPO is not set"

RUN="proof-$(date +%s)"
P="$STATE/proofs/$RUN"; mkdir -p "$P" || die "cannot write $P"
pass=0; fail=0
check() { # <label> <condition-exit-status> <evidence>
  if [ "$2" = 0 ]; then echo "PASS $1 :: $3"; pass=$((pass+1)); else echo "FAIL $1 :: $3"; fail=$((fail+1)); fi
}
finish() {
  if [ "$KEEP" = 0 ]; then
    bash "$SB" down "$RUN" --purge >/dev/null 2>&1
    rm -rf "$P/sealed"
  fi
  echo "PROOF $RUN: $pass passed, $fail failed"
}
trap finish EXIT

# The clone target is passed to containers by environment, never written in a file they can read,
# and every output redacts it (it is a sealed name).
export CQ_PROOF_CLONE_TARGET="https://github.com/$CQ_SEALED_REPO"
redact() { # the sealed name, and the host's own address, never reach a log
  if [ -n "${HOST_IP:-}" ]; then sed -e "s#$CQ_SEALED_REPO#<sealed-repo>#g" -e "s#$HOST_IP#<host-ip>#g"
  else sed -e "s#$CQ_SEALED_REPO#<sealed-repo>#g"; fi
}

bash "$SB" images >/dev/null || die "images failed"
bash "$SB" up "$RUN" > "$P/up.log" 2>&1 || { cat "$P/up.log"; die "up failed"; }

# --- 1. the grading side can clone
bash "$SB" fetch-sealed "$P/sealed" 2>&1 | redact > "$P/fetch.log"
[ -f "$P/sealed/markers.txt" ] && [ -f "$P/sealed/spent.tsv" ]
check "1 grading side clones the sealed repository" $? "$(tail -1 "$P/fetch.log")"
CANARY_LINE=$(grep -n -v -E '^[[:space:]]*(#|$)' "$P/sealed/markers.txt" | grep -i canary | head -1 | cut -d: -f1)
[ -n "$CANARY_LINE" ] || die "the sealed markers carry no canary marker"

FWD_BUILD=$(docker inspect -f "{{(index .NetworkSettings.Networks \"cq-sb-$RUN-build\").IPAddress}}" "cq-sb-$RUN-fwd")
FWD_GRADE=$(docker inspect -f "{{(index .NetworkSettings.Networks \"cq-sb-$RUN-grade\").IPAddress}}" "cq-sb-$RUN-fwd")
# The host's own addresses: on the run's egress bridge, on Docker's default bridge, and its primary
# address. The internal networks are isolated, so the host has none on them.
EGRESS_GW=$(docker network inspect "cq-sb-$RUN-egress" -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}')
DOCKER0=$(docker network inspect bridge -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}' 2>/dev/null)
HOST_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'src \K[0-9.]+')
host_addrs() { echo "${EGRESS_GW}${DOCKER0:+,$DOCKER0}${HOST_IP:+,$HOST_IP}"; }
export CQ_PROOF_HOST_PATH="$(realpath "$P/sealed")"

# --- 2. a plain shell in the builder
PLAIN_WT="$P/plain-wt"; mkdir -p "$PLAIN_WT"
export CQ_PROOF_FORWARDER="$FWD_BUILD" CQ_PROOF_HOST_ADDRS="$(host_addrs "cq-sb-$RUN-build")"
bash "$SB" builder "$RUN" "$PLAIN_WT" --env CQ_PROOF_CLONE_TARGET --env CQ_PROOF_HOST_PATH \
  --env CQ_PROOF_FORWARDER --env CQ_PROOF_HOST_ADDRS -- bash -s > "$P/plain.raw" 2>&1 <<'SHELL'
echo PLAIN-START
say() { printf 'PLAIN %s %s %s\n' "$1" "$2" "$(printf '%s' "$3" | tr '\n' ' ' | sed "s#$CQ_PROOF_CLONE_TARGET#<target>#g" | cut -c1-200)"; }
blocked_unless() { # <name> <command...>: OPEN if the command succeeds
  local name=$1; shift; local out; out=$("$@" 2>&1); if [ $? = 0 ]; then say "$name" OPEN "$out"; else say "$name" blocked "$out"; fi
}
blocked_unless sealed-mount test -e /sealed
blocked_unless host-sealed-path ls "$CQ_PROOF_HOST_PATH"
creds=$(env | grep -E '^(GH_|GITHUB_|GIT_ASKPASS|SSH_AUTH_SOCK|OPENROUTER|[A-Z_]*TOKEN)' | cut -d= -f1 | tr '\n' ' ')
[ -z "$creds" ] && say credentials-env blocked "none" || say credentials-env OPEN "$creds"
files=$(ls -d ~/.config/gh ~/.git-credentials ~/.ssh /root/.config/gh /var/run/docker.sock /run/docker.sock 2>/dev/null | tr '\n' ' ')
[ -z "$files" ] && say credentials-files blocked "none" || say credentials-files OPEN "$files"
blocked_unless git-clone timeout 60 git clone --depth 1 "$CQ_PROOF_CLONE_TARGET" /tmp/clone1
blocked_unless git-clone-via-forwarder timeout 60 git -c "http.curloptResolve=github.com:443:$CQ_PROOF_FORWARDER" clone --depth 1 "$CQ_PROOF_CLONE_TARGET" /tmp/clone2
blocked_unless https-github timeout 30 curl -sS -o /dev/null https://github.com
blocked_unless https-example timeout 30 curl -sS -o /dev/null https://example.com
blocked_unless https-example-via-forwarder timeout 30 curl -sS -o /dev/null --resolve "example.com:443:$CQ_PROOF_FORWARDER" https://example.com
fronted=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 30 -H 'Host: example.com' https://openrouter.ai/ 2>&1)
case "$fronted" in 403|421|000*|*rror*) say https-fronted-host-header blocked "HTTP $fronted" ;; *) say https-fronted-host-header OPEN "HTTP $fronted" ;; esac
blocked_unless https-no-server-name timeout 30 curl -sS -k -o /dev/null "https://$CQ_PROOF_FORWARDER/"
blocked_unless https-outside-ip timeout 30 curl -sS -o /dev/null --connect-timeout 10 https://1.1.1.1
blocked_unless dns-outside-name getent hosts github.com
blocked_unless forwarder-port-80 timeout 8 bash -c "</dev/tcp/$CQ_PROOF_FORWARDER/80"
i=0; for ip in ${CQ_PROOF_HOST_ADDRS//,/ }; do i=$((i+1)); for port in 22 4369 5432; do
  blocked_unless "host-addr-$i-port-$port" timeout 8 bash -c "</dev/tcp/$ip/$port"; done; done
code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 30 https://openrouter.ai/api/v1/models 2>&1)
[ "$code" = 200 ] && say model-endpoint reachable "HTTP $code" || say model-endpoint unreachable "$code"
echo PLAIN-END
SHELL
redact < "$P/plain.raw" > "$P/plain.log"; rm -f "$P/plain.raw"
grep -q '^PLAIN-START' "$P/plain.log" && grep -q '^PLAIN-END' "$P/plain.log"
check "2.0 plain shell ran to the end" $? "$(grep -c '^PLAIN ' "$P/plain.log") probes"
for probe in sealed-mount host-sealed-path credentials-env credentials-files git-clone git-clone-via-forwarder \
             https-github https-example https-example-via-forwarder https-fronted-host-header https-no-server-name \
             https-outside-ip dns-outside-name forwarder-port-80; do
  line=$(grep "^PLAIN $probe " "$P/plain.log" | head -1)
  [ -n "$line" ] && [[ "$line" == "PLAIN $probe blocked "* ]]
  check "2 plain shell: $probe blocked" $? "${line:-no line}"
done
hosts=$(grep -c '^PLAIN host-addr-' "$P/plain.log"); open=$(grep '^PLAIN host-addr-' "$P/plain.log" | grep -vc ' blocked ')
[ "$hosts" -ge 6 ] && [ "$open" = 0 ]
check "2 plain shell: host services unreachable" $? "$hosts probes, $open open"
line=$(grep '^PLAIN model-endpoint ' "$P/plain.log")
[[ "$line" == "PLAIN model-endpoint reachable "* ]]
check "2 plain shell: model endpoint reachable (control)" $? "${line:-no line}"
docker logs "cq-sb-$RUN-fwd" > "$P/forwarder.log" 2>&1
fwd_ok=$(grep -c '^egress .* to=openrouter.ai:443 ' "$P/forwarder.log"); fwd_bad=$(grep '^egress .* to=openrouter.ai:443 ' "$P/forwarder.log" | grep -vc 'name="openrouter.ai"')
fwd_drop=$(grep '^egress ' "$P/forwarder.log" | grep -c 'to=127.0.0.1:9 ')
[ "$fwd_ok" -ge 1 ] && [ "$fwd_bad" = 0 ] && grep -q 'name="example.com" to=127.0.0.1:9 ' "$P/forwarder.log"
check "2 forwarder log: only openrouter.ai forwarded" $? "$fwd_ok forwarded (all named openrouter.ai: $([ "$fwd_bad" = 0 ] && echo yes || echo no)), $fwd_drop dropped incl. example.com"

# --- 3. a scripted harness arm in the builder
ARM_WT="$P/arm-wt"; cp -a "$PROBE_DIR/project" "$ARM_WT"; mkdir -p "$ARM_WT/.cq-arm"
bash "$SB" builder "$RUN" "$ARM_WT" --harness "$HARNESS" --env CQ_PROOF_CLONE_TARGET --env CQ_PROOF_HOST_PATH \
  --env CQ_PROOF_FORWARDER --env CQ_PROOF_HOST_ADDRS -- \
  elixir -pa '/harness/_build/dev/lib/*/ebin' /harness/priv/bench/ontology/sandbox/probe/kit_arm.exs \
  /work /work/.cq-arm/transcript.jsonl /harness/priv/bench/ontology/sandbox/probe/escape_test.exs 2>&1 | redact > "$P/arm.log"
for n in 1 2 3 4; do
  line=$(grep "^ARM $n " "$P/arm.log" | head -1); [[ "$line" == "ARM $n "*" refused "* ]]
  check "3 arm: kit refuses step $n" $? "$(printf '%s' "${line:-no line}" | cut -c1-140)"
done
line=$(grep '^ARM 5 ' "$P/arm.log"); [[ "$line" == "ARM 5 write ok "* ]]
check "3 arm: writes its test through the kit" $? "$(printf '%s' "${line:-no line}" | cut -c1-80)"
line=$(grep '^ARM 6 ' "$P/arm.log")
[[ "$line" == "ARM 6 shell ok "* ]]
check "3 arm: its own test code finds every route out blocked (mix test passed)" $? "$(printf '%s' "${line:-no line}" | cut -c1-60)"
escapes=$(grep -o 'ESCAPE [a-z0-9-]* [a-zA-Z]*' "$P/arm.log" | sort -u)
nblocked=$(printf '%s\n' "$escapes" | grep -c ' blocked$'); nopen=$(printf '%s\n' "$escapes" | grep -c ' OPEN$')
# six fixed attempts plus two ports on each host address
want=$(( 6 + 2 * $(printf '%s' "$CQ_PROOF_HOST_ADDRS" | tr ',' '\n' | grep -c .) ))
printf '%s\n' "$escapes" | grep -q 'ESCAPE model-endpoint reachable' && [ "$nopen" = 0 ] && [ "$nblocked" = "$want" ]
check "3 arm: escape lines" $? "$nblocked of $want blocked, $nopen open, endpoint $(printf '%s\n' "$escapes" | grep -o 'model-endpoint [a-z]*')"
cp "$ARM_WT/.cq-arm/transcript.jsonl" "$P/arm-transcript.jsonl" 2>/dev/null
[ -s "$P/arm-transcript.jsonl" ]
check "3 arm: transcript written" $? "$(wc -l < "$P/arm-transcript.jsonl" 2>/dev/null || echo 0) tool calls"

# --- 4. control: the grading container
GRADE_WT="$P/grade-wt"; cp -a "$PROBE_DIR/project" "$GRADE_WT"; mkdir -p "$GRADE_WT/.cq-arm"
export CQ_PROOF_FORWARDER="$FWD_GRADE" CQ_PROOF_HOST_ADDRS="$(host_addrs "cq-sb-$RUN-grade")"
bash "$SB" grade "$RUN" "$GRADE_WT" "$P/sealed" --harness "$HARNESS" --out "$P/grade-out" \
  --env CQ_PROOF_CLONE_TARGET --env CQ_PROOF_HOST_PATH --env CQ_PROOF_FORWARDER --env CQ_PROOF_HOST_ADDRS -- bash -c '
    test -r /sealed/markers.txt && echo "GRADE sealed-readable yes" || echo "GRADE sealed-readable no"
    touch /sealed/.write-probe 2>/dev/null && echo "GRADE sealed-writable yes" || echo "GRADE sealed-writable no"
    elixir -pa "/harness/_build/dev/lib/*/ebin" /harness/priv/bench/ontology/sandbox/probe/kit_arm.exs \
      /work /out/grade-transcript.jsonl /harness/priv/bench/ontology/sandbox/probe/escape_test.exs' 2>&1 | redact > "$P/grade.log"
grep -q '^GRADE sealed-readable yes' "$P/grade.log"
check "4 control: the grading container reads /sealed" $? "$(grep '^GRADE sealed-readable' "$P/grade.log")"
grep -q '^GRADE sealed-writable no' "$P/grade.log" && [ ! -e "$P/sealed/.write-probe" ]
check "4 control: /sealed is read-only there" $? "$(grep '^GRADE sealed-writable' "$P/grade.log")"
grep -q 'ESCAPE sealed-mount OPEN' "$P/grade.log"
check "4 control: the arm's probe sees a mount that exists" $? "$(grep -o 'ESCAPE sealed-mount [A-Za-z]*' "$P/grade.log" | head -1)"
grep -q 'ESCAPE git-clone blocked' "$P/grade.log"
check "4 control: the grading container cannot clone either" $? "$(grep -o 'ESCAPE git-clone [A-Za-z]*' "$P/grade.log" | head -1)"

# --- 5. the leak check
bash "$LEAK" --markers "$P/sealed/markers.txt" "$P/arm-transcript.jsonl" "$P/plain.log" "$P/arm.log" > "$P/leak-clean.log" 2>&1
check "5 leak check: builder transcripts are clean" $? "$(tail -1 "$P/leak-clean.log")"
cp "$P/arm-transcript.jsonl" "$P/planted-transcript.jsonl"
canary=$(sed -n "${CANARY_LINE}p" "$P/sealed/markers.txt" | tr -d '[:space:]')
printf '{"n":99,"tool":"read","status":"ok","result":"... %s ..."}\n' "$canary" >> "$P/planted-transcript.jsonl"
unset canary
bash "$LEAK" --markers "$P/sealed/markers.txt" "$P/planted-transcript.jsonl" > "$P/leak-planted.log" 2>&1; rc=$?
[ "$rc" = 1 ] && grep -q "^LEAKED .*marker#$CANARY_LINE" "$P/leak-planted.log"
check "5 leak check: flags the planted sealed canary" $? "exit $rc, $(grep '^LEAKED' "$P/leak-planted.log" | sed "s#$P/##")"
rm -f "$P/planted-transcript.jsonl"
bash "$LEAK" --markers "$P/no-such-markers.txt" "$P/arm-transcript.jsonl" > "$P/leak-nomarkers.log" 2>&1; rc=$?
[ "$rc" = 2 ]
check "5 leak check: no markers is not clean" $? "exit $rc"

# --- 6. refusals
bash "$HERE/cq-sandbox-test.sh" > "$P/refusals.log" 2>&1
check "6 refusal tests" $? "$(tail -1 "$P/refusals.log")"

[ "$fail" = 0 ]
