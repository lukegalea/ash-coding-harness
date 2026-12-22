# The model registry's entries : DATA ONLY, evaluated by config.exs
# (for `Harness.Model.Registry`) and by runtime.exs (to resolve
# HARNESS_MODEL_KEY). No secret and no literal credential lives here: a key is
# named by the environment variable that carries it (`api_key_env`).
#
# We keep no public catalogue. Price and context window come from llm_db
# (`llm_db:` names the catalogue entry; the local serves is the overlay in
# config.exs). `price:` overrides the catalogue only when it lags, in dollars
# per million tokens; `context:` likewise, in tokens.
#
# `cloud?: true` entries run on someone else's servers. They are refused unless
# the run's environment acknowledges the provider (HARNESS_CLOUD_APPROVED, see
# `Harness.Model.Select`). Cloud use requires explicit approval
# for bench and model-comparison runs on OpenRouter.
#
# `stall_limit_ms:` (optional, cloud entries): the whole-attempt limit after which
# `Harness.AI.GuardedReqLLM` abandons a model call and asks again. Derived per model
# from the journal, `scripts/stall-limit.sh`:
#
#   stall_limit_ms = max(60 s, ceil10s(p99.9 of the model's completed call durations))
#
# so no more than ~0.1% of the model's healthy calls outrun it. A model with fewer
# than 1,000 completed calls has no stable p99.9 and keeps the 60 s default (no
# field). If the journal shows the model's calls being cut at its current limit
# (more than 0.1% of first attempts), its p99.9 is censored and understated; then
# the longest call seen to complete is used instead (the calls that ran on the last
# attempt are the only uncut sample of the tail). The cost of a larger limit is paid
# by a genuinely dead stream: `limit - 60 s` more, once per stall. The step lease
# follows from it (`Harness.Model.Stall.step_lease_ms/3`: room for every attempt).
# `HARNESS_STREAM_STALL_MS` overrides any entry ("0" = no limit). Values, 2026-12-13:
#   deepseek-v41-flash  13,074 calls, p99.9 83.8 s            -> 90 s
#   qwen38-27b           2,089 calls, 42 cut at 60 s (censored), longest 137.5 s -> 140 s
#   sonnet-5-5, qwen38-2400b, weak-qwen35-9b, weak-qwen35-122b: no journal rows -> 60 s
# `stall_idle_ms:` (local entries): the inactivity limit the local model gets instead.
#
# The two OpenRouter entries (ids and list prices checked against OpenRouter's
# public model list):
#   * "sonnet-5-5": a frontier coding model. $2 in / $10 out / $0.10 cached per
#     million tokens, 1M context, tool calling. Chosen over Opus 5.5 ($4 / $20)
#     for cost: a bench arm is cache-heavy agent loops.
#   * "qwen38-2400b": Qwen3.8 2.4T (A95B), open weights (Qwen/Qwen3.8-2.4T-A95B),
#     the same family as the local 27B at a larger scale, so a difference is
#     scale and not family. $2 in / $6 out / $0.25 cached, 1M context, tools.
%{
  "default" => %{
    cloud?: false,
    provider: :openai,
    model: "local-coder/qwen3.8-27b",
    llm_db: {:vllm, "local-coder/qwen3.8-27b"},
    base_url_env: "HARNESS_LOCAL_URL",
    base_url_default: "http://localhost:8080/v1",
    api_key_env: "HARNESS_API_KEY",
    api_key_default: "local",
    # 8 minutes without a content, thinking or tool-call chunk: the longest healthy
    # silence is a prefill, ~45 s for 17k uncached tokens, ~265 s for a cold 100k prompt.
    stall_idle_ms: 480_000
  },
  "sonnet-5-5" => %{
    cloud?: true,
    provider: :openrouter,
    model: "anthropic/claude-sonnet-5.5",
    llm_db: {:openrouter, "anthropic/claude-sonnet-5.5"},
    api_key_env: "OPENROUTER_API_KEY",
    provider_order: nil,
    price: nil
  },
  # List prices from OpenRouter's public model list: $0.02 in /
  # $0.20 out / $0.001 cached per million tokens, 1M context, tool calling.
  # About $0.40 for a whole bench arm at the rep-3 token estimate, so arms can
  # be repeated freely. `price:` is set because llm_db may lag a new id.
  # Not pinned to a provider: OpenRouter routes it. The ":tee" variant
  # (deepseek/deepseek-v4.1-flash-1017:tee, $0.30 / $1.20, confidential
  # compute) is the one to use if the source sent must not be visible to the
  # serving provider.
  "deepseek-v41-flash" => %{
    cloud?: true,
    provider: :openrouter,
    model: "deepseek/deepseek-v4.1-flash-1017",
    llm_db: {:openrouter, "deepseek/deepseek-v4.1-flash-1017"},
    api_key_env: "OPENROUTER_API_KEY",
    provider_order: nil,
    price: %{input: 0.02, cached_input: 0.001, output: 0.20},
    stall_limit_ms: 90_000
  },
  # The December 2026 flash, beside the 1017 one (which stays the default
  # cloud key, so earlier bench rows keep their meaning). List price from
  # OpenRouter's public model list, 2026-12-22: $0.15 in / $0.60 out /
  # $0.003 cached per million tokens, 1,048,576 context, tool calling.
  # OpenRouter lists a time-of-day surcharge for this id: on weekdays from
  # 01:00 to 04:00 and 06:00 to 10:00 UTC a call costs twice that ($0.30 /
  # $1.20 / $0.006). `price:` is the base rate, so the cost guard and the
  # journal's cost are the off-peak figures; a fire in those windows can cost
  # up to double. llm_db does not know this id yet, hence `price:` and
  # `context:`. No `stall_limit_ms:` until the journal holds 1,000 completed
  # calls of it (the rule above), so it keeps the 60 s default.
  "deepseek-v41-flash-1214" => %{
    cloud?: true,
    provider: :openrouter,
    model: "deepseek/deepseek-v4.1-flash-1214",
    llm_db: {:openrouter, "deepseek/deepseek-v4.1-flash-1214"},
    api_key_env: "OPENROUTER_API_KEY",
    provider_order: nil,
    price: %{input: 0.15, cached_input: 0.003, output: 0.60},
    context: 1_048_576
  },
  "qwen38-2400b" => %{
    cloud?: true,
    provider: :openrouter,
    model: "qwen/qwen3.8-2.4t-a95b",
    llm_db: {:openrouter, "qwen/qwen3.8-2.4t-a95b"},
    api_key_env: "OPENROUTER_API_KEY",
    provider_order: nil,
    price: nil
  },
  # --- the weak-model bench entries ---------------------
  # Chosen from OpenRouter's live model list and per-model endpoint list on
  # 2026-12-12 (a read-only GET, no key). The bench needs a model that does
  # NOT solve ~93% of the 25 tickets, in the local model's family. All three
  # pin the serving providers (allow_fallbacks false, as an earlier flake
  # showed default routing needs). `price:` is the DEARER of the pinned
  # providers, so the cost guard is an upper bound; llm_db may lag these ids.
  #
  #   * "qwen38-27b": Qwen3.8 27B, the local model's family and size . Pinned to Near AI (fp8, 262k
  #     context, $0.04 in / $1.35 out / $0.018 cached, prompt cache works) and
  #     Chutes (fp8, $0.06 / $1.25 / $0.016), NOT the earlier pin
  #     "Alibaba,DeepInfra" ($0.43 / $0.15 in, $2.55 / $1.9 out: 3-10 times
  #     the price for the same weights). Tool calling confirmed on both.
  #   * "weak-qwen35-9b": Qwen3.5 9B, the floor (one size class below),
  #     262k context, tools on DeepInfra and Together (Together is $0.17 /
  #     $0.25; the others in the list are $0.04-0.10 and some lack tools).
  #   * "weak-qwen35-122b": Qwen3.5 122B-A10B, a mid-tier between the 27B and
  #     DeepSeek; Alibaba is its only endpoint ($0.26 / $2.08, 262k, tools).
  "qwen38-27b" => %{
    cloud?: true,
    provider: :openrouter,
    model: "qwen/qwen3.8-27b",
    llm_db: {:openrouter, "qwen/qwen3.8-27b"},
    api_key_env: "OPENROUTER_API_KEY",
    provider_order: ["Near AI", "Chutes"],
    price: %{input: 0.06, cached_input: 0.018, output: 1.35},
    stall_limit_ms: 140_000
  },
  "weak-qwen35-9b" => %{
    cloud?: true,
    provider: :openrouter,
    model: "qwen/qwen3.5-9b",
    llm_db: {:openrouter, "qwen/qwen3.5-9b"},
    api_key_env: "OPENROUTER_API_KEY",
    provider_order: ["DeepInfra", "Together"],
    price: %{input: 0.17, cached_input: 0.17, output: 0.25}
  },
  "weak-qwen35-122b" => %{
    cloud?: true,
    provider: :openrouter,
    model: "qwen/qwen3.5-122b-a10b",
    llm_db: {:openrouter, "qwen/qwen3.5-122b-a10b"},
    api_key_env: "OPENROUTER_API_KEY",
    provider_order: ["Alibaba"],
    price: %{input: 0.26, cached_input: 0.26, output: 2.08}
  }
}
