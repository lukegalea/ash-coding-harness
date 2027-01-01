#!/usr/bin/env bash
# Leak gate: fail when new work in this public repository carries private infrastructure detail.
#
#   scripts/leak-gate.sh [--base REF] [--head REF] [--pr-body FILE] [--terms FILE]
#   scripts/leak-gate.sh --self-test
#
# Scans what is NEW between --base (default origin/main) and --head (default HEAD):
#   * the added lines of the diff,
#   * the names of added or renamed files,
#   * every commit message in base..head,
#   * the pull request title and body, when --pr-body names a file.
#
# Two rule sets:
#   * committed rules (below): shapes only, such as private address ranges, home directories,
#     key-shaped tokens, section marks and files that should never be committed;
#   * the term list: names that must not appear in a public repository (private hosts, private
#     model serves, internal ticket prefixes, private domain terms). It is NOT in this repository,
#     because listing the names here would publish them. It comes from --terms FILE, else the
#     LEAK_GATE_TERMS environment variable (one extended regex per line, `#` comments allowed), else
#     ~/.config/ash-coding-harness/leak-terms.txt. In CI the repository secret LEAK_GATE_TERMS
#     supplies it, and a missing list FAILS the gate (exit 2) rather than passing without it.
#
# The output names a rule, a file and a line, and never the text that matched: the logs of a
# public repository are public, so echoing a hit would publish the leak the gate exists to stop.
#
# `\b` in a term means a word boundary over letters and digits only, so `_`, `-` and `.` separate
# words (`acme_thing` contains the word `acme`; `acmeish` does not).
#
# Exit status: 0 clean, 1 hits, 2 not configured or usage error.
set -uo pipefail

BASE=origin/main
HEAD_REF=HEAD
PR_BODY=""
TERMS_FILE=""
ALLOW_FILE=""
SELF_TEST=0

while [ $# -gt 0 ]; do
  case "$1" in
    --base) BASE="$2"; shift 2 ;;
    --head) HEAD_REF="$2"; shift 2 ;;
    --pr-body) PR_BODY="$2"; shift 2 ;;
    --terms) TERMS_FILE="$2"; shift 2 ;;
    --allow) ALLOW_FILE="$2"; shift 2 ;;
    --self-test) SELF_TEST=1; shift ;;
    -h|--help) sed -n '2,31p' "$0"; exit 0 ;;
    *) echo "leak-gate: unknown argument $1" >&2; exit 2 ;;
  esac
done

# name|extended-PCRE; matched case-insensitively, one hit per line per rule.
ADDR_NUM='(?:25[0-5]|2[0-4][0-9]|1?[0-9]{1,2})'
# a home directory of a named person; common placeholders and shell variables are fine
 HOME_DIR_RX='/(?:home|Users)/(?!(?:runner|vscode|user|you|name|app|node|elixir|nobody)/)(?![$<{*])[a-z][a-z0-9_-]+/'
PRIVATE_NAME_RX='(?<![A-Za-z0-9.-])(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+(?:home\.arpa|internal|lan|local)(?![A-Za-z0-9-]|\.[A-Za-z0-9])'
COMMITTED_RULES=(
  "private-address|(?<![0-9.])(?<!kernel )(?<!stdlib )(?<!erts )(?:10\.${ADDR_NUM}|192\.168|172\.(?:1[6-9]|2[0-9]|3[01])|100\.(?:6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7]))\.${ADDR_NUM}\.${ADDR_NUM}(?![0-9])"
  "private-hostname|${PRIVATE_NAME_RX}"
  "home-directory|${HOME_DIR_RX}"
  "key-token|\b(?:sk-(?:or-)?[A-Za-z0-9_-]{24,}|ghp_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{30,}|AKIA[0-9A-Z]{16}|xox[bpa]-[A-Za-z0-9-]{20,})"
  "private-key-block|-----BEGIN (?:[A-Z]+ )*PRIVATE KEY-----"
  "bearer-token|\bBearer [A-Za-z0-9._~+/-]{32,}"
  "section-mark|§ ?[0-9]"
)

# Added files whose name alone is a leak (matched against the path).
PATH_RULES=(
  "secret-file-name|(^|/)(\.env(\.[a-z]+)?|id_(rsa|ed25519|ecdsa)|[^/]*\.(pem|p12|pfx)|[^/]*\.key)$"
  "handoff-file-name|(^|/)[A-Z0-9_-]*HANDOFF[A-Z0-9_-]*\.md$"
  "private-journal-path|^(tickets|journals?|private-docs)/"
)

