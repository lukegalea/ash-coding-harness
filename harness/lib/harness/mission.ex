defmodule Harness.Mission do
  @moduledoc """
  Missions: the durable unit of work. P2 keeps the two resources minimal
  (the contract fields); P6 adds the policy and the attempt machinery.
  """
  defmodule Mission do
    @moduledoc """
    A declared mission: what to build, where, and the plan embedded in it
    (P2.4: spec, policy and plan embedded map plus state).
    """
    use Ash.Resource,
      domain: Harness.Domain,
      data_layer: AshPostgres.DataLayer,
      authorizers: [Ash.Policy.Authorizer]

    postgres do
      table("missions")
      repo(Harness.Repo)
    end

    attributes do
      uuid_primary_key(:id)

      attribute :key, :string do
        public?(true)
        writable?(true)
        allow_nil?(false)
        constraints(max_length: 255)
      end

      attribute :spec, Harness.Type.HarnessTerm do
        public?(true)
        writable?(true)
        allow_nil?(false)
      end

      # `:map`, not `:term`: ash_sql stores `:term` as a binary blob and
      # rejects a map default on it (the 2026-11-14 migration crash:
      # "unknown default %{} for type :binary"). `:map` lands in jsonb with
      # the same %{} default the other contract fields (spec-adjacent) use.
      attribute :plan, :map do
        public?(true)
        writable?(true)
        default(%{})
      end

      attribute :state, :string do
        public?(true)
        writable?(true)
        default("draft")
        constraints(max_length: 64)
      end

      attribute :created_at, :utc_datetime do
        public?(true)
        writable?(false)
        default(&DateTime.utc_now/0)
      end
    end

    identities do
      identity(:unique_key, [:key])
    end

    actions do
      defaults([:read])

      create :declare do
        description("Declare a mission.")
        # Explicit accept: Ash >= 3.0 accepts no attributes by default.
        accept([:key, :spec, :plan, :state])
      end

      update :advance do
        description("Move a mission to a new state.")
        # Params, not arguments: Ash 3.37 arguments have no attribute
        # mapping (no `attribute` clause exists on the argument DSL), so an
        # `argument :state` here would be cast and then silently discarded.
        accept([:state])
      end
    end

    policies do
      policy do
        description("owners manage missions")
        authorize_if(actor_attribute_equals(:roles, ["owner"]))
      end
    end
  end

  defmodule Workspace do
    @moduledoc """
    A workspace of a mission: its checkout (P3: a git worktree of the
    project, one dedicated branch each) and its lease.

    `path` is the worktree path; `base` is the ref the worktree was cut
    from; `db_name` is the per-workspace database (created for `mix test`);
    `status` tracks the lifecycle: creating -> ready -> torn_down. The
    daemon for this worktree is tracked separately in
    `Harness.Mission.DaemonRegistry` (port, pid, liveness).
    """
    use Ash.Resource,
      domain: Harness.Domain,
      data_layer: AshPostgres.DataLayer,
      authorizers: [Ash.Policy.Authorizer],
      extensions: [AshAgent.Effects]

    postgres do
      table("workspaces")
      repo(Harness.Repo)
    end

    attributes do
      uuid_primary_key(:id)

      attribute :path, :string do
        public?(true)
        writable?(true)
        allow_nil?(false)
        constraints(max_length: 1024)
      end

      attribute :mission_id, :uuid do
        public?(true)
        writable?(true)
        allow_nil?(true)
      end

      attribute :lease, :string do
        public?(true)
        writable?(true)
        allow_nil?(true)
        constraints(max_length: 64)
      end

      attribute :base, :string do
        public?(true)
        writable?(true)
        allow_nil?(true)
        constraints(max_length: 255)
      end

      attribute :db_name, :string do
        public?(true)
        writable?(true)
        allow_nil?(true)
        constraints(max_length: 255)
      end

      attribute :status, :string do
        public?(true)
        writable?(true)
        allow_nil?(false)
        default("creating")
      end

      attribute :created_at, :utc_datetime do
        public?(true)
        writable?(false)
        default(&DateTime.utc_now/0)
      end
    end

    actions do
      defaults([:read])

      create :provision do
        description("Record a provisioned workspace.")
        # Explicit accept: Ash >= 3.0 accepts no attributes by default.
        accept([:path, :mission_id, :lease])
      end

      # The filesystem reads (read_file/list_files) and the test run live
      # in Harness.Mission.WorkspaceOps, called directly by the acceptance
      # scripts and the tool layer: Ash read actions return records, and a
      # payload-carrying "content" attribute would need a database column
      # for no purpose. The worktree itself is the data.
      create :create do
        description("Create the git worktree (and vendor symlinks) for a mission.")

        accept([:path, :mission_id, :lease, :base, :db_name, :status])

        # The git worktree + vendor symlink work happens in this change.
        # The caller passes the intended worktree path (e.g.
        # worktrees/<key>-<n>); ops creates it and the final path is
        # written back (see Workspace.Changes.Worktree).
        change({Harness.Mission.Workspace.Changes.Worktree, []})
      end

      update :tear_down do
        description("Stop the daemon, remove the worktree, drop the database.")

        accept([:status])

        # git/psql teardown runs outside any database transaction.
        require_atomic?(false)

        change({Harness.Mission.Workspace.Changes.TearDown, []})
      end
    end

    relationships do
      belongs_to :mission, Harness.Mission.Mission do
        define_attribute?(false)
      end
    end

    effects do
      action(:provision, kind: :edit, read_only?: false, open_world?: false)
      action(:create, kind: :edit, read_only?: false, open_world?: true)
      action(:tear_down, kind: :delete, read_only?: false, open_world?: true, destructive?: true)
    end

    policies do
      policy do
        description("owners manage workspaces")
        authorize_if(actor_attribute_equals(:roles, ["owner"]))
      end
    end
  end
end
