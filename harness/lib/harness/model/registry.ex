defmodule Harness.Model.Registry do
  @moduledoc """
  What the engine knows about a model.

  The catalogue is `llm_db` (already in the tree through req_llm): the public
  catalogue is maintained upstream, and `config :llm_db, custom:` overlays the
  local OpenAI-compatible (config.exs). This module joins a catalogue entry with the
  The local model's declared identity (`config :harness, :local_model`) and the current
  behavioural fingerprint (`Harness.Model.Fingerprint`).
  """

  @type entry :: %{
          id: String.t(),
          provider: atom() | nil,
          context: pos_integer() | nil,
          output: pos_integer() | nil,
          tools?: boolean(),
          reasoning?: boolean(),
          declared_revision: String.t(),
          fingerprint: String.t()
        }

  # --- the keyed registry  ------------------------------------------
  #
  # `config/models.exs` names the models a run can be pointed at by key
  # (HARNESS_MODEL_KEY, resolved by `Harness.Model.Select`). The entries hold no
  # secret. Price and context come from llm_db; `price:` overrides it only when
  # the catalogue lags.

  @type price :: %{input: float(), cached_input: float(), output: float()}

  @doc "All keyed entries (`config/models.exs`), by key."
  @spec entries() :: %{optional(String.t()) => map()}
  def entries, do: :harness |> Application.get_env(__MODULE__, []) |> Keyword.get(:entries, %{})

  @doc "The keyed entry for `key`, or nil."
  @spec get(String.t() | nil) :: map() | nil
  def get(nil), do: nil
  def get(key), do: Map.get(entries(), key)

  @doc "The registry key this run was started under (HARNESS_MODEL_KEY), or nil."
  @spec active() :: String.t() | nil
  def active, do: :harness |> Application.get_env(__MODULE__, []) |> Keyword.get(:active)

  @doc "Whether the run's model is a cloud model."
  @spec active_cloud?() :: boolean()
  def active_cloud?, do: match?(%{cloud?: true}, get(active()))

  @doc """
  The entry's price per million tokens, `%{input:, cached_input:, output:}`, or
  nil when neither the entry nor llm_db knows it. A missing cached price is the
  input price (no discount is assumed).
  """
  @spec price(String.t() | map() | nil) :: price() | nil
  def price(key) when is_binary(key), do: price(get(key))
  def price(nil), do: nil

  def price(%{} = entry) do
    cost = Map.get(entry, :price) || catalogue_cost(Map.get(entry, :llm_db))
    input = number(cost, :input)
    output = number(cost, :output)

    if input && output do
      %{
        input: input,
        cached_input: number(cost, :cached_input) || number(cost, :cache_read) || input,
        output: output
      }
    end
  end

  @doc """
  The entry's context window in tokens: the entry's own `context:` when it names a positive
  integer (the catalogue lags a new id), else llm_db's, else nil.
  """
  @spec context(String.t() | map() | nil) :: pos_integer() | nil
  def context(key) when is_binary(key), do: context(get(key))

  def context(%{context: tokens}) when is_integer(tokens) and tokens > 0, do: tokens

  def context(%{llm_db: {provider, id}}) do
    case safe_model({provider, id}) do
      {:ok, model} -> get(model.limits || %{}, :context)
      _ -> nil
    end
  end

  def context(_), do: nil

  defp catalogue_cost({provider, id}) do
    case safe_model({provider, id}) do
      {:ok, model} -> model.cost
      _ -> nil
    end
  end

  defp catalogue_cost(_), do: nil

  defp number(map, key) when is_map(map) do
    case Map.get(map, key) || Map.get(map, Atom.to_string(key)) do
      n when is_number(n) -> n * 1.0
      _ -> nil
    end
  end

  defp number(_other, _key), do: nil

  @doc """
  The entry for `model_id` under `provider` (default: the local's `:vllm`
  overlay, then any provider llm_db resolves). Never raises: an unknown model
  gets nil limits and capability flags.
  """
  @spec entry(String.t(), atom() | nil) :: entry()
  def entry(model_id, provider \\ :vllm) when is_binary(model_id) do
    model = lookup(provider, model_id)
    caps = (model && model.capabilities) || %{}
    limits = (model && model.limits) || %{}

    %{
      id: model_id,
      provider: model && model.provider,
      context: get(limits, :context),
      output: get(limits, :output),
      tools?: enabled?(get(caps, :tools)),
      reasoning?: enabled?(get(caps, :reasoning)),
      declared_revision: declared_revision(model_id),
      fingerprint: Harness.Model.Fingerprint.current(model_id)
    }
  end

  defp lookup(provider, model_id) do
    case provider && safe_model({provider, model_id}) do
      {:ok, model} ->
        model

      _ ->
        case safe_model(model_id) do
          {:ok, model} -> model
          _ -> nil
        end
    end
  end

  defp safe_model(spec) do
    LLMDB.model(spec)
  rescue
    _ -> :error
  end

  defp declared_revision(model_id) do
    :harness
    |> Application.get_env(:local_model, [])
    |> Keyword.get(:models, %{})
    |> Map.get(model_id, %{})
    |> Map.get(:revision, "undeclared")
  end

  defp get(map, key) when is_map(map), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))
  defp get(_other, _key), do: nil

  defp enabled?(true), do: true
  defp enabled?(%{} = m), do: get(m, :enabled) == true
  defp enabled?(_), do: false
end
