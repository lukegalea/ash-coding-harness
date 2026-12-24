defmodule Harness.Mesh.Message do
  @moduledoc """
  One message to or from a peer, in table `mesh_messages`.

  `direction: :in` rows are what arrived over the RPC surface; `:out` rows are
  what this harness sent. `thread_id` carries the A2A context id so a reply
  lands on its thread; `message_id` is the sender's id, unique for inbound so a
  redelivered SendMessage does not duplicate a row. The inbox is the unread
  inbound list; `read` stamps `read_at`, which is how a run (or a person)
  answers without re-reading old messages.
  """
  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("mesh_messages")
    repo(Harness.Repo)

    custom_indexes do
      index([:direction, :inserted_at])
      index([:message_id], unique: true)
    end
  end

  attributes do
    uuid_primary_key(:id)

    attribute(:direction, :atom,
      constraints: [one_of: [:in, :out]],
      allow_nil?: false,
      public?: true
    )

    attribute(:peer, :string, allow_nil?: false, public?: true)
    attribute(:subject, :string, public?: true)
    attribute(:body, :string, allow_nil?: false, public?: true)
    attribute(:thread_id, :string, public?: true)
    attribute(:message_id, :string, public?: true)
    attribute(:read_at, :utc_datetime_usec, public?: true)

    create_timestamp(:inserted_at)
    update_timestamp(:updated_at)
  end

  identities do
    identity(:unique_message_id, [:message_id])
  end

  actions do
    create :receive do
      description("Store an inbound message")
      accept([:peer, :subject, :body, :thread_id, :message_id])
      change(set_attribute(:direction, :in))
    end

    create :record_out do
      description("Record a message this harness sent")
      accept([:peer, :subject, :body, :thread_id])
      change(set_attribute(:direction, :out))
    end

    update :read do
      description("Stamp the inbound message as read")
      change(set_attribute(:read_at, DateTime.utc_now()))
    end

    read :inbox do
      description("Inbound messages, newest first, unread only by default")

      argument(:unread, :boolean, default: true)

      filter(expr(direction == :in and (not (^arg(:unread)) or is_nil(read_at))))
    end

    read :outbox do
      description("Outbound messages, newest first")
      filter(expr(direction == :out))
    end

    read :default do
      primary?(true)
    end
  end
end
