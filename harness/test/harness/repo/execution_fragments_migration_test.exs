defmodule Harness.Repo.ExecutionFragmentsMigrationTest do
  @moduledoc """
  The data move of `20261221055451_h1_execution_fragments`: a scratch database is migrated to the
  version before it, filled with rows in the old shapes, migrated across it, and read back.

  The journal rows the bench and replay readers use must survive it: numbered, with their text.
  """
  use ExUnit.Case, async: false

  @before 20_261_218_212_748
  @version 20_261_221_055_451
  @run "11111111-1111-4111-8111-111111111111"

  # Each test migrates a scratch database from the start; the migration modules are compiled again
  # each time.
  setup_all do
    previous = Code.compiler_options()[:ignore_module_conflict]
    Code.compiler_options(ignore_module_conflict: true)
    on_exit(fn -> Code.compiler_options(ignore_module_conflict: previous || false) end)
  end

  setup do
    name = "harness_mig_#{System.unique_integer([:positive])}_#{:os.system_time(:second)}"
    base = Harness.Repo.config()
    admin = Keyword.merge(base, database: "postgres", pool_size: 1, name: nil, url: nil)

    {:ok, conn} = Postgrex.start_link(admin)
    Postgrex.query!(conn, ~s[CREATE DATABASE "#{name}"], [])
    GenServer.stop(conn)

    # The processes linked to the test die with it; the scratch database is dropped from a new
    # connection once they have.
    on_exit(fn ->
      {:ok, conn} = Postgrex.start_link(admin)
      Postgrex.query!(conn, ~s[DROP DATABASE IF EXISTS "#{name}" WITH (FORCE)], [])
      GenServer.stop(conn)
    end)

    {:ok, repo} =
      Harness.Repo.start_link(
        Keyword.merge(base, database: name, name: nil, pool_size: 2, url: nil)
      )

    Harness.Repo.put_dynamic_repo(repo)

    migrate(@before)
    %{repo: repo}
  end

  defp migrate(to) do
    path = Application.app_dir(:harness, "priv/repo/migrations")

    Ecto.Migrator.run(Harness.Repo, path, :up,
      to: to,
      dynamic_repo: Harness.Repo.get_dynamic_repo(),
      log: false
    )
  end

  defp q(sql, params \\ []), do: Harness.Repo.query!(sql, params).rows

  defp uuid(text), do: Ecto.UUID.dump!(text)

  test "journal rows are numbered per run in recorded order, with a status and a JSON object for args" do
    run = uuid(@run)

    for {tool, args, exit, at} <- [
          {"read", ~s({"path":"a.ex"}), 0, "2026-12-01 10:00:00"},
          {"edit", ~s({"path":"a.ex","new_text":"x"}), 1, "2026-12-01 10:00:01"},
          {"shell", "not json at all", nil, "2026-12-01 10:00:02"},
          {"glob", ~s({"pattern":"\\u0000"}), 0, "2026-12-01 10:00:03"}
        ] do
      q(
        "INSERT INTO tool_calls (id, run_id, tool, args, result, exit_code, recorded_at) " <>
          "VALUES (gen_random_uuid(), $1, $2, $3, 'r', $4, $5)",
        [run, tool, args, exit, NaiveDateTime.from_iso8601!(at)]
      )
    end

    q(
      "INSERT INTO tool_calls (id, tool, args, result, recorded_at) " <>
        "VALUES (gen_random_uuid(), 'orphan', '{}', 'r', now())"
    )

    migrate(@version)

    assert [
             [1, "read", %{"path" => "a.ex"}, "ok"],
             [2, "edit", %{"path" => "a.ex", "new_text" => "x"}, "error"],
             [3, "shell", %{"raw" => "not json at all"}, "ok"],
             [4, "glob", %{"raw" => ~s({"pattern":"\\u0000"})}, "ok"]
           ] =
             q(
               "SELECT seq, tool, args, status FROM tool_calls WHERE run_id = $1 ORDER BY seq",
               [run]
             )

    assert [[0]] = q("SELECT count(*) FROM tool_calls WHERE run_id IS NULL")
    assert [["orphan"]] = q("SELECT tool FROM tool_calls_unattributed")
  end

  test "workspaces keep their rows; the renamed columns carry their values" do
    q(
      "INSERT INTO workspaces (id, path, status, db_name, key) VALUES (gen_random_uuid(), '/w/a', 'ready', 'scratch_a', 'k')"
    )

    migrate(@version)

    assert [["/w/a", "ready", "scratch_a", "k", nil, nil]] =
             q("SELECT path, status, store_name, key, ready_at, torn_down_at FROM workspaces")

    assert [[%NaiveDateTime{}]] = q("SELECT inserted_at FROM workspaces")
  end

  test "checkpoint memory records become numbered checkpoint rows; the records stay" do
    claim = fn n ->
      """
      checkpoint(run #{@run} key=k#{n})
      goal: fix the thing
      acceptance: unknown
      changes: lib/a.ex; lib/b.ex
      tests_run: mix test (exit 0)
      failed_hypotheses: none
      open_uncertainties: none
      next_action: none (run completed)
      """
    end

    for n <- 1..2 do
      q(
        "INSERT INTO memory_records (id, scope, record_type, claim, source_run_id, verification_status) " <>
          "VALUES (gen_random_uuid(), 'project', 'checkpoint', $1, $2, 'proposed')",
        [claim.(n), uuid(@run)]
      )
    end

    migrate(@version)

    assert [
             [
               1,
               "completion",
               "fix the thing",
               [],
               [%{"path" => "lib/a.ex"}, %{"path" => "lib/b.ex"}],
               [%{"command" => "mix test (exit 0)"}],
               [],
               [],
               "none (run completed)"
             ],
             [2 | _]
           ] =
             q(
               "SELECT seq, kind, goal, acceptance, changes, tests_run, failed_hypotheses, open_uncertainties, next_action " <>
                 "FROM checkpoints WHERE run_id = $1 ORDER BY seq",
               [uuid(@run)]
             )

    assert [[2]] = q("SELECT count(*) FROM memory_records WHERE record_type = 'checkpoint'")
  end

  test "down puts the journal back as it was, orphans included" do
    run = uuid(@run)

    q(
      "INSERT INTO tool_calls (id, run_id, tool, args, result, recorded_at) VALUES (gen_random_uuid(), $1, 'read', '{\"path\":\"a\"}', 'r', now())",
      [run]
    )

    q(
      "INSERT INTO tool_calls (id, tool, args, result, recorded_at) VALUES (gen_random_uuid(), 'orphan', '{}', 'r', now())"
    )

    migrate(@version)

    path = Application.app_dir(:harness, "priv/repo/migrations")

    Ecto.Migrator.run(Harness.Repo, path, :down,
      to: @version,
      dynamic_repo: Harness.Repo.get_dynamic_repo(),
      log: false
    )

    assert [["read", ~s({"path": "a"})], ["orphan", "{}"]] =
             q("SELECT tool, args FROM tool_calls ORDER BY tool DESC")
  end
end
