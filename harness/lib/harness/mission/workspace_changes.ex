# Change modules for the Workspace resource.
#
# A bare `changes do ctx -> ... end` lambda is not valid in an Ash action
# (the section expects change entities, and the lambda would be dead code —
# and on Elixir 1.20 a lambda do-block also trips a spark FunctionClauseError).
# The git worktree work lives here, run at changeset time so a failed
# worktree creation fails the action before anything is written.

defmodule Harness.Mission.Workspace.Changes.Worktree do
  @moduledoc """
  Creates the git worktree (and vendor symlinks) when a workspace is created.

  The caller passes the intended worktree path (e.g. `worktrees/<key>-<n>`).
  `Harness.Mission.WorkspaceOps.create_worktree/3` may rename on collision;
  the final path is written back to the record.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _options, _context) do
    path = Ash.Changeset.get_attribute(changeset, :path)
    base = Ash.Changeset.get_attribute(changeset, :base) || "main"

    if is_nil(path) do
      Ash.Changeset.add_error(changeset,
        field: :path,
        message: "workspace create requires :path (worktree path)"
      )
    else
      # The workspace path is `<main checkout>/worktrees/<key>-<n>`: the
      # project root is TWO dirnames up (not one — the `worktrees` dir is
      # the parent; passing it would make vendor symlinks dangle at
      # `<root>/worktrees/vendor/*` and mix would see missing dependencies).
      # Acceptance worktrees may live outside the checkout (e.g. /tmp);
      # the creator then says where the real root is via HARNESS_PROJECT_ROOT.
      project_root =
        System.get_env("HARNESS_PROJECT_ROOT") || Path.dirname(Path.dirname(path))

      case Harness.Mission.WorkspaceOps.create_worktree(project_root, path, base) do
        {:ok, worktree, _out} ->
          _ = Harness.Execution.WorkspaceGit.remember(worktree)

          git_attrs =
            case Harness.Execution.WorkspaceGit.record_attributes(worktree) do
              {:ok, attrs} -> attrs
              _ -> %{}
            end

          changeset
          |> Ash.Changeset.change_attributes(
            Map.merge(
              %{path: worktree, status: :ready, ready_at: DateTime.utc_now()},
              git_attrs
            )
          )

        {:error, reason} ->
          Ash.Changeset.add_error(changeset,
            field: :workspace,
            message: "worktree creation failed: #{inspect(reason)}"
          )
      end
    end
  end
end

defmodule Harness.Mission.Workspace.Changes.RecordGit do
  @moduledoc """
  Records the worktree's absolute git dir and common git dir when a workspace
  is provisioned, before any agent can write to the worktree. A linked
  worktree's `.git` file and `commondir` are later checked against this record.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _options, _context) do
    if changeset.action && changeset.action.name == :provision do
      path = Ash.Changeset.get_attribute(changeset, :path)

      case path && Harness.Execution.WorkspaceGit.record_attributes(path) do
        {:ok, attrs} ->
          _ = Harness.Execution.WorkspaceGit.remember(path)
          Ash.Changeset.change_attributes(changeset, attrs)

        _ ->
          changeset
      end
    else
      changeset
    end
  end

  @impl true
  def atomic(changeset, options, context) do
    {:ok, change(changeset, options, context)}
  end
end

defmodule Harness.Mission.Workspace.Changes.TearDown do
  @moduledoc """
  Stops the daemon, removes the worktree, and drops the mission database.

  Best-effort: teardown failures are logged, never fatal — the record moves
  to `torn_down` regardless so the mission can be retried by an operator.
  """
  require Logger

  use Ash.Resource.Change

  @impl true
  def change(changeset, _options, _context) do
    path = Ash.Changeset.get_attribute(changeset, :path)
    store_name = Ash.Changeset.get_attribute(changeset, :store_name)

    if path do
      result =
        try do
          Harness.Mission.WorkspaceOps.teardown(path, Path.dirname(path), store_name)
        rescue
          e -> {:error, Exception.message(e)}
        end

      case result do
        :ok ->
          :ok

        {_out, 0} ->
          :ok

        {_out, code} ->
          Logger.warning("workspace teardown for #{path} exited #{code}")
      end
    end

    Ash.Changeset.change_attributes(changeset,
      status: :torn_down,
      torn_down_at: DateTime.utc_now()
    )
  end
end
