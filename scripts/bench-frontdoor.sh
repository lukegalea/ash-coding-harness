#!/usr/bin/env bash
# Front-door scoring for one omp trace (advisory: never changes `resolved`).
#
#   scripts/bench-frontdoor.sh <trace.jsonl> <ticket.md>
#
# Prints one line:
#   frontdoor cited=<n>/<m> map_read=<yes|no> contract_first=<yes|no|never|no-edit>
#
# - cited: how many of the ticket's `expect:` strings (the controlling ADR
#   numbers) the agent's OWN text names. Tool output is excluded, so reading an
#   ADR file is not counted as citing it.
# - map_read: a tool call's arguments name DOMAIN-MAP.md.
# - contract_first: the first describe/validate call (the workbench's
#   ash_inspect, or `mix ash_agent.describe|validate` through bash) came before
#   the first edit. `never`: no such call; `no-edit`: the agent edited nothing.
#
# Trace shape (omp --mode json): assistant text on `message_end` events
# (.message.role, .message.content[].text); tool calls on `tool_execution_start`
# events (.toolName, .args).
set -uo pipefail
tr=${1:?trace required}; ticket=${2:?ticket required}

mapfile -t expects < <(grep -oP '^\s+-\s+"\K[^"]+' "$ticket")
said=$(jq -rs '[.[] | select(.type == "message_end" and (.message.role // "") == "assistant")
  | .message.content | if type == "array" then (.[] | select((.type // "") == "text") | .text) else tostring end] | join("\n")' "$tr" 2>/dev/null)
cited=0
for e in "${expects[@]}"; do grep -qF -- "$e" <<< "$said" && cited=$((cited + 1)); done

calls=$(jq -rc '[.[] | select((.type // "") == "tool_execution_start") | {n: (.toolName // ""), a: ((.args // {}) | tostring)}]' -s "$tr" 2>/dev/null || echo '[]')
map_read=$(jq -r 'if any(.[]; .a | test("DOMAIN-MAP\\.md")) then "yes" else "no" end' <<< "$calls" 2>/dev/null || echo no)
first_contract=$(jq -r '[to_entries[] | select(.value.n == "ash_inspect" or (.value.a | test("ash_agent\\.(describe|validate)"))) | .key] | first // -1' <<< "$calls" 2>/dev/null || echo -1)
first_edit=$(jq -r '[to_entries[] | select(.value.n == "edit" or .value.n == "write" or .value.n == "ash_edit") | .key] | first // -1' <<< "$calls" 2>/dev/null || echo -1)

if [ "$first_edit" = -1 ]; then cf=no-edit
elif [ "$first_contract" = -1 ]; then cf=never
elif [ "$first_contract" -lt "$first_edit" ]; then cf=yes
else cf=no; fi

echo "frontdoor cited=${cited}/${#expects[@]} map_read=${map_read} contract_first=${cf}"
