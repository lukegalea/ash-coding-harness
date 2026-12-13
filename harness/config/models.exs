# The model registry's entries : DATA ONLY, evaluated by config.exs
# (for `Harness.Model.Registry`) and by runtime.exs (to resolve
# HARNESS_MODEL_KEY). No secret and no literal credential lives here: a key is
# named by the environment variable that carries it (`api_key_env`).
#
# We keep no public catalogue. Price and context window come from llm_db
# (`llm_db:` names the catalogue entry; the local serves is the overlay in
# config.exs). `price:` overrides the catalogue only when it lags, in dollars
# per million tokens.
#
# `cloud?: true` entries run on someone else's servers. They are refused unless
# the run's environment acknowledges the provider (HARNESS_CLOUD_APPROVED, see
# `Harness.Model.Select`). Cloud use requires explicit approval
# for bench and model-comparison runs on OpenRouter.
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
    api_key_default: "local"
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
    price: %{input: 0.02, cached_input: 0.001, output: 0.20}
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
  # pin the serving providers (allow_fallbacks false, as the 12-01 flake
  # showed default routing needs). `price:` is the DEARER of the pinned
  # providers, so the cost guard is an upper bound; llm_db may lag these ids.
  #
  #   * "qwen38-27b": Qwen3.8 27B, the local model's family and size (the
  #     local model is a fine-tune of it). Pinned to Near AI (fp8, 262k
  #     context, $0.04 in / $1.35 out / $0.018 cached, prompt cache works) and
  #     Chutes (fp8, $0.06 / $1.25 / $0.016), NOT the 12-01 pin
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
    price: %{input: 0.06, cached_input: 0.018, output: 1.35}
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
