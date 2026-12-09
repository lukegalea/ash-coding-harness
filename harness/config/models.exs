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
  }
}
