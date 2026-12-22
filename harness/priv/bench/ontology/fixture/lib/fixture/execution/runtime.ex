defmodule Fixture.Execution.Runtime do
  @moduledoc """
  How an asker run reaches its model (`AshAgent.Runtime`).

  The model comes from `config :fixture, Fixture.Execution.Runtime`: `:model` (the
  provider's model id), `:provider` (`:openrouter`), `:api_key_env` (the variable the key
  is read from at call time; the key itself is never stored or logged), and `:req_llm`
  (the client module, `ReqLLM` unless a test replaces it). A version whose
  `model_profile` is not `profile/0`, or a model with no key, makes no call: the step
  records nothing and says why.
  """
  @behaviour AshAgent.Runtime

  @profile "asker"

  @doc "The one model profile this runtime serves."
  @spec profile() :: String.t()
  def profile, do: @profile

  @doc "The configured model id, or nil."
  @spec model() :: String.t() | nil
  def model, do: config()[:model]

  @impl true
  def loop_options(%{model_profile: @profile}, _run, caller) do
    config = config()

    with {:ok, model} <- fetch(config, :model, :model_not_configured),
         {:ok, provider} <- fetch(config, :provider, :provider_not_configured),
         {:ok, key} <- api_key(config) do
      {:ok,
       model: %{id: model, provider: provider},
       req_llm: Keyword.get(config, :req_llm, ReqLLM),
       req_llm_opts: [api_key: key, caller: caller]}
    end
  end

  def loop_options(version, _run, _caller),
    do: {:error, {:unknown_model_profile, version.model_profile}}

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
