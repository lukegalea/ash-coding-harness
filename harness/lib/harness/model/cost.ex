defmodule Harness.Model.Cost do
  @moduledoc """
  What a model call costs, from its usage and the registry's price .

  Prices are dollars per million tokens, so a token count times its price is
  micro-dollars, and costs are kept as integer micro-dollars (`micro_usd`) to
  stay exact when summed.

  Convention (the one `Harness.Telemetry.Scorecard` already uses): `input`
  counts every prompt token, cached ones included, so the uncached part is
  `input - cached`. Reasoning tokens are part of `output` and are not added
  again. The figure is **list price**: OpenRouter's billed amount can differ
  (provider routing, discounts), so it is an estimate to check against the
  invoice, not the invoice.
  """

  alias Harness.Model.Registry

  @type usage :: %{
          optional(:input) => number(),
          optional(:cached) => number(),
          optional(:output) => number()
        }

  @doc "Micro-dollars for `usage` at `price` (see `Harness.Model.Registry.price/1`), or nil when unpriced."
  @spec micro_usd(Registry.price() | nil, usage()) :: non_neg_integer() | nil
  def micro_usd(nil, _usage), do: nil

  def micro_usd(price, usage) do
    input = max(num(usage, :input), 0)
    cached = usage |> num(:cached) |> min(input) |> max(0)
    output = max(num(usage, :output), 0)

    round((input - cached) * price.input + cached * price.cached_input + output * price.output)
  end

  @doc """
  A pre-flight estimate for a run of `tokens` (`%{input:, cached:, output:}`):
  `%{usd:, ...}` for the registry `key`, or `{:error, reason}`.
  """
  @spec estimate(String.t(), usage()) :: {:ok, map()} | {:error, String.t()}
  def estimate(key, tokens) do
    case Registry.get(key) do
      nil ->
        {:error, "#{inspect(key)} is not in the model registry"}

      entry ->
        case Registry.price(entry) do
          nil ->
            {:error,
             "#{inspect(key)} has no price (llm_db does not know it and the entry sets none)"}

          price ->
            micro = micro_usd(price, tokens)

            {:ok,
             %{
               key: key,
               cloud?: entry.cloud?,
               price: price,
               tokens: tokens,
               usd: micro / 1_000_000
             }}
        end
    end
  end

  @doc """
  Token totals for one bench arm (7 code tickets), the estimator's default. A
  deliberate **upper bound**, not a measurement: the harness arm made 369 tool
  calls in a previous bench run. A run's prompt grows with every call, so tokens per ticket were scaled
  as `k * calls^2`, fitted from a previous bench run (
  largest k seen), which gives about 12.3 million prompt tokens; about 1,900
  output tokens per call (one sampled call) gives about 0.7 million. Replace
  these with measured totals once an arm's `model_calls` are readable.
  """
  @spec rep3_arm() :: %{input: pos_integer(), cached: 0, output: pos_integer()}
  def rep3_arm, do: %{input: 12_500_000, cached: 0, output: 700_000}

  defp num(usage, key) do
    case Map.get(usage, key) || Map.get(usage, Atom.to_string(key)) do
      n when is_number(n) -> n
      _ -> 0
    end
  end
end
