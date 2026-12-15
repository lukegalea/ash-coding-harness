defmodule Harness.Execution.DeadlineReaperTest do
  @moduledoc """
  The deadline reaper: a run parked on `waiting` past its
  deadline is failed with the timeout class; a parked run inside its
  deadline is untouched, and so are `running` and `queued` runs past
  their deadline (the vendor's claim/recover loop owns those).

  Run fixtures are plain SQL rows (the pattern the tool-call tests use),
  cleaned up in on_exit.

  Raises (not skips — Elixir 1.20 has no runtime skip) when the test
  database is not migrated.
  """
  use ExUnit.Case, async: false

  alias Harness.Execution
  alias Harness.Repo

  setup_all do
    unless table?("runs") do
      raise "harness test database is not migrated (runs missing): run `mix ecto.migrate` first"
    end

    :ok
  end

  # -- fixture helpers ------------------------------------------------------

  # Postgrex's uuid extension takes a 16-byte binary parameter.
  defp u(nil), do: nil

  defp u(bin), do: Ecto.UUID.dump!(bin)

  defp table?(name) do
    case Ecto.Adapters.SQL.query(Harness.Repo, "SELECT to_regclass('#{name}')") do
      {:ok, %{rows: [[nil]]}} -> false
      {:ok, _} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  # A per-version key (not the shared "coder-test" fixture key the
  # tool_call/memory tests use): a gate run found the shared
  # key racing across files (23505 on agent_versions) even though every
  # file is async: false. A unique key makes the collision impossible
  # under any schedule.
  defp insert_version(version_id) do
    Ecto.Adapters.SQL.query!(
      Repo,
      "INSERT INTO agent_versions (id, key, version, instructions, model_profile, limits, content_hash, status) VALUES ($1,$2,$3,$4,$5,$6,$7,$8)",
      [
        u(version_id),
        "reaper-#{version_id}",
        1,
        "you are a coding agent",
        "local",
        %{},
        "test-hash",
        "published"
      ]
    )
  end

  defp insert_run(version_id, run_id, status, deadline_sql, blocked_on \\ nil) do
    principal = %{"type" => "person", "id" => "owner"}

    Ecto.Adapters.SQL.query!(
      Repo,
      "INSERT INTO runs (id, run_key, agent_key, agent_version_id, input, executing_principal, status, subject_type, subject_id, deadline_at, blocked_on) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11)",
      [
        u(run_id),
        "run-#{run_id}-#{status}",
        "reaper-#{version_id}",
        u(version_id),
        "deadline reaper fixture",
        principal,
        status,
        "Harness.Mission.Workspace",
        Ecto.UUID.generate(),
        deadline_sql,
        blocked_on
      ]
    )
  end

  defp cleanup(version_id, run_id) do
    on_exit(fn ->
      for {q, params} <- [
            {"DELETE FROM runs WHERE id = $1", [u(run_id)]},
            {"DELETE FROM agent_versions WHERE id = $1", [u(version_id)]}
          ] do
        Ecto.Adapters.SQL.query!(Harness.Repo, q, params)
      end

      :ok
    end)
  end

  defp row(run_id) do
    Ecto.Adapters.SQL.query!(
      Repo,
      "SELECT status, error_code, failure_class FROM runs WHERE id = $1",
      [u(run_id)]
    )
    |> Map.fetch!(:rows)
    |> hd()
  end

  # The `runs.deadline_at` column is `timestamp without time zone`; the
  # harness's Postgrex type module expects a DateTime/NaiveDateTime struct
  # (raw ISO strings are rejected), UTC wall-clock by the vendor's own
  # convention (the `:recover` trigger compares it against `now()` the
  # same way).
  defp past_deadline, do: DateTime.utc_now() |> DateTime.add(-3_600)
  defp future_deadline, do: DateTime.utc_now() |> DateTime.add(3_600)

  # -- tests ----------------------------------------------------------------

  test "a parked run past its deadline is failed with the timeout class" do
    version_id = Ecto.UUID.generate()
    run_id = Ecto.UUID.generate()

    cleanup(version_id, run_id)
    insert_version(version_id)
    insert_run(version_id, run_id, "waiting", past_deadline())

    assert [^run_id] = Execution.DeadlineReaper.reap()

    ["failed", "deadline_exceeded", "timeout"] = row(run_id)
  end

  test "a run parked on a person's review past its deadline is untouched: the vendor's decide owns it" do
    version_id = Ecto.UUID.generate()
    run_id = Ecto.UUID.generate()

    cleanup(version_id, run_id)
    insert_version(version_id)
    insert_run(version_id, run_id, "waiting", past_deadline(), "review")

    assert [] = Execution.DeadlineReaper.reap()

    ["waiting", nil, nil] = row(run_id)
  end

  test "every tick emits the heartbeat, with the reaped count" do
    parent = self()

    ref =
      :telemetry.attach(
        "reaper-heartbeat-test-#{:erlang.unique_integer()}",
        [:harness, :execution, :deadline_reaper, :tick],
        fn _name, _measurements, meta, _ -> send(parent, {:heartbeat, meta.reaped}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(ref) end)

    assert [] = Execution.DeadlineReaper.tick()
    assert_receive {:heartbeat, 0}
  end

  test "a parked run inside its deadline is untouched" do
    version_id = Ecto.UUID.generate()
    run_id = Ecto.UUID.generate()

    cleanup(version_id, run_id)
    insert_version(version_id)
    insert_run(version_id, run_id, "waiting", future_deadline())

    assert [] = Execution.DeadlineReaper.reap()

    ["waiting", nil, nil] = row(run_id)
  end

  test "a running run past its deadline is untouched: the vendor's recover loop owns it" do
    version_id = Ecto.UUID.generate()
    run_id = Ecto.UUID.generate()

    cleanup(version_id, run_id)
    insert_version(version_id)
    insert_run(version_id, run_id, "running", past_deadline())

    assert [] = Execution.DeadlineReaper.reap()

    ["running", nil, nil] = row(run_id)
  end

  test "a queued run past its deadline is untouched: the vendor's claim owns it" do
    version_id = Ecto.UUID.generate()
    run_id = Ecto.UUID.generate()

    cleanup(version_id, run_id)
    insert_version(version_id)
    insert_run(version_id, run_id, "queued", past_deadline())

    assert [] = Execution.DeadlineReaper.reap()

    ["queued", nil, nil] = row(run_id)
  end

  test "a reap is idempotent: a failed run is not reaped" do
    version_id = Ecto.UUID.generate()
    run_id = Ecto.UUID.generate()

    cleanup(version_id, run_id)
    insert_version(version_id)
    insert_run(version_id, run_id, "waiting", past_deadline())

    assert [^run_id] = Execution.DeadlineReaper.reap()
    assert [] = Execution.DeadlineReaper.reap()

    ["failed", "deadline_exceeded", "timeout"] = row(run_id)
  end
end
