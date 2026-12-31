defmodule Harness.Mission do
  @moduledoc """
  The checkouts missions work in. The mission itself, the goal a person
  approves, is `Harness.Execution.Mission`.
  """
  defmodule Workspace do
    @moduledoc """
    A workspace: a checkout (P3: a git worktree of the
    project, one dedicated branch each) and its lease.

    The row is the `AshAgent.Workspace` fragment (path, base, branch, lease, the scratch store's
    name, status, `creating -> ready -> torn_down`), plus a `key`. `create` makes the worktree and
    marks the row ready; `remove` takes the worktree, daemon and database away and marks it torn
    down. `provision` and `tear_down` are the fragment's: they record what happened and make
    nothing. The daemon for this worktree is tracked separately in
    `Harness.Mission.DaemonRegistry` (port, pid, liveness).
    """
    use Ash.Resource,
      domain: Harness.Domain,
      data_layer: AshPostgres.DataLayer,
      authorizers: [Ash.Policy.Authorizer],
      notifiers: [Harness.Events.Notifier],
      extensions: [AshAgent.Effects],
      fragments: [AshAgent.Workspace]

    postgres do
      table("workspaces")
      repo(Harness.Repo)
    end

    # What the fragment does not hold: a key that groups the workspaces one script run set up,
    # so later steps find them.
    attributes do
      attribute :key, :string do
        public?(true)
        writable?(true)
        allow_nil?(true)
        constraints(max_length: 255)
      end

      attribute :warm_exclude, {:array, :string} do
        public?(true)
        writable?(true)
        allow_nil?(false)
        default([])
      end

      attribute :git_dir, :string do
        public?(true)
        allow_nil?(true)
        constraints(max_length: 1024)
      end

      attribute :common_git_dir, :string do
        public?(true)
        allow_nil?(true)
        constraints(max_length: 1024)
      end
    end

    changes do
      change({Harness.Mission.Workspace.Changes.RecordGit, []})
    end

    actions do
      # The filesystem reads (read_file/list_files) and the test run live
      # in Harness.Mission.WorkspaceOps, called directly by the acceptance
      # scripts and the tool layer: Ash read actions return records, and a
      # payload-carrying "content" attribute would need a database column
      # for no purpose. The worktree itself is the data.
      create :create do
        description("Create the git worktree and its vendor symlinks.")

        accept([:path, :key, :lease, :base, :branch, :store_name, :mission_id, :run_id, :status])

        # The git worktree + vendor symlink work happens in this change.
        # The caller passes the intended worktree path (e.g.
        # worktrees/<key>-<n>); ops creates it and the final path is
        # written back (see Workspace.Changes.Worktree).
        change({Harness.Mission.Workspace.Changes.Worktree, []})
      end

      update :record_warm_exclude do
        description("Record the worktree exclude lines that warming wrote.")

        accept([:warm_exclude])
      end

      update :remove do
        description("Stop the daemon, remove the worktree, drop the database.")

        accept([])

        # git/psql teardown runs outside any database transaction.
        require_atomic?(false)

        change({Harness.Mission.Workspace.Changes.TearDown, []})
      end
    end

    effects do
      action(:provision, kind: :edit, read_only?: false, open_world?: false)
      action(:record_warm_exclude, kind: :edit, read_only?: false, open_world?: false)
      action(:create, kind: :edit, read_only?: false, open_world?: true)
      action(:remove, kind: :delete, read_only?: false, open_world?: true, destructive?: true)
      action(:tear_down, kind: :delete, read_only?: false, open_world?: false, destructive?: true)
    end

    policies do
      policy do
        description("owners manage workspaces")
        authorize_if(actor_attribute_equals(:roles, ["owner"]))
      end
    end
  end
end
