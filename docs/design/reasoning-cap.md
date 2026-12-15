# The reasoning cap and thinking-off: two switches, both off by default

Status: built, tested, **not adopted**. Both default to unset (behaviour
unchanged). The first measured draw of thinking-off came out against adopting it.

## Why

On the local 27B, 73% of a model call's wall time is decode and 81% of its
output tokens are reasoning. One draw had a single turn of 25,520 output tokens
(17 minutes). A model that reasons for minutes before each action is slow, and
the question was whether bounding the reasoning, or switching it off, would make
the loop faster without making it worse.

## No provider honours a budget

Read from the provider paths this harness uses and probed with real calls (about
$0.05 in total, no key in any argument list):

- On OpenRouter's pinned Qwen providers the only `reasoning` field that changes
  anything is `reasoning.enabled=false`; a token budget or an effort level is
  accepted and ignored.
- An OpenAI-compatible local serve documents no limit. Its documented
  `chat_template_kwargs.enable_thinking=false` is accepted and **ignored** (see
  below); `reasoning_effort: "none"` is what turns its thinking off.

So a token cap cannot be delegated. It has to be the harness's.

## The switches

**`HARNESS_REASONING_CAP`** (`Harness.AI.ReasoningCap`, enforced in
`Harness.AI.GuardedReqLLM`). `HARNESS_REASONING_CAP=1200` caps every agent
version; `coder-bench-wall:1200,coder:900` names versions. The stream wrapper
counts the thinking chunks and bytes of an attempt; when the estimate reaches the
cap it closes the stream and makes the **same call again with thinking switched
off**. Both calls are journaled: a `failed` row (`cap_hit: true`, error
`reasoning_cap`) and the retry's row, same caller. The retry carries no cap and
does not spend a stall attempt. Every row of a capped run records the cap it ran
under and the harness's reasoning estimate (`model_calls.reasoning_cap`,
`cap_hit`, `reasoning_est`). The model answers without reasoning for that one
call; the next step reasons again, under the cap again.

**`HARNESS_REASONING=off`** (or `coder-bench-wall:off`). The same switch from the
first attempt of every call: every request carries the provider's thinking-off
field, and no cap applies.

**`HARNESS_MAX_TOKENS=<n>`** is the per-call output cap (`max_tokens`), 32,768 when unset. A
reply that stops at the cap is asked again by `Harness.AI.GuardedReqLLM`. It bounds a runaway
reply in tokens where the reasoning cap bounds the thinking inside it; the test suite ignores
the variable.

The thinking-off field is added to the request body just before it is sent, and
existing keys of those maps are kept:

| Provider path | Field |
|---|---|
| OpenRouter | `"reasoning": {"enabled": false}` |
| OpenAI-compatible serve | `"reasoning_effort": "none"` and `"chat_template_kwargs": {"enable_thinking": false}` |

On the local serve the `chat_template_kwargs` field alone does nothing: it is
accepted and ignored. A streamed tool request sent with it still reasoned 3,000 of
3,000 tokens, and a capped call's retry reasoned 22,207 tokens, while
`reasoning_effort: "none"` gave 0 reasoning tokens, streamed with tools. The kwarg
stays for servers that read it. An earlier version of this hook sent only the
kwarg, so on the local serve neither the cap's retry nor `HARNESS_REASONING=off`
actually switched thinking off. `priv/bench/cap_smoke.exs` is a two-call smoke of
the cap through the harness's own transport that prints the journaled rows.

A provider with no known switch has none: a run that asks for a cap or
thinking-off on one is refused when it starts (`{:reasoning_cap_unsupported,
model}`), not run uncapped. A malformed value is an error when a run starts, not
a silent no-cap. The test environment ignores both variables.

`Harness.Bench.CapCensus` summarises the call-level effect for any run, capped or
not (output and reasoning tokens per call, cap hits, retries after a cap,
estimator error), and `priv/bench/stall_census.exs` appends it to each census
row.

## What was measured

**Cap size.** In one local draw (777 completed calls) reasoning tokens per call
were mean 1,121, p50 207, p75 1,200, p90 3,114, p99 12,443. A cap at the p75
(1,200) is reached by 27% of calls and those calls carry most of the reasoning.
The capped-arm experiment was designed with its adoption rule written before any
capped row existed, and it has **not been run**: the provider key ran out of
credits during the calibration, and the relaunch changed order to test
thinking-off first.

**Thinking-off, one draw.** Ten discriminating tickets on a cloud 27B, the
baseline against `HARNESS_REASONING=off`, paired:

- Resolution: baseline 4/10, thinking-off 1/10. Baseline-only 3, thinking-off-only
  0, both 1, neither 6; difference -3 against an allowed -1. By the rule written
  before the draw, thinking-off is **not an adopt candidate**. The exact sign test
  (p = 0.25 on 3 discordant pairs) is reported and not decisive.
- Call level: baseline 278 model calls at 1,151 output tokens per call, 939.6 of
  them reasoning (81.6%, the same share as the local draw). Thinking-off made 609
  calls at 198.5 output tokens per call with no reasoning: 2.2 times the calls,
  roughly a sixth of the tokens per call. Tool calls per run were level
  (ratio 1.056, interval 0.875 to 1.247).
- Wall: the paired ratio was 0.398 (95% bootstrap 0.204 to 0.841), but over 3
  pairs only, because the analysis keeps pairs where both arms completed. No wall
  claim stands on 3 pairs. The wall saving is the cost of a faster, less careful
  loop.

## Reading

Reasoning is most of the tokens and most of the wall, and removing it entirely
trades the wall away for resolution. The cap is the version of the question that
keeps the reasoning where it pays and cuts the long tail; it is built and waiting
for a draw. Neither switch changes a default.