ALNUM_BOUNDARY='(?:(?<![A-Za-z0-9])(?=[A-Za-z0-9])|(?<=[A-Za-z0-9])(?![A-Za-z0-9]))'

TMPDIRS=()
trap 'for d in "${TMPDIRS[@]+"${TMPDIRS[@]}"}"; do rm -rf "$d"; done' EXIT

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
ALLOW_HOSTS=()
load_allow() {
  local file="$ALLOW_FILE" line
  if [ -z "$file" ] && [ -r "$SCRIPT_DIR/leak-gate-allow.txt" ]; then
    file="$SCRIPT_DIR/leak-gate-allow.txt"
  fi
  [ -n "$file" ] || return 0
  [ -r "$file" ] || { echo "leak-gate: cannot read --allow $file" >&2; return 2; }
  while IFS= read -r line; do
    line="${line%$'\r'}"
    case "$line" in ''|'#'*) continue ;; esac
    ALLOW_HOSTS+=("$line")
  done <"$file"
  return 0
}

TERMS=()
load_terms() {
  local src="" line
  if [ -n "$TERMS_FILE" ]; then
    [ -r "$TERMS_FILE" ] || { echo "leak-gate: cannot read --terms $TERMS_FILE" >&2; return 2; }
    src=$(cat "$TERMS_FILE")
  elif [ -n "${LEAK_GATE_TERMS:-}" ]; then
    src="$LEAK_GATE_TERMS"
  elif [ -r "${XDG_CONFIG_HOME:-$HOME/.config}/ash-coding-harness/leak-terms.txt" ]; then
    src=$(cat "${XDG_CONFIG_HOME:-$HOME/.config}/ash-coding-harness/leak-terms.txt")
  fi
  while IFS= read -r line; do
    line="${line%$'\r'}"
    case "$line" in ''|'#'*) continue ;; esac
    TERMS+=("${line//\\b/$ALNUM_BOUNDARY}")
  done <<<"$src"
  if [ "${#TERMS[@]}" -eq 0 ]; then
    if [ "${CI:-}" = "true" ] || [ "${LEAK_GATE_REQUIRE_TERMS:-}" = "1" ]; then
      echo "leak-gate: no term list (set the LEAK_GATE_TERMS secret, or --terms FILE); failing closed" >&2
      return 2
    fi
    echo "leak-gate: WARNING no term list found; only the committed rules ran" >&2
  fi
  return 0
}

# Emits two parallel files for one scan: CONTENT (one text line each) and WHERE (its location).
CONTENT=""; WHERE=""
HITS=0

scan_stream() { # $1 label for "kind"; reads CONTENT/WHERE
  local kind="$1" entry name rx n=0
  [ -s "$CONTENT" ] || return 0
  for entry in "${COMMITTED_RULES[@]}"; do
    [ "$kind" = path ] && break
    name="${entry%%|*}"; rx="${entry#*|}"
    report "$name" "$rx"
  done
  if [ "$kind" = path ]; then
    for entry in "${PATH_RULES[@]}"; do
      name="${entry%%|*}"; rx="${entry#*|}"
      report "$name" "$rx"
    done
  fi
  for rx in "${TERMS[@]+"${TERMS[@]}"}"; do
    n=$((n + 1))
    report "term-$n" "$rx"
  done
}

whole_name_allow() { # $1 line, $2 allowed hostname; strips whole host-name tokens only
  local rest="$1" allow="$2" before after prev next out=""
  while [[ "$rest" == *"$allow"* ]]; do
    before="${rest%%"$allow"*}"
    after="${rest#*"$allow"}"
    prev="${before: -1}"
    next="${after:0:1}"
    if [[ "$prev" != [A-Za-z0-9.-] && "$next" != [A-Za-z0-9.-] ]]; then
      out+="$before"
    else
      out+="$before$allow"
    fi
    rest="$after"
  done
  printf '%s' "$out$rest"
}

report() { # $1 rule name, $2 pcre
  local name="$1" rx="$2" idx line rest allow
  # grep -n gives line numbers only (-o is never used): no matched text is ever printed.
  while IFS= read -r idx; do
    if [ "$name" = "private-hostname" ] && [ "${#ALLOW_HOSTS[@]}" -gt 0 ]; then
      line=$(sed -n "${idx}p" "$CONTENT")
      rest="$line"
      for allow in "${ALLOW_HOSTS[@]}"; do
        rest=$(whole_name_allow "$rest" "$allow")
      done
      if ! grep -q -i -P -e "$rx" <<<"$rest"; then
        continue
      fi
    fi
    printf 'LEAK %s %s\n' "$name" "$(sed -n "${idx}p" "$WHERE")"
    HITS=$((HITS + 1))
  done < <(grep -n -i -P -e "$rx" "$CONTENT" 2>/dev/null | cut -d: -f1)
}

