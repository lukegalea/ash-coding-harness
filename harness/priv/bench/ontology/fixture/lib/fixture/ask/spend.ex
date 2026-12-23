defmodule Fixture.Ask.Spend do
  @moduledoc """
  What a live asker run may cost, and the checks that stop it before any model call.

  A live run needs both, checked in this order before anything is written or called:

    1. the owner's approval for the cloud provider: `HARNESS_CLOUD_APPROVED` (a comma
       separated list) names `openrouter`;
    2. the key, in the variable the runtime config names (`OPENROUTER_API_KEY`).

  The estimate prices every question at its whole token budget, all of it at the output
  price, the dearer of the two: no run of the asker can cost more than that except by one
  call's overshoot, because a run makes no model call once its budget is spent
  (`AshAgent.Run.Budget`). The cap is checked before the first question, against that
  bound, and before every step, against what the runs have spent so far.
  """

  @provider "openrouter"
  @approval_env "HARNESS_CLOUD_APPROVED"

  @doc "The provider a live run needs approval for."
  @spec provider() :: String.t()
  def provider, do: @provider

  @doc "The variable that carries the owner's approval."
  @spec approval_env() :: String.t()
  def approval_env, do: @approval_env

  @doc "Prices in US dollars per million tokens: `%{input: _, output: _}`."
  @spec price() :: %{input: number(), output: number()}
  def price, do: Keyword.fetch!(config(), :price)

  @doc "The configured model id."
  @spec model() :: String.t()
  def model, do: Keyword.fetch!(config(), :model)

  @doc """
  `:ok` when a live run may start, or `{:error, message}` naming what is missing. Reads
  only the environment, through `getenv` (`System.get_env/1` unless a test passes its
  own): no row, no call.
  """
  @spec guard((String.t() -> String.t() | nil)) :: :ok | {:error, String.t()}
  def guard(getenv \\ &System.get_env/1) do
    key_env = Keyword.fetch!(config(), :api_key_env)

    cond do
      not approved?(getenv) ->
        {:error,
         "refused: a live run calls #{@provider}, which needs the owner's approval " <>
           "(#{@approval_env}=#{@provider}); nothing was called"}

      (getenv.(key_env) || "") == "" ->
        {:error, "refused: #{key_env} is not set; nothing was called"}

      true ->
        :ok
    end
  end

  @doc "Whether the owner's approval names the provider. Reads only `getenv`."
  @spec approved?((String.t() -> String.t() | nil)) :: boolean()
  def approved?(getenv \\ &System.get_env/1) do
    (getenv.(@approval_env) || "")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.member?(@provider)
  end

  @doc """
  The bound on what `questions` runs can cost, each with `token_budget` tokens, priced at
  the output rate: `%{runs, token_budget, tokens, usd}`.
  """
  @spec estimate(non_neg_integer(), pos_integer()) :: map()
  def estimate(questions, token_budget) do
    tokens = questions * token_budget
    %{runs: questions, token_budget: token_budget, tokens: tokens, usd: usd(0, tokens)}
  end

  @doc "The cost of `input` and `output` tokens, in US dollars."
  @spec usd(non_neg_integer(), non_neg_integer()) :: float()
  def usd(input, output) do
    %{input: in_price, output: out_price} = price()
    (input * in_price + output * out_price) / 1_000_000
  end

  @doc "The estimate, the prices and the cap, as the lines the task prints."
  @spec describe(map(), number()) :: String.t()
  def describe(estimate, cap) do
    %{input: in_price, output: out_price} = price()

    """
    model: #{model()} via #{@provider}
    price: $#{in_price}/M input tokens, $#{out_price}/M output tokens
    questions: #{estimate.runs}, token budget per question: #{estimate.token_budget}
    estimated cost, at most: $#{format(estimate.usd)} (every budgeted token at the output price)
    hard cap: $#{format(cap)}\
    """
  end

  @doc "A dollar amount with four decimals."
  @spec format(number()) :: String.t()
  def format(usd), do: :erlang.float_to_binary(usd / 1, decimals: 4)

  defp config, do: Application.get_env(:fixture, Fixture.Execution.Runtime, [])
end
