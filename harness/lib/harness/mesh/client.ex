defmodule Harness.Mesh.Client do
  @moduledoc """
  The outbound half of the mesh: call a peer's RPC endpoint.

  A peer's card gives its RPC url; the shared workspace secret authenticates.
  Every call is one JSON-RPC 2.0 request over Finch (the harness's model
  client already runs one), with a hard timeout — a hung peer answers as an
  error, never as a wait. `send_message/4` is what the hello round and the
  send verb use; `memory_get/3` and `memory_set/4` are the shared-memory
  half.
  """

  @timeout_ms 10_000

  @doc "Fetch a peer's agent card; answers `{:ok, card}` or `{:error, reason}`."
  def card(card_url) do
    case request("GET", card_url, nil, nil) do
      {:ok, body} -> {:ok, body}
      e -> e
    end
  end

  @doc "One line to a peer: `SendMessage`, then return its result."
  def send_message(rpc_url, secret, text, opts \\ []) do
    params = %{
      "messageId" => Keyword.get_lazy(opts, :message_id, fn -> Ecto.UUID.generate() end),
      "text" => text
    }

    params =
      params
      |> maybe_put("metadata", %{"subject" => Keyword.get(opts, :subject)})
      |> maybe_put("contextId", Keyword.get(opts, :thread_id))
      |> maybe_put("from", Keyword.get(opts, :from))

    rpc(rpc_url, secret, "SendMessage", params)
  end

  @doc "Read one inbound message on the peer (`ReadMessage`); marks it read there."
  def read_message(rpc_url, secret, id) do
    rpc(rpc_url, secret, "ReadMessage", %{"id" => id})
  end

  @doc "Read one key of the peer's shared memory."
  def memory_get(rpc_url, secret, key) do
    rpc(rpc_url, secret, "MemoryGet", %{"key" => key})
  end

  @doc "Write one key of the peer's shared memory."
  def memory_set(rpc_url, secret, key, value, author \\ nil) do
    params = %{"key" => key, "value" => value}
    params = if author, do: Map.put(params, "from", author), else: params
    rpc(rpc_url, secret, "MemorySet", params)
  end

  defp rpc(rpc_url, secret, method, params) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => Ecto.UUID.generate(),
        "method" => method,
        "params" => params
      })

    case request("POST", rpc_url, body, secret) do
      {:ok, %{"result" => result}} -> {:ok, result}
      {:ok, %{"error" => error}} -> {:error, error}
      e -> e
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp request(method, url, body, secret) do
    headers = [{"content-type", "application/json"}]
    headers = if secret, do: [{"authorization", "Bearer " <> secret} | headers], else: headers

    req = Finch.build(method, url, headers, body)

    case Finch.request(req, Harness.Finch, receive_timeout: @timeout_ms) do
      {:ok, %Finch.Response{status: 200, body: body}} ->
        {:ok, Jason.decode!(body)}

      {:ok, %Finch.Response{status: 401}} ->
        {:error, "unauthorized"}

      {:ok, %Finch.Response{status: status}} ->
        {:error, "http #{status}"}

      {:error, e} ->
        {:error, Exception.message(e)}
    end
  end
end