emit_diff() { # added lines with path:line locations
  git diff -U0 --no-color --no-renames "$BASE...$HEAD_REF" -- . |
    awk -v C="$CONTENT" -v W="$WHERE" '
      /^diff --git/ { hdr = 1; path = ""; next }
      hdr && /^\+\+\+ b\// { path = substr($0, 7); next }
      hdr && /^(---|\+\+\+) / { next }
      /^@@ /        { hdr = 0; split($3, a, ","); ln = substr(a[1], 2) + 0; next }
      !hdr && /^\+/ { if (path != "") { print substr($0, 2) >> C; print path ":" ln >> W; ln++ } next }
    '
}

run_scan() {
  local tmp; tmp=$(mktemp -d); TMPDIRS+=("$tmp")
  CONTENT="$tmp/content"; WHERE="$tmp/where"
  : >"$CONTENT"; : >"$WHERE"

  # 1. added lines
  emit_diff
  scan_stream text
  : >"$CONTENT"; : >"$WHERE"

  # 2. added file names
  git diff --name-only --no-renames --diff-filter=AMR "$BASE...$HEAD_REF" -- . | while IFS= read -r p; do
    printf '%s\n' "$p" >>"$CONTENT"; printf '%s\n' "$p" >>"$WHERE"
  done
  scan_stream path
  # file names are also text: term and committed rules apply to them as well
  scan_stream text
  : >"$CONTENT"; : >"$WHERE"

  # 3. commit messages
  local c n
  for c in $(git rev-list "$BASE..$HEAD_REF"); do
    n=0
    while IFS= read -r line; do
      n=$((n + 1)); printf '%s\n' "$line" >>"$CONTENT"; printf 'commit %s message line %s\n' "${c:0:10}" "$n" >>"$WHERE"
    done < <(git log -1 --format=%B "$c")
  done
  scan_stream text
  : >"$CONTENT"; : >"$WHERE"

  # 4. pull request title and body
  if [ -n "$PR_BODY" ]; then
    [ -r "$PR_BODY" ] || { echo "leak-gate: cannot read --pr-body $PR_BODY" >&2; return 2; }
    n=0
    while IFS= read -r line || [ -n "$line" ]; do
      n=$((n + 1)); printf '%s\n' "$line" >>"$CONTENT"; printf 'pr-body line %s\n' "$n" >>"$WHERE"
    done <"$PR_BODY"
    scan_stream text
  fi
  return 0
}

gate() {
  load_terms || return 2
  load_allow || return 2
  HITS=0
  run_scan || return 2
  if [ "$HITS" -gt 0 ]; then
    echo "leak-gate: $HITS hit(s). Fix the named line; the matched text is deliberately not printed." >&2
    return 1
  fi
  echo "leak-gate: clean ($BASE...$HEAD_REF)"
  return 0
}

