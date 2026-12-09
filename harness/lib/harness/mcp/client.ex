defmodule Harness.Mcp.Client do
  @moduledoc """
  The MCP streamable-HTTP client for the ash_agent_tools daemon.

  The daemon (started per workspace by `Harness.Daemons.Pool`) serves one
  loopback endpoint; the wire contract, verified live 2026-11-14:

    * request — `POST http://127.0.0.1:<port>/` with JSON-RPC 2.0:
      `{"jsonrpc":"2.0","id":N,"method":"tools/call",
        "params":{"name":TOOL,"arguments":ARGS}}`
    * response — `{"id":N,"result":{"content":[{"type":"text",
      "text":"<inner JSON>"}],"isError":bool},"jsonrpc":"2.0"}` — the
      tool payload is **double-encoded**: the text is decoded again.
    * a tool-level failure is `isError: true` with diagnostic text; a
      JSON-RPC-level failure is an `error` object.

  Timeout 120s (reload and compile-gated calls are slow). ONE retry on a
  refused connection (the daemon may be mid-boot); no retry on tool-level
  or JSON-RPC errors. The transport is injectable via the `:mcp_transport`
  config key for tests (see `Harness.Mcp.ClientTest`); production runs the
  Req implementation.
  """

  @timeout 120_000
  @retry_delay_ms 500

  @doc """
  Calls one daemon tool. Returns `{:ok, payload}` (the decoded inner
  JSON) or `{:error, reason}`.
  """
  def call(port, tool, args \\ %{}) when is_integer(port) and is_binary(tool) do
    id = System.unique_integer([:positive])

    body = %{
      "jsonrpc" => "2.0",
      "id" => id,
      "method" => "tools/call",
      "params" => %{"name" => tool, "arguments" => args}
    }

    attempt = fn -> post(base_url(port), body) end

    case attempt.() do
      {:ok, response} ->
        interpret(response)

      {:error, {:transport, :refused, _detail}} ->
        # The daemon may be mid-boot (compile-don't-start takes a minute
        # cold): one retry, then fail.
        Process.sleep(@retry_delay_ms)

        case attempt.() do
          {:ok, response} -> interpret(response)
          other -> other
        end

      other ->
        other
    end
  end

  @doc "The tool cards the daemon advertises (`tools/list`)."
  def list_tools(port) do
    id = System.unique_integer([:positive])

    body = %{"jsonrpc" => "2.0", "id" => id, "method" => "tools/list"}

    case post(base_url(port), body) do
      {:ok, response} ->
        case result(response) do
          %{"tools" => tools} when is_list(tools) ->
            {:ok, Enum.map(tools, fn t -> %{name: t["name"], description: t["description"]} end)}

          other ->
            {:error, {:malformed, :list_tools, other}}
        end

      other ->
        other
    end
  end

  @doc "The daemon base URL for a registry port (config overridable)."
  def base_url(port) do
    base = Application.get_env(:harness, :mcp_base, "http://127.0.0.1")
    "#{base}:#{port}/"
  end

  # The JSON-RPC result/error keys are top-level (the verified envelope).
  defp result(response) do
    cond do
      is_map(Map.get(response, "error")) ->
        nil

      is_map(Map.get(response, "result")) ->
        response["result"]

      true ->
        nil
    end
  end

  defp interpret(response) do
    case response do
      %{"error" => error} when is_map(error) ->
        {:error, {:jsonrpc, error}}

      %{"result" => %{"isError" => true, "content" => content}} ->
        {:error, {:tool, inner_text(content)}}

      %{"result" => %{"content" => content}} ->
        case decode_inner(inner_text(content)) do
          {:ok, payload} -> {:ok, payload}
          {:error, reason} -> {:error, {:decode, reason}}
        end

      other ->
        {:error, {:malformed, other}}
    end
  end

  # The tool payload is double-encoded: one JSON text item inside
  # content, itself a JSON document.
  defp inner_text(content) when is_list(content) do
    content
    |> Enum.find_value(%{}, fn
      %{"type" => "text", "text" => text} -> text
      _ -> nil
    end)
  end

  defp inner_text(other), do: other

  defp decode_inner(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, reason} -> {:error, reason}
    end
  end

  defp decode_inner(other), do: {:ok, other}

  # The injectable transport seam: tests substitute a closure; production
  # runs Req. The closure receives (method, url, body) and returns
  # {:ok, decoded_body_map} | {:error, {:transport, tag, detail}}.
  defp post(url, body) do
    case Application.get_env(:harness, :mcp_transport, nil) do
      fun when is_function(fun, 3) ->
        fun.(:post, url, body)

      nil ->
        real_post(url, body)
    end
  end

  defp real_post(url, body) do
    request =
      Req.new(
        method: :post,
        url: url,
        json: body,
        receive_timeout: @timeout
      )

    # `Req.run/1` is the documented "request and response or error" API.
    # `Req.Request.run_request/1` raises on the error path in req 0.7.5,
    # which would escape into the vendor dispatch as an outcome_unknown
    # invocation.
    case Req.run(request) do
      {_, %Req.Response{status: status} = response} when status in 200..299 ->
        {:ok, normalize(response.body)}

      {_, %Req.Response{status: status}} ->
        {:error, {:transport, :http_status, status}}

      {_, exception} when is_struct(exception, Exception) ->
        {:error, {:transport, exception.__struct__, Exception.message(exception)}}

      {_, other} ->
        {:error, {:transport, :malformed, inspect(other)}}
    end
  end

  defp normalize(body) when is_map(body), do: body

  defp normalize(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      _ -> body
    end
  end

  defp normalize(other), do: other
end
