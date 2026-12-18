defmodule Harness.Mission do
  @moduledoc """
  The checkouts missions work in. The mission itself, the goal a person
  approves, is `Harness.Execution.Mission`.
  """
  defmodule Workspace do
    @moduledoc """
    A workspace: a checkout (P3: a git worktree of the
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

      # Groups the workspaces one script run set up, so later steps find them.
      attribute :key, :string do
        public?(true)
        writable?(true)
        allow_nil?(true)
        constraints(max_length: 255)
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
        accept([:path, :key, :lease])
      end

      # The filesystem reads (read_file/list_files) and the test run live
      # in Harness.Mission.WorkspaceOps, called directly by the acceptance
      # scripts and the tool layer: Ash read actions return records, and a
      # payload-carrying "content" attribute would need a database column
      # for no purpose. The worktree itself is the data.
      create :create do
        description("Create the git worktree and its vendor symlinks.")

        accept([:path, :key, :lease, :base, :db_name, :status])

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
