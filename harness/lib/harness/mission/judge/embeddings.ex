defmodule Harness.Mission.Judge.Embeddings do
  @moduledoc """
  Stage 1 of the acceptance judge (`AshAcceptance.Judge.Embedder`) on the local
  OpenAI-compatible's OpenAI-compatible embeddings endpoint (`POST <base_url>/embeddings`).

  Options: `base_url` (ending in `/v1`), `model`, `timeout_ms` (60 000), `digest`
  (pinned; the endpoint reports none, so leave it unset), `http` (a stub
  `fn request -> {:ok, body} | {:error, reason} end`, for tests).

  An error never names the endpoint: it says which stage failed and how.
  """

  @behaviour AshAcceptance.Judge.Component
  @behaviour AshAcceptance.Judge.Embedder

  @impl AshAcceptance.Judge.Component
  def configure(opts) do
    case {opts[:base_url], opts[:model]} do
      {base, model} when is_binary(base) and base != "" and is_binary(model) and model != "" ->
        {:ok,
         %{
           base_url: String.trim_trailing(base, "/"),
           model: model,
           timeout_ms: opts[:timeout_ms] || 60_000,
           http: opts[:http]
         }}

      _ ->
        {:error, {:invalid_config, "the embeddings judge component needs base_url and model"}}
    end
  end

  @impl AshAcceptance.Judge.Component
  def identity(conf),
    do: {:ok, %{"model" => conf.model, "digest" => nil, "runtime" => "openai-embeddings"}}

  @impl AshAcceptance.Judge.Embedder
  def embed(_conf, [], _type), do: {:ok, []}

  def embed(conf, texts, _type) do
    request = %{url: conf.base_url <> "/embeddings", json: %{model: conf.model, input: texts}}

    case post(conf, request) do
      {:ok, %{"data" => data}} when is_list(data) and length(data) == length(texts) ->
        {:ok, data |> Enum.sort_by(& &1["index"]) |> Enum.map(& &1["embedding"])}

      {:ok, _other} ->
        {:error, {:bad_response, "the embeddings endpoint did not answer one vector per text"}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp post(%{http: http}, request) when is_function(http, 1), do: http.(request)

  defp post(conf, request) do
    case Req.post(request.url, json: request.json, receive_timeout: conf.timeout_ms, retry: false) do
      {:ok, %{status: 200, body: body}} ->
        {:ok, body}

      {:ok, %{status: status}} ->
        {:error, {:http_error, "embeddings answered HTTP #{status}"}}

      {:error, %{__exception__: true} = e} ->
        {:error, {:endpoint_down, e.__struct__ |> inspect()}}

      {:error, _} ->
        {:error, {:endpoint_down, "embeddings unreachable"}}
    end
  end
end
