defmodule Harness.Repo.Migrations.P3WorkspaceAndDaemonRegistry do
  @moduledoc """
  P3: the workspace worktree fields and the daemon registry table.
  Hand-written (same style as the initial migration) so it is deterministic
  regardless of snapshot timing; the resources are
  Harness.Mission.Workspace (extended) and Harness.Mission.DaemonRegistry.
  """
  use Ecto.Migration

  def up do
    alter table(:workspaces, prefix: "public") do
      add_if_not_exists(:base, :text)
      add_if_not_exists(:db_name, :text)
      add_if_not_exists(:status, :text, null: false, default: "creating")
    end

    create table(:daemon_registries, primary_key: false, prefix: "public") do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)

      add(:worktree_path, :text, null: false)

      add(:port, :integer)
      add(:pid, :text)
      add(:status, :text, null: false, default: "starting")
      add(:started_at, :utc_datetime)
      add(:last_seen, :utc_datetime)
    end

    create(
      unique_index(:daemon_registries, [:worktree_path],
        name: "daemon_registries_worktree_path_idx",
        prefix: "public"
      )
    )
  end

  def down do
    drop(
      unique_index(:daemon_registries, [:worktree_path],
        name: "daemon_registries_worktree_path_idx",
        prefix: "public"
      )
    )

    drop(table(:daemon_registries, prefix: "public"))

    alter table(:workspaces, prefix: "public") do
      remove(:base)
      remove(:db_name)
      remove(:status)
    end
  end
end
