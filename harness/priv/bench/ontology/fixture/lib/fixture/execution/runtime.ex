defmodule Fixture.Execution.Runtime do
  @moduledoc """
  How an asker run reaches its model (`AshAgent.Runtime`).

  The model comes from `config :fixture, Fixture.Execution.Runtime`: `:model` (the
  provider's model id), `:provider` (`:openrouter`), `:api_key_env` (the variable the key
  is read from at call time; the key itself is never stored or logged), `:max_tokens`
  (the most one call may write) and `:req_llm` (the client module, `ReqLLM` unless a test
  replaces it).

  A call to the real client needs what `Fixture.Ask.Spend.guard/0` checks, the owner's
  approval and the key, here as well as in the task, so a run started some other way
  makes no unapproved call. A version whose `model_profile` is not `profile/0`, or a
  call the guard refuses, makes no call: the step records nothing and says why.
  """
  @behaviour AshAgent.Runtime

  @profile "asker"
  @max_tokens 4_000

  @doc "The one model profile this runtime serves."
  @spec profile() :: String.t()
  def profile, do: @profile

  @doc "The configured model id, or nil."
  @spec model() :: String.t() | nil
  def model, do: config()[:model]

  @impl true
  def loop_options(%{model_profile: @profile}, _run, caller) do
    config = config()
    client = Keyword.get(config, :req_llm, ReqLLM)

    with {:ok, model} <- fetch(config, :model, :model_not_configured),
         {:ok, provider} <- fetch(config, :provider, :provider_not_configured),
         {:ok, opts} <- client_opts(client, config, caller) do
      {:ok, model: %{id: model, provider: provider}, req_llm: client, req_llm_opts: opts}
    end
  end

  def loop_options(version, _run, _caller),
    do: {:error, {:unknown_model_profile, version.model_profile}}

  # The real client validates every option it is given, so the step's `caller` is kept
  # for a stand-in only.
  defp client_opts(ReqLLM, config, _caller) do
    with :ok <- approved(),
         {:ok, key} <- api_key(config) do
      {:ok, [api_key: key, max_tokens: Keyword.get(config, :max_tokens, @max_tokens)]}
    end
  end

  defp client_opts(_stand_in, _config, caller), do: {:ok, [caller: caller]}

  # The approval and the key are checked one at a time, so a refusal says which is
  # missing; `Fixture.Ask.Spend.guard/0` checks both in the same order.
  defp approved do
    if Fixture.Ask.Spend.approved?(), do: :ok, else: {:error, :not_approved}
  end

  defp fetch(config, key, error) do
    case config[key] do
      nil -> {:error, error}
      value -> {:ok, value}
    end
  end

  defp api_key(config) do
    case config[:api_key_env] && System.get_env(config[:api_key_env]) do
      key when is_binary(key) and key != "" -> {:ok, key}
      _missing -> {:error, :api_key_missing}
    end
  end

  defp config, do: Application.get_env(:fixture, __MODULE__, [])
end
