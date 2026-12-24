defmodule Harness.Mesh do
  @moduledoc """
  The mesh: peers, messages and shared memory, natively.

  The three-lane programme ran for weeks over pasted bootstrap prompts and a
  plugin's flaky discovery; this is the product's own version of exactly that
  — static peer entries, an agent card, A2A v1.0 JSON-RPC, an inbox that
  survives restarts, and shared memory. `hello/1` is the hello round (one
  line to every registered peer, wait for the reply); `send/4` and the inbox
  are what a run uses; the RPC surface (`Harness.Mesh.Surface`) is what a
  peer calls. No auto-discovery, on purpose: a card URL is how we actually
  run.
  """

  require Ash.Query

  alias Harness.Mesh.{Client, Peer, Surface}

  @hello_template "«name» online, lane «lane»"

  @doc """
  The hello round: say `«name» online, lane «lane»` to every registered peer
  and wait for each reply. Answers one row per peer: the peer's name, the
  outcome (`{:ok, result}` or `{:error, reason}`), and `last_seen` is touched
  only on a delivered send plus a card check. A reply also confirms the peer's
  workspace against ours when the card names one.
  """
  def hello(opts \\ []) do
    name = Keyword.get(opts, :name, Surface.agent_name())
    lane = Keyword.get(opts, :lane, System.get_env("HARNESS_AGENT_LANE"))
    secret = Keyword.get(opts, :secret, Surface.mesh_secret())

    peers = Peer |> Ash.read!(authorize?: false)

    for peer <- peers do
      outcome =
        with {:ok, card} <- Client.card(peer.card_url),
             {:ok, rpc_url} <- rpc_url_from_card(card, peer),
             {:ok, result} <-
               Client.send_message(rpc_url, secret, hello_line(name, lane),
                 subject: "hello",
                 from: name
               ) do
          {:ok, result}
        else
          e -> e
        end

      _ = if match?({:ok, _}, outcome), do: touch(peer)

      {peer.name, outcome}
    end
  end

  @doc "Send one message to a named peer; records the outbound row either way."
  def send(peer_name, subject, body, opts \\ []) do
    secret = Keyword.get(opts, :secret, Surface.mesh_secret())
    name = Keyword.get(opts, :name, Surface.agent_name())

    with {:ok, [peer]} <- peer_by_name(peer_name),
         {:ok, card} <- Client.card(peer.card_url),
         {:ok, rpc_url} <- rpc_url_from_card(card, peer),
         {:ok, result} <-
           Client.send_message(rpc_url, secret, body,
             subject: subject,
             thread_id: Keyword.get(opts, :thread_id),
             from: name
           ) do
      {:ok, _} = touch(peer)
      record_out(peer_name, subject, body, Keyword.get(opts, :thread_id))
      {:ok, result}
    else
      {:error, e} ->
        record_out(peer_name, subject, body, Keyword.get(opts, :thread_id))
        {:error, e}

      e ->
        e
    end
  end

  @doc "The inbox: unread inbound messages by default."
  def inbox(unread \\ true) do
    Harness.Mesh.Message
    |> Ash.Query.for_read(:inbox, %{unread: unread})
    |> Ash.read!(authorize?: false)
  end

  @doc "Read one inbound message; marks it read and answers its body."
  def read_message(id) do
    case Harness.Mesh.Message |> Ash.Query.filter(id == ^id) |> Ash.read_one(authorize?: false) do
      {:ok, row} ->
        {:ok, row} = Ash.update(row, %{}, action: :read, authorize?: false)
        {:ok, row}

      e ->
        e
    end
  end

  @doc "Shared memory, local half: set a key as this agent."
  def mem_set(key, value, author \\ nil) do
    author = author(author)

    {:ok, _} =
      Harness.Mesh.Memory
      |> Ash.Changeset.for_create(:put, %{key: key, value: value, author: author})
      |> Ash.create(authorize?: false)

    :ok
  end

  @doc "Shared memory, local half: read a key (nil when absent)."
  def mem_get(key) do
    case Harness.Mesh.Memory
         |> Ash.Query.filter(key == ^key)
         |> Ash.read_one(authorize?: false) do
      {:ok, row} -> {:ok, if(row, do: row.value)}
      e -> e
    end
  end

  defp hello_line(name, lane) do
    @hello_template
    |> String.replace("«name»", name || "harness")
    |> String.replace("«lane»", lane || "none")
  end

  defp peer_by_name(name) do
    case Peer |> Ash.Query.filter(name == ^name) |> Ash.read(authorize?: false) do
      {:ok, []} -> {:error, "no such peer #{name}"}
      {:ok, [peer]} -> {:ok, [peer]}
      {:ok, _} -> {:error, "duplicate peer #{name}"}
      e -> e
    end
  end

  defp rpc_url_from_card(%{"url" => url} = card, peer) do
    workspace = card["workspace"] || peer.workspace

    if peer.workspace && workspace != peer.workspace do
      {:error, "workspace mismatch: card says #{inspect(workspace)}"}
    else
      {:ok, url}
    end
  end

  defp rpc_url_from_card(card, _peer), do: {:error, "card without an rpc url: #{inspect(card)}"}

  defp touch(peer), do: Ash.update(peer, %{}, action: :touch, authorize?: false)

  defp record_out(peer, subject, body, thread_id) do
    {:ok, _} =
      Harness.Mesh.Message
      |> Ash.Changeset.for_create(:record_out, %{
        peer: peer,
        subject: subject,
        body: body,
        thread_id: thread_id
      })
      |> Ash.create(authorize?: false)

    :ok
  end

  defp author(nil), do: Surface.agent_name()
  defp author(a), do: a
end
