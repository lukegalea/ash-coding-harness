defmodule Harness.Mesh.Surface do
  @moduledoc """
  The harness's A2A v1.0 JSON-RPC surface: an agent card and an RPC endpoint.

  `GET /.well-known/agent-card.json` answers the card (who this harness is,
  where its RPC lives, what it can do). `POST /rpc` speaks A2A v1.0 JSON-RPC
  2.0 with a bearer secret from the environment:

  - `SendMessage` — store an inbound message, answer its row id
  - `ReadMessage` — return and mark one inbound message read
  - `MemoryGet` / `MemorySet` — the shared memory

  Static peers only, no discovery: the card is how a peer that was given this
  address confirms the workspace and the name before its first send.

  This is a bare plug on purpose, not Plug.Router: the per-instance config
  (name, secret, port) has to reach the handler, and a bare plug's `call/2`
  receives exactly the opts `init/1` was given. Tests start two surfaces with
  different names and secrets; a surface started without opts (the app's own
  child) falls back to the environment.

  The secret is `HARNESS_MESH_SECRET`, the name `HARNESS_AGENT_NAME`, the
  port `HARNESS_MESH_PORT`; with no port the surface does not start (the
  default: a harness that is not part of a mesh exposes nothing).
  """

  @behaviour Plug

  require Ash.Query
  import Plug.Conn

  alias Harness.Mesh.{Memory, Message}

  @protocol_version "1.0"

  @impl true
  def init(opts), do: Enum.into(opts || [], %{})

  @impl true
  def call(conn, opts)

  def call(%{method: "GET", path_info: [".well-known", "agent-card.json"]} = conn, opts) do
    card = %{
      name: name(opts),
      protocolVersion: @protocol_version,
      url: rpc_url(opts),
      workspace: workspace(opts),
      capabilities: %{messages: true, memory: true}
    }

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, Jason.encode!(card))
  end

  def call(%{method: "POST", path_info: ["rpc"]} = conn, opts) do
    if authorized?(conn, opts) do
      body = read_json(conn)
      rpc(conn, body)
    else
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(401, Jason.encode!(%{"error" => "unauthorized"}))
    end
  end

  # A source system's signed notification. There is no bearer here: the
  # body's own signature is the credential, so the raw body is read first
  # and nothing is parsed before it checks out.
  def call(%{method: "POST", path_info: ["webhooks", system]} = conn, _opts) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn, length: 1_048_576)

    case Harness.Work.Intake.webhook(system, raw, Map.new(conn.req_headers)) do
      {:ok, status, _info} ->
        reply_json(conn, 200, %{"status" => to_string(status)})

      {:error, :unknown_system} ->
        reply_json(conn, 404, %{"error" => "unknown_system"})

      {:error, :bad_signature} ->
        reply_json(conn, 401, %{"error" => "bad_signature"})

      # Not ours to fix: say so once, so the system does not retry a
      # notification that will never land.
      {:error, reason} ->
        reply_json(conn, 202, %{"error" => to_string(inspect(reason))})
    end
  end

  def call(conn, _opts), do: send_resp(conn, 404, "not found")

  defp reply_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end

  # -- the rpc methods -------------------------------------------------------

  defp rpc(%Plug.Conn{} = conn, %{"method" => method} = body) do
    id = body["id"]
    params = body["params"] || %{}

    case method_dispatch(method, params) do
      {:ok, result} ->
        send_rpc(conn, id, %{"result" => result})

      {:error, code, text} ->
        send_rpc(conn, id, %{"error" => %{"code" => code, "message" => text}})
    end
  rescue
    e ->
      id = if is_map(conn.body_params), do: conn.body_params["id"], else: nil
      send_rpc(conn, id, %{"error" => %{"code" => -32_603, "message" => Exception.message(e)}})
  end

  defp rpc(conn, _body) do
    send_rpc(conn, nil, %{"error" => %{"code" => -32_600, "message" => "invalid request"}})
  end

  defp method_dispatch("SendMessage", params) do
    body = params["text"] || ""

    if body == "" do
      {:error, -32_602, "SendMessage needs text"}
    else
      {:ok, row} =
        Message
        |> Ash.Changeset.for_create(:receive, %{
          peer: params["from"] || "unknown",
          subject: subject_from(params),
          body: body,
          thread_id: params["contextId"],
          message_id: params["messageId"]
        })
        |> Ash.create(authorize?: false)

      {:ok, %{"id" => row.id, "kind" => "message"}}
    end
  end

  defp method_dispatch("ReadMessage", params) do
    case fetch_message(params["id"]) do
      {:ok, %Message{} = row} ->
        {:ok, row} = Ash.update(row, %{}, action: :read, authorize?: false)

        {:ok,
         %{
           "id" => row.id,
           "from" => row.peer,
           "subject" => row.subject,
           "text" => row.body,
           "contextId" => row.thread_id,
           "readAt" => iso(row.read_at)
         }}

      _ ->
        {:error, -32_602, "unknown message"}
    end
  end

  defp method_dispatch("MemoryGet", params) do
    case Memory |> Ash.Query.filter(key == ^params["key"]) |> Ash.read(authorize?: false) do
      {:ok, [%Memory{} = row]} ->
        {:ok, %{"key" => row.key, "value" => row.value, "author" => row.author}}

      {:ok, []} ->
        {:ok, %{"key" => params["key"], "value" => nil}}

      {:error, e} ->
        {:error, -32_603, Exception.message(e)}
    end
  end

  defp method_dispatch("MemorySet", params) do
    case params do
      %{"key" => k, "value" => v} when is_binary(k) and k != "" and is_binary(v) ->
        {:ok, _} =
          Memory
          |> Ash.Changeset.for_create(:put, %{key: k, value: v, author: params["from"]})
          |> Ash.create(authorize?: false)

        {:ok, %{"ok" => true}}

      _ ->
        {:error, -32_602, "MemorySet needs key and value"}
    end
  end

  defp method_dispatch(method, _params), do: {:error, -32_601, "unknown method #{method}"}

  defp fetch_message(id) when is_binary(id) do
    Message |> Ash.Query.filter(id == ^id) |> Ash.read_one(authorize?: false)
  end

  defp fetch_message(_), do: {:error, :no_id}

  defp subject_from(%{"metadata" => %{"subject" => s}}) when is_binary(s), do: s
  defp subject_from(_), do: nil

  # -- plumbing --------------------------------------------------------------

  defp read_json(conn) do
    {:ok, raw, _conn} = Plug.Conn.read_body(conn)

    case Jason.decode(raw) do
      {:ok, body} when is_map(body) -> body
      _ -> %{}
    end
  end

  defp send_rpc(conn, id, payload) do
    body = Jason.encode!(Map.put(payload, "id", id))

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, body)
  end

  defp authorized?(conn, opts) do
    secret = secret(opts)
    secret != "" and bearer_token(conn) == secret
  end

  defp bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> rest] -> String.trim(rest)
      _ -> ""
    end
  end

  defp iso(nil), do: nil
  defp iso(dt), do: DateTime.to_iso8601(dt)

  # -- configuration ---------------------------------------------------------

  defp name(opts), do: opts[:name] || agent_name()
  defp secret(opts), do: opts[:secret] || mesh_secret()

  # The workspace named on the card is what a peer compares its own
  # registration against before its first send.
  defp workspace(opts), do: opts[:workspace] || System.get_env("HARNESS_MESH_WORKSPACE")

  defp rpc_url(opts) do
    port = opts[:port] || mesh_port()

    if port do
      "http://#{System.get_env("HARNESS_MESH_HOST") || "127.0.0.1"}:#{port}/rpc"
    else
      "http://127.0.0.1:0/rpc"
    end
  end

  @doc "This harness's mesh name (the card's name, the `from` on outbound sends)."
  def agent_name do
    System.get_env("HARNESS_AGENT_NAME") || "harness"
  end

  @doc """
  The shared workspace secret; empty means the RPC endpoint refuses
  everything.
  """
  def mesh_secret do
    System.get_env("HARNESS_MESH_SECRET") || ""
  end

  @doc "The port from the environment; `nil` means the surface must not start."
  def mesh_port do
    case System.get_env("HARNESS_MESH_PORT") do
      nil ->
        nil

      p ->
        case Integer.parse(p) do
          {n, ""} -> n
          _ -> nil
        end
    end
  end

  # -- supervision -----------------------------------------------------------

  @doc false
  def child_spec(_arg) do
    case mesh_port() do
      nil ->
        %{
          id: __MODULE__,
          start: {__MODULE__, :start_disabled, []},
          type: :worker,
          restart: :permanent,
          shutdown: 500
        }

      port ->
        %{
          id: __MODULE__,
          start: {Bandit, :start_link, [[plug: __MODULE__, port: port]]},
          type: :supervisor,
          restart: :permanent,
          shutdown: 5_000
        }
    end
  end

  # A supervisor takes :ignore as "no child"; a nil pid would be rejected.
  @doc false
  def start_disabled, do: :ignore
end
