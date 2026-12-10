defmodule Mix.Tasks.Harness.Model.Cost do
  @shortdoc "Estimate what a bench arm costs on a registry model"
  @moduledoc """
  Print the estimated list-price cost of running a bench arm on registry model
  `KEY` (config/models.exs), before firing it.

      mix harness.model.cost KEY [--input N] [--cached-ratio R] [--output N] [--guard USD]

  The default token totals are `Harness.Model.Cost.rep3_arm/0`: an upper bound
  for one arm of 7 code tickets (about 12.5 million prompt tokens and 0.7
  million output tokens), not a measurement. It prints two scenarios, with no
  prompt caching and with 80% of the prompt cached, and exits 1 when the
  no-cache figure is above `--guard` (the no-cache figure is the safe one to
  hold against a spend limit). Prices are list prices from llm_db; the
  invoice can differ.

  It starts no run and calls no model.
  """
  use Mix.Task

  alias Harness.Model.Cost

  @impl true
  def run(args) do
    {opts, rest, _} =
      OptionParser.parse(args,
        strict: [input: :integer, cached_ratio: :float, output: :integer, guard: :float]
      )

    key =
      case rest do
        [key | _] ->
          key

        [] ->
          Mix.raise(
            "usage: mix harness.model.cost KEY [--input N] [--cached-ratio R] [--output N] [--guard USD]"
          )
      end

    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started(:llm_db)

    base = Cost.rep3_arm()
    input = opts[:input] || base.input
    output = opts[:output] || base.output
    ratios = if opts[:cached_ratio], do: [opts[:cached_ratio]], else: [0.0, 0.8]

    estimates =
      for ratio <- ratios do
        tokens = %{input: input, cached: round(input * ratio), output: output}

        case Cost.estimate(key, tokens) do
          {:ok, est} -> {ratio, est}
          {:error, reason} -> Mix.raise(reason)
        end
      end

    {_, first} = hd(estimates)

    Mix.shell().info(
      "#{key} (#{if first.cloud?, do: "cloud", else: "local"}): " <>
        "$#{fmt(first.price.input)} in / $#{fmt(first.price.cached_input)} cached / " <>
        "$#{fmt(first.price.output)} out per million tokens"
    )

    Mix.shell().info("tokens: #{input} prompt, #{output} output")

    for {ratio, est} <- estimates do
      Mix.shell().info("  #{round(ratio * 100)}% of the prompt cached: $#{fmt(est.usd)}")
    end

    {_, worst} = hd(estimates)

    case opts[:guard] do
      nil ->
        :ok

      guard when worst.usd > guard ->
        Mix.shell().error(
          "estimate $#{fmt(worst.usd)} is above the guard $#{fmt(guard)}: ask before firing"
        )

        exit({:shutdown, 1})

      guard ->
        Mix.shell().info("within the guard $#{fmt(guard)} (no-cache estimate $#{fmt(worst.usd)})")
    end
  end

  defp fmt(n) when is_float(n), do: :erlang.float_to_binary(n, decimals: 2)
end
