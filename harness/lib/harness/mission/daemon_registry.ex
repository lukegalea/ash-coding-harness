defmodule Harness.Mission.DaemonRegistry do
  @moduledoc """
  The durable half of the daemon pool: one row per workspace worktree
  recording which registry port (4100-4119) its `ash_agent.serve` daemon
  listens on, its pid, and its liveness state.

  The in-memory half is `Harness.Daemons.Pool` (the daemon task ref, the
  monitors, the sweep loop); this table is what survives a harness restart
  and what the tool layer queries for `port_for/1`-style lookups.
  """
  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAgent.Effects]

  postgres do
    table("daemon_registries")
    repo(Harness.Repo)
  end

  attributes do
    uuid_primary_key(:id)

    attribute :worktree_path, :string do
      public?(true)
      writable?(true)
      allow_nil?(false)
      constraints(max_length: 1024)
    end

    attribute :port, :integer do
      public?(true)
      writable?(true)
      allow_nil?(true)
    end

    attribute :pid, :string do
      public?(true)
      writable?(true)
      allow_nil?(true)

      # The pool's daemon pid, inspect-ed (informational).
      # Informational within one harness lifetime; nil once the port reaps.
      constraints(max_length: 64)
    end

    attribute :status, :string do
      public?(true)
      writable?(true)
      allow_nil?(false)
      default("starting")
    end

    attribute :started_at, :utc_datetime do
      public?(true)
      writable?(true)
      allow_nil?(true)
    end

    attribute :last_seen, :utc_datetime do
      public?(true)
      writable?(true)
      allow_nil?(true)
    end
  end

  identities do
    identity(:unique_worktree, [:worktree_path])
  end

  actions do
    defaults([:read])

    create :register do
      description("Record a daemon registration for a worktree.")

      accept([:worktree_path, :port, :pid, :status, :started_at, :last_seen])
    end

    update :replace do
      description("Replace the registration of an existing daemon for a worktree.")

      accept([:port, :pid, :status, :started_at, :last_seen])
    end
  end

  effects do
    action(:register, kind: :edit, read_only?: false, open_world?: false)
    action(:replace, kind: :edit, read_only?: false, open_world?: false)
  end

  policies do
    policy do
      description("owners manage daemon registrations")
      authorize_if(actor_attribute_equals(:roles, ["owner"]))
    end
  end
end
