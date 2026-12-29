defmodule Harness.MeshTest do
  @moduledoc """
  The mesh natively: the card, the RPC surface's auth and methods, the hello
  round, the inbox, and the shared memory — against two real Bandit surfaces
  on ephemeral ports (agent `harness-a` and agent `harness-b`, different
  secrets), one store.

  The store is shared because both surfaces serve this VM's harness app; the
  wire, the auth, the inbox and the memory semantics are what the test owns.
  """
  use ExUnit.Case, async: false

  alias Harness.Mesh
  alias Harness.Mesh.Surface
  alias Harness.Repo

  # One shared workspace secret — the mesh's trust model: whoever holds it is
  # in the workspace. Each surface is a different agent (a different name).
  @secret "mesh-secret"
  @a %{name: "harness-a"}
  @b %{name: "harness-b"}

  setup do
    {:ok, _} = Application.ensure_all_started(:harness)
    # The CLI verbs take the secret from the environment, the way a real
    # deployment has it; surfaces carry theirs in opts.
    System.put_env("HARNESS_MESH_SECRET", @secret)

    for table <- ["mesh_messages", "mesh_memory", "mesh_peers"] do
      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM #{table}", [])
    end

    {:ok, srv_a, port_a} = start_surface(@a.name, @secret)
    {:ok, srv_b, port_b} = start_surface(@b.name, @secret)
    ports = %{a: port_a, b: port_b}

    on_exit(fn ->
      System.delete_env("HARNESS_MESH_SECRET")
      # Supervisor.stop/3 hangs on a ThousandIsland tree (:infinity on :sys);
      # a kill frees the listening sockets at once and is fine in a test.
      for srv <- [srv_a, srv_b], Process.alive?(srv), do: Process.exit(srv, :kill)

      for table <- ["mesh_messages", "mesh_memory", "mesh_peers"] do
        Ecto.Adapters.SQL.query(Repo, "DELETE FROM #{table}", [])
      end
    end)

    %{ports: ports}
  end

  # A free port can collide with a surface from a previous test whose socket is
  # still being torn down, so the bind itself retries on :eaddrinuse.
  defp start_surface(name, secret) do
    try do
      for _ <- 1..10 do
        port = free_port()

        case Bandit.start_link(
               plug: {Surface, [name: name, secret: secret, port: port, workspace: "a2a-mesh"]},
               port: port
             ) do
          {:ok, srv} -> throw({:ok, srv, port})
          {:error, :eaddrinuse} -> :retry
          e -> throw(e)
        end
      end

      throw({:error, "no free port after 10 tries"})
    catch
      :throw, thrown -> thrown
    end
  end

  test "the card answers the name, the protocol and the rpc url", %{ports: ports} do
    {:ok, card} = Mesh.Client.card(card_url(ports.a))

    assert card["name"] == @a.name
    assert card["protocolVersion"] == "1.0"
    assert card["capabilities"] == %{"messages" => true, "memory" => true}
    assert card["url"] =~ ":#{Integer.to_string(ports.a)}/rpc"
  end

  test "the rpc endpoint refuses a wrong or missing secret", %{ports: ports} do
    assert {:error, "unauthorized"} =
             Mesh.Client.send_message(rpc_url(ports.a), "wrong", "hi", from: "x")

    assert {:error, "unauthorized"} =
             Mesh.Client.send_message(rpc_url(ports.a), "", "hi", from: "x")
  end

  test "a hello round delivers to every registered peer and touches last_seen", %{ports: ports} do
    {:ok, _} =
      Harness.Mesh.Peer
      |> Ash.Changeset.for_create(:register, %{name: @b.name, card_url: card_url(ports.b)})
      |> Ash.create(authorize?: false)

    results = Mesh.hello(name: @a.name, lane: "test", secret: @secret)

    assert [{name_b, {:ok, %{"kind" => "message"}}}] = results
    assert name_b == @b.name

    # The message landed on b's inbox, and a's registry saw b alive.
    inbox = Mesh.inbox(true)
    assert [%{peer: sender, body: body}] = inbox
    assert sender == @a.name
    assert body == "harness-a online, lane test"
    assert [%{last_seen_at: seen}] = peers()
    assert seen
  end

  test "a hello round answers an error for a peer whose card does not exist", %{ports: _ports} do
    {:ok, _} =
      Harness.Mesh.Peer
      |> Ash.Changeset.for_create(:register, %{name: "ghost", card_url: card_url(free_port())})
      |> Ash.create(authorize?: false)

    assert [{_, {:error, _}}] = Mesh.hello(name: @a.name, lane: "test", secret: @secret)
  end

  test "send records the outbound row, the peer's inbox holds it, and read marks it", %{
    ports: ports
  } do
    {:ok, _} =
      Harness.Mesh.Peer
      |> Ash.Changeset.for_create(:register, %{name: @b.name, card_url: card_url(ports.b)})
      |> Ash.create(authorize?: false)

    assert {:ok, %{"kind" => "message"}} =
             Mesh.send(@b.name, "tension", "TENSION: the grader needs a port doc",
               thread_id: "thread-1",
               name: @a.name,
               secret: @secret
             )

    # Outbound recorded on the sender's side.
    outbox = Harness.Mesh.Message |> Ash.Query.for_read(:outbox) |> Ash.read!(authorize?: false)
    assert [%{peer: out_peer, subject: "tension", body: body}] = outbox
    assert out_peer == @b.name
    assert body =~ "port doc"

    # The thread id answers the same id on read, and read stamps read_at.
    assert [%{id: id}] = Mesh.inbox(true)
    {:ok, read} = Mesh.read_message(id)
    assert read.thread_id == "thread-1"
    assert read.read_at
    assert Mesh.inbox(true) == []
    assert length(Mesh.inbox(false)) == 1
  end

  test "the shared memory round-trips with the author recorded", %{ports: ports} do
    assert Mesh.mem_set("status/harness", "idle", "harness") == :ok
    assert {:ok, "idle"} = Mesh.mem_get("status/harness")
    assert {:ok, nil} = Mesh.mem_get("status/unknown")

    # A peer writes over it; last write wins and the author changes.
    assert {:ok, %{"ok" => true}} =
             Mesh.Client.memory_set(
               rpc_url(ports.a),
               @secret,
               "status/harness",
               "on pin 15585e6",
               "bench"
             )

    assert {:ok, "on pin 15585e6"} = Mesh.mem_get("status/harness")

    row = Harness.Mesh.Memory |> Ash.read_one!(authorize?: false)
    assert row.author == "bench"
  end

  test "an unknown rpc method answers a json-rpc error", %{ports: ports} do
    assert {:error, %{"code" => -32601}} = raw_rpc(ports.a, @secret, "Nope", %{})
  end

  test "a card whose workspace differs from the peer's registration refuses to send", %{
    ports: ports
  } do
    {:ok, _} =
      Harness.Mesh.Peer
      |> Ash.Changeset.for_create(:register, %{
        name: @b.name,
        card_url: card_url(ports.b),
        workspace: "other-workspace"
      })
      |> Ash.create(authorize?: false)

    assert {:error, "workspace mismatch" <> _} =
             Mesh.send(@b.name, "s", "b", name: @a.name, secret: @secret)
  end

  test "the drive cli adds, lists, sends and reads over the same verbs", %{ports: ports} do
    assert {0, json} =
             Harness.Drive.CLI.run(["peers", "add", @b.name, "--card", card_url(ports.b)])

    assert json =~ @b.name

    assert {0, json} = Harness.Drive.CLI.run(["peers", "ls"])
    assert json =~ "harness-b"

    assert {0, _} =
             Harness.Drive.CLI.run([
               "send",
               @b.name,
               "--subject",
               "hello",
               "--body",
               "from the cli"
             ])

    assert {0, json} = Harness.Drive.CLI.run(["inbox"])
    assert json =~ "hello"

    # inbox/1 answers the list itself (Ash.read!), not {:ok, list}.
    rows = Mesh.inbox(true)
    row = Enum.find(rows, &(&1.body == "from the cli"))
    assert row
    assert {0, json} = Harness.Drive.CLI.run(["read", row.id])
    assert json =~ "from the cli"
    assert {0, _} = Harness.Drive.CLI.run(["mem", "set", "key/x", "some", "value"])
    assert {0, json} = Harness.Drive.CLI.run(["mem", "get", "key/x"])
    assert json =~ "some value"
    assert {1, _} = Harness.Drive.CLI.run(["send", @b.name, "--subject", "s"])
    assert {1, _} = Harness.Drive.CLI.run(["read", "not-a-uuid"])
  end

  # -- helpers ---------------------------------------------------------------

  defp card_url(port), do: "http://127.0.0.1:#{port}/.well-known/agent-card.json"
  defp rpc_url(port), do: "http://127.0.0.1:#{port}/rpc"

  defp peers do
    Harness.Mesh.Peer |> Ash.read!(authorize?: false)
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  # A raw JSON-RPC call for the error-path test, bypassing the client's method set.
  defp raw_rpc(port, secret, method, params) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => "raw-1",
        "method" => method,
        "params" => params
      })

    headers = [
      {"content-type", "application/json"},
      {"authorization", "Bearer " <> secret}
    ]

    req = Finch.build("POST", rpc_url(port), headers, body)

    {:ok, %Finch.Response{body: body}} = Finch.request(req, Harness.Finch, receive_timeout: 5_000)
    decoded = Jason.decode!(body)
    {:error, decoded["error"]}
  end
end
