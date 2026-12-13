defmodule Harness.Model.Select do
  @moduledoc """
  Resolves which model a run uses, from its environment . Pure: it
  reads the map it is given and the registry entries (`config/models.exs`),
  and touches nothing else, so runtime.exs can call it and tests can drive it.

  Two ways in, one gate:

    * `HARNESS_MODEL_KEY=<key>` names a registry entry. The entry says which
      provider, which model id, how to reach it and whether it is a cloud
      model. The key wins over the older `HARNESS_LLM_PROVIDER` and
      `HARNESS_AGENT_MODEL` variables, which stay for runs that use neither.
    * The older `HARNESS_LLM_PROVIDER=openrouter` path is a cloud selection
      too, so it goes through the same gate and returns `nil` (runtime.exs
      keeps handling it).

  **The cloud gate.** A cloud selection is refused unless the run's environment
  carries `HARNESS_CLOUD_APPROVED` naming the entry's provider (a comma list,
  for example `openrouter`). The refusal names what is missing. Local entries
  never need it. The key itself is read only from the variable the entry
  names, and a missing key is reported by variable name, never by value.
  """

  defmodule Selection do
    @moduledoc "A resolved model selection. `api_key` is a secret: it never prints."
    @derive {Inspect, except: [:api_key]}
    defstruct [
      :key,
      :cloud?,
      :llm_provider,
      :model_id,
      :base_url,
      :api_key,
      :provider_order,
      :stall_limit_ms
    ]

    @type t :: %__MODULE__{
            key: String.t(),
            cloud?: boolean(),
            llm_provider: String.t(),
            model_id: String.t(),
            base_url: String.t() | nil,
            api_key: String.t() | nil,
            provider_order: [String.t()] | nil,
            stall_limit_ms: pos_integer() | nil
          }
  end

  @type env :: %{optional(String.t()) => String.t()}

  @doc """
  The selection for `env`: a `%Selection{}` when `HARNESS_MODEL_KEY` is set,
  `nil` when the run uses the older variables. Raises with a clear message when
  the key is unknown, a cloud model is not acknowledged, or its API key
  variable is empty.
  """
  @spec from_env!(env(), map()) :: Selection.t() | nil
  def from_env!(env, entries) when is_map(env) and is_map(entries) do
    case blank_to_nil(env["HARNESS_MODEL_KEY"]) do
      nil ->
        if env["HARNESS_LLM_PROVIDER"] == "openrouter" do
          :ok = approved!("openrouter", "HARNESS_LLM_PROVIDER=openrouter", env)
        end

        nil

      key ->
        case resolve(key, env, entries) do
          {:ok, selection} -> selection
          {:error, message} -> raise ArgumentError, message
        end
    end
  end

  @doc "Resolve registry `key` under `env`: `{:ok, selection}` or `{:error, message}`."
  @spec resolve(String.t(), env(), map()) :: {:ok, Selection.t()} | {:error, String.t()}
  def resolve(key, env, entries) do
    with {:ok, entry} <- fetch(entries, key),
         :ok <- gate(entry, key, env),
         {:ok, api_key} <- api_key(entry, env) do
      {:ok,
       %Selection{
         key: key,
         cloud?: entry.cloud?,
         llm_provider: Atom.to_string(entry.provider),
         model_id: entry.model,
         base_url: base_url(entry, env),
         api_key: api_key,
         provider_order: provider_order(entry, env),
         stall_limit_ms: Map.get(entry, :stall_limit_ms)
       }}
    end
  end

  @doc "Whether `env` acknowledges cloud provider `provider` (a string such as `\"openrouter\"`)."
  @spec approved?(String.t(), env()) :: boolean()
  def approved?(provider, env) do
    env["HARNESS_CLOUD_APPROVED"]
    |> to_string()
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.member?(provider)
  end

  # --- private ---------------------------------------------------------------

  defp fetch(entries, key) do
    case Map.fetch(entries, key) do
      {:ok, entry} ->
        {:ok, entry}

      :error ->
        known = entries |> Map.keys() |> Enum.sort() |> Enum.join(", ")

        {:error,
         "HARNESS_MODEL_KEY=#{inspect(key)} is not in the model registry (known: #{known})"}
    end
  end

  defp gate(%{cloud?: true, provider: provider}, key, env) do
    name = Atom.to_string(provider)

    case approved!(name, "model #{inspect(key)}", env, raise?: false) do
      :ok -> :ok
      {:error, message} -> {:error, message}
    end
  end

  defp gate(_local, _key, _env), do: :ok

  defp approved!(provider, what, env, opts \\ []) do
    if approved?(provider, env) do
      :ok
    else
      message =
        "#{what} runs on a cloud provider (#{provider}) and is refused: this run's " <>
          "environment must set HARNESS_CLOUD_APPROVED=#{provider} to acknowledge it. " <>
          "Cloud models need the owner's explicit approval."

      if Keyword.get(opts, :raise?, true),
        do: raise(ArgumentError, message),
        else: {:error, message}
    end
  end

  defp api_key(%{api_key_env: var} = entry, env) do
    case blank_to_nil(env[var]) || Map.get(entry, :api_key_default) do
      nil ->
        {:error,
         "model registry: #{var} is not set in this run's environment (name only; no value is shown)"}

      value ->
        {:ok, value}
    end
  end

  defp base_url(%{cloud?: true}, _env), do: nil

  defp base_url(entry, env) do
    blank_to_nil(env[Map.get(entry, :base_url_env)]) || Map.get(entry, :base_url_default)
  end

  defp provider_order(entry, env) do
    case blank_to_nil(env["HARNESS_PROVIDER_ORDER"]) do
      nil -> Map.get(entry, :provider_order)
      names -> String.split(names, ",", trim: true)
    end
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value
end
