defmodule Harness.AI.ReasoningCap do
  @moduledoc """
  A per-agent-version limit on how much a model may reason before it must act.

  The harness's model calls are 73% decode on the local 27B, and 81% of its output tokens are
  reasoning. No provider path this harness uses honours a token budget (on OpenRouter's pinned
  Qwen providers only `reasoning.enabled=false` changes anything; the local serve documents no
  limit, only `chat_template_kwargs.enable_thinking`), so the cap is the harness's:
  `Harness.AI.GuardedReqLLM` counts the reasoning a stream has produced, and when the estimate
  reaches the cap it closes the stream and asks the SAME call again with thinking switched off
  (`thinking_off_hook/1`). The model answers without reasoning that one call; the next step
  reasons again, under the cap again. Default: none (no cap, behaviour unchanged).

  ## Configuration

  `config :harness, :reasoning_cap` (runtime.exs reads `HARNESS_REASONING_CAP`): `nil` (no cap),
  a positive integer (every agent version), a map `%{"coder-bench-wall" => 1200}` (those versions
  only), or the string form of either (`"1200"`, `"coder-bench-wall:1200,coder:900"`), the
  environment's.

  ## The estimate

  A stream reports its reasoning tokens only when it ends, so a cap decided mid-stream needs an
  estimate: `max(thinking chunks, ceil(thinking bytes / 4))`. A provider that streams one token per
  chunk (the OpenAI-compatible servers behind OpenRouter) makes the chunk count exact; one that
  batches several tokens per chunk (speculative decoding) is covered by the byte count for prose.
  The estimate is journaled on every capped-run attempt (`model_calls.reasoning_est`) beside the
  provider's own `usage.reasoning_tokens` where the stream finished, so its error is measured, not assumed.
  """

  @providers [:openrouter, :openai]

  @type cap :: pos_integer() | nil

  @doc """
  The cap for an agent version (`%{key: key}`), from the application environment: `nil` or a
  positive integer. A malformed setting is an error, not a silent no-cap.
  """
  @spec for_version(%{optional(:key) => String.t()}) :: {:ok, cap()} | {:error, term()}
  def for_version(version) when is_map(version) do
    case Application.get_env(:harness, :reasoning_cap) do
      nil -> {:ok, nil}
      setting -> setting |> parse() |> resolve(Map.get(version, :key))
    end
  end

  @doc """
  Parses a setting: a positive integer, `"1200"`, `"key:1200,key2:900"` or a map of key to
  positive integer. `{:ok, nil | pos_integer | %{key => pos_integer}}` or `{:error, {:bad_reasoning_cap, setting}}`.
  """
  @spec parse(term()) ::
          {:ok, nil | pos_integer() | %{String.t() => pos_integer()}} | {:error, term()}
  def parse(nil), do: {:ok, nil}
  def parse(n) when is_integer(n) and n > 0, do: {:ok, n}

  def parse(map) when is_map(map) do
    if map_size(map) > 0 and
         Enum.all?(map, fn {k, v} -> is_binary(k) and is_integer(v) and v > 0 end),
       do: {:ok, map},
       else: {:error, {:bad_reasoning_cap, map}}
  end

  def parse(text) when is_binary(text) do
    text = String.trim(text)

    cond do
      text == "" -> {:ok, nil}
      match?({_n, ""}, Integer.parse(text)) -> text |> String.to_integer() |> parse()
      true -> parse_pairs(text)
    end
  end

  def parse(other), do: {:error, {:bad_reasoning_cap, other}}

  defp parse_pairs(text) do
    pairs =
      for part <- String.split(text, ",", trim: true) do
        case String.split(part, ":", parts: 2) do
          [key, n] ->
            case Integer.parse(n) do
              {v, ""} when v > 0 and key != "" -> {key, v}
              _ -> :bad
            end

          _ ->
            :bad
        end
      end

    if pairs != [] and :bad not in pairs,
      do: {:ok, Map.new(pairs)},
      else: {:error, {:bad_reasoning_cap, text}}
  end

  defp resolve({:ok, nil}, _key), do: {:ok, nil}
  defp resolve({:ok, n}, _key) when is_integer(n), do: {:ok, n}
  defp resolve({:ok, %{} = by_key}, key), do: {:ok, Map.get(by_key, key)}
  defp resolve({:error, _} = error, _key), do: error

  @doc """
  Whether an agent version runs with reasoning switched OFF for every call (`config :harness, :reasoning`;
  runtime.exs reads `HARNESS_REASONING`): `{:ok, :off | nil}`. The setting is `"off"` (every version),
  `"coder-bench-wall:off,coder:off"` (those versions), or `nil` (default: the model reasons as it does).
  Anything else is an error, never a silent no-op.
  """
  @spec thinking_for_version(%{optional(:key) => String.t()}) ::
          {:ok, :off | nil} | {:error, term()}
  def thinking_for_version(version) when is_map(version) do
    case Application.get_env(:harness, :reasoning) do
      nil -> {:ok, nil}
      setting -> setting |> parse_thinking() |> resolve_thinking(Map.get(version, :key))
    end
  end

  @doc "Parses a reasoning setting: `\"off\"`, `\"key:off,key2:off\"` or empty."
  @spec parse_thinking(term()) :: {:ok, nil | :off | %{String.t() => :off}} | {:error, term()}
  def parse_thinking(nil), do: {:ok, nil}

  def parse_thinking(text) when is_binary(text) do
    case String.trim(text) do
      "" ->
        {:ok, nil}

      "off" ->
        {:ok, :off}

      other ->
        pairs = for part <- String.split(other, ",", trim: true), do: String.split(part, ":")

        if pairs != [] and Enum.all?(pairs, &match?([key, "off"] when key != "", &1)),
          do: {:ok, Map.new(pairs, fn [key, "off"] -> {key, :off} end)},
          else: {:error, {:bad_reasoning, text}}
    end
  end

  def parse_thinking(other), do: {:error, {:bad_reasoning, other}}

  defp resolve_thinking({:ok, nil}, _key), do: {:ok, nil}
  defp resolve_thinking({:ok, :off}, _key), do: {:ok, :off}
  defp resolve_thinking({:ok, %{} = by_key}, key), do: {:ok, Map.get(by_key, key)}
  defp resolve_thinking({:error, _} = error, _key), do: error

  @doc "Whether a model spec's provider has a known way to switch thinking off for the capped call's retry."
  @spec supported?(term()) :: boolean()
  def supported?(model), do: provider(model) in @providers

  @doc """
  The estimate of reasoning tokens streamed so far: `max(chunks, ceil(bytes / 4))`.
  """
  @spec estimate(non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def estimate(chunks, bytes), do: max(chunks, div(bytes + 3, 4))

  @doc """
  A req_llm `on_finch_request` callback that adds the provider's "thinking off" fields to the JSON
  request body just before it is sent:

    * `:openrouter` -> `"reasoning": {"enabled": false}` (probed: 0 reasoning tokens on both pinned providers)
    * `:openai` (an OpenAI-compatible server such as the local serve) -> `"reasoning_effort": "none"` AND
      `"chat_template_kwargs": {"enable_thinking": false}`. Probed on the local serve: the
      `chat_template_kwargs` switch (the one `Harness.Model.Fingerprint` sends, and the one this hook sent
      alone before) is accepted and IGNORED, a streamed tool request still reasoned 3,000 of 3,000 tokens
      and a capped call's retry reasoned 22,207 tokens; `reasoning_effort: "none"` is what turns its
      thinking off (0 reasoning tokens, streamed with tools). The kwargs stay for servers that read them.

  Existing keys of those maps are kept; the rest of the body is untouched. A provider without a
  known switch has none: `{:error, {:reasoning_cap_unsupported, provider}}`.
  """
  @spec thinking_off_hook(term()) ::
          {:ok, (Finch.Request.t() -> Finch.Request.t())} | {:error, term()}
  def thinking_off_hook(model) do
    case provider(model) do
      :openrouter ->
        {:ok, merge_hook(%{"reasoning" => %{"enabled" => false}})}

      :openai ->
        {:ok,
         merge_hook(%{
           "reasoning_effort" => "none",
           "chat_template_kwargs" => %{"enable_thinking" => false}
         })}

      other ->
        {:error, {:reasoning_cap_unsupported, other}}
    end
  end

  defp merge_hook(patch) do
    fn %Finch.Request{body: body} = request ->
      merged =
        body
        |> IO.iodata_to_binary()
        |> Jason.decode!()
        |> deep_merge(patch)
        |> Jason.encode!()

      %{request | body: merged}
    end
  end

  defp deep_merge(left, right) when is_map(left) and is_map(right) do
    Map.merge(left, right, fn _k, l, r -> deep_merge(l, r) end)
  end

  defp deep_merge(_left, right), do: right

  defp provider(%{provider: provider}) when is_atom(provider), do: provider
  defp provider(_), do: nil
end