self_test() {
  local tmp fails=0; tmp=$(mktemp -d); TMPDIRS+=("$tmp")
  local me; me=$(realpath "$0")
  # Planted strings are assembled at run time so this file never contains one.
  local dot=.
  local ip_priv="192${dot}168${dot}4${dot}20" ip_ten="10${dot}0${dot}3${dot}9" ip_ok="127${dot}0${dot}0${dot}1" ip_ver="1${dot}10${dot}2${dot}3"
  local home="/ho""me/someone/project" sect="$(printf '\302\247') 12"
  local key="sk-""abcdefghijklmnopqrstuvwxyz0123456789"
  local pem="-----BEGIN ""RSA PRIVATE KEY-----"
  local term="zork""blat"
  local private_hosts=( "svc${dot}home${dot}arpa" "api${dot}internal" "box${dot}lan" "printer${dot}local" )

  mk() { # $1 dir; builds a repo with a clean base commit
    git init -q "$1" && git -C "$1" config user.email t@example.com && git -C "$1" config user.name t
    printf 'clean\n' >"$1/a.txt"; git -C "$1" add a.txt; git -C "$1" commit -q -m base
    git -C "$1" branch -M main
  }
  expect() { # $1 label, $2 expected rc, $3 expected rule or "-", $4.. gate args ; run inside $tmp/r
    local label="$1" want="$2" rule="$3" out got; shift 3
    out=$(cd "$tmp/r" && LEAK_GATE_TERMS="$term_list" bash "$me" --base main --head work "$@" 2>&1); got=$?
    if [ "$got" -ne "$want" ]; then echo "SELF-TEST FAIL $label: exit $got, wanted $want"; fails=$((fails + 1)); return; fi
    if [ "$rule" != "-" ] && ! grep -q "LEAK $rule " <<<"$out"; then echo "SELF-TEST FAIL $label: no $rule hit"; fails=$((fails + 1)); return; fi
    # The report must never echo what matched.
    for secret in "$ip_priv" "$ip_ten" "$home" "$key" "$term" "${private_hosts[@]}"; do
      if grep -qF -- "$secret" <<<"$out"; then echo "SELF-TEST FAIL $label: output echoed the matched text"; fails=$((fails + 1)); return; fi
    done
  }
  local term_list; term_list=$'# a comment\n\\b'"$term"$'\\b'

  one() { # $1 label, $2 line to add, $3 expected rule or "-" (clean)
    rm -rf "$tmp/r"; mk "$tmp/r"; git -C "$tmp/r" checkout -q -b work
    printf '%s\n' "$2" >"$tmp/r/b.txt"; git -C "$tmp/r" add b.txt; git -C "$tmp/r" commit -q -m change
    if [ "$3" = "-" ]; then expect "$1" 0 -; else expect "$1" 1 "$3"; fi
  }

  one "clean prose"        "an ordinary sentence about runs and leases" -
  one "loopback is fine"   "listen on $ip_ok" -
  one "version is fine"    "ash $ip_ver" -
  one "OTP library version" "(kernel 10${dot}6${dot}3${dot}4) inet_tcp.erl:193" -
  one "private 192"        "host $ip_priv" private-address
  one "private 10"         "host $ip_ten" private-address
  one "private home.arpa"  "host ${private_hosts[0]}" private-hostname
  one "private internal"   "host ${private_hosts[1]}" private-hostname
  one "private lan"        "host ${private_hosts[2]}" private-hostname
  one "private local"      "host ${private_hosts[3]}" private-hostname
  one "private local sentence end" "see ${private_hosts[3]}." private-hostname
   one "local code member"  "state${dot}local = 1" -
  one "allowed member is not a substring" "e${dot}state${dot}local" private-hostname
   one "local word is fine" "a local variable" -
  one "local suffix lookalike" "a foo${dot}localish name" -
  one "home directory"     "cd $home" home-directory
  one "placeholder home"   "cd /ho""me/runner/work" -
  one "section mark"       "see $sect of the plan" section-mark
  one "api key shape"      "token $key" key-token
  one "private key block"  "$pem" private-key-block
  one "listed term"        "the $term serve" term-1
  one "term is a word"     "a ${term}ish thing" -
  one "term across _"      "a_${term}_b" term-1

  # file names, commit messages, PR body
  rm -rf "$tmp/r"; mk "$tmp/r"; git -C "$tmp/r" checkout -q -b work
  printf 'x\n' >"$tmp/r/.env"; git -C "$tmp/r" add -f .env; git -C "$tmp/r" commit -q -m change
  expect "secret file name" 1 secret-file-name
  rm -rf "$tmp/r"; mk "$tmp/r"; git -C "$tmp/r" checkout -q -b work
  printf 'x\n' >"$tmp/r/b.txt"; git -C "$tmp/r" add b.txt; git -C "$tmp/r" commit -q -m "uses the $term serve"
  expect "commit message" 1 term-1
  rm -rf "$tmp/r"; mk "$tmp/r"; git -C "$tmp/r" checkout -q -b work
  printf 'x\n' >"$tmp/r/b.txt"; git -C "$tmp/r" add b.txt; git -C "$tmp/r" commit -q -m change
  printf 'body\nreached at %s\n' "$ip_priv" >"$tmp/body.md"
  expect "pr body" 1 private-address --pr-body "$tmp/body.md"
  # the gate fails closed without a term list in CI
  out=$(cd "$tmp/r" && env -u LEAK_GATE_TERMS CI=true XDG_CONFIG_HOME="$tmp/none" bash "$me" --base main --head work 2>&1); got=$?
  if [ "$got" -ne 2 ]; then echo "SELF-TEST FAIL fail-closed: exit $got, wanted 2"; fails=$((fails + 1)); fi

  if [ "$fails" -gt 0 ]; then echo "leak-gate self-test: $fails failure(s)"; return 1; fi
  echo "leak-gate self-test: ok"
}

if [ "$SELF_TEST" -eq 1 ]; then self_test; exit $?; fi
gate
exit $?
