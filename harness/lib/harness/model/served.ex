defmodule Harness.Model.Served do
  @moduledoc """
  Who actually served a cloud model call, and the fingerprint that follows
  .

  OpenRouter routes a model id across providers, so the model and provider
  that answered can differ from call to call. Its response carries them
  (`model`, and `provider` as a name such as `"Alibaba"`). req_llm's request
  stop event hands them over only when the call asks for raw payload capture
  (`Harness.AI.GuardedReqLLM` asks for it on cloud calls only, and the
  telemetry handler keeps just these two strings, never the payload).

  `extract/1` is defensive: it looks where req_llm puts the response (the
  `response_payload`) and in provider metadata, and returns `nil` fields when
  they are not there. A call whose provider was not reported is recorded as
  `"unreported"`, never guessed.

  The **fingerprint of a cloud call** is not behavioural (canary prompts cost
  money and a hosted model has no OpenAI-compatible to probe). It is the registry key, the
  served model id and the serving provider:

      "or1:sonnet-5-5:anthropic/claude-sonnet-5.5:Anthropic"

  Two cloud rows pair only when that string matches.
  """

  @type t :: %{model: String.t() | nil, provider: String.t() | nil}

  @doc "The served model and provider found in a request stop event's metadata `meta`."
  @spec extract(map()) :: t()
  def extract(meta) when is_map(meta) do
    sources =
      [
        get(meta, :response_payload),
        get(get(meta, :response_payload), :provider_meta),
        get(meta, :provider_meta),
        get(meta, :provider_metadata)
      ]
      |> Enum.filter(&is_map/1)

    %{
      model: first_string(sources, [:model, :served_model]),
      provider: first_string(sources, [:provider, :provider_name, :served_provider])
    }
  rescue
    _ -> %{model: nil, provider: nil}
  end

  def extract(_other), do: %{model: nil, provider: nil}

  @doc "The cloud fingerprint for registry `key` and a served `%{model:, provider:}`."
  @spec fingerprint(String.t(), t()) :: String.t()
  def fingerprint(key, served) do
    "or1:" <>
      key <> ":" <> (served[:model] || "unreported") <> ":" <> (served[:provider] || "unreported")
  end

  # --- private ---------------------------------------------------------------

  defp first_string(sources, keys) do
    Enum.find_value(sources, fn source ->
      Enum.find_value(keys, fn key ->
        case get(source, key) do
          value when is_binary(value) and value != "" -> value
          _ -> nil
        end
      end)
    end)
  end

  defp get(map, key) when is_map(map), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))
  defp get(_other, _key), do: nil
end
