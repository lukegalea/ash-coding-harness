defmodule Harness.ToolCall.JournalTest do
  @moduledoc """
  The journal numbers a run's calls in the order they were written, however many are written at
  once, and keeps the arguments as a JSON object. SYNTHETIC data only.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias Harness.ToolCall.Journal

  @owner Harness.Execution.Identity.owner_actor()

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)
    :ok
  end

  defp calls(run_id) do
    Harness.ToolCall
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.Query.sort(:seq)
    |> Ash.read!(authorize?: false)
  end

  test "calls written at once get distinct numbers from 1 with none missing" do
    run_id = Ecto.UUID.generate()

    ids =
      1..12
      |> Task.async_stream(
        fn n ->
          Journal.record(%{run_id: run_id, tool: "read", args: %{"n" => n}}, actor: @owner)
        end,
        max_concurrency: 6,
        timeout: 30_000
      )
      |> Enum.map(fn {:ok, id} -> id end)

    assert Enum.all?(ids, &is_binary/1)
    assert Enum.map(calls(run_id), & &1.seq) == Enum.to_list(1..12)
  end

  test "a call with no run is not journaled" do
    assert Journal.record(%{run_id: nil, tool: "read", args: %{}}, actor: @owner) == nil
  end

  test "arguments are kept as an object: a map as it is, anything else under \"value\"" do
    assert Journal.args_map(%{"path" => "a", b: 1}) == %{"path" => "a", "b" => 1}
    assert Journal.args_map(nil) == %{}
    assert Journal.args_map([1, 2]) == %{"value" => [1, 2]}
    assert Journal.args_map("text") == %{"value" => "text"}
  end

  test "status, exit code, paths and digests are kept as given" do
    run_id = Ecto.UUID.generate()

    assert is_binary(
             Journal.record(
               %{
                 run_id: run_id,
                 tool: "apply_edit",
                 args: %{"path" => "lib/a.ex"},
                 status: :error,
                 exit_code: 1,
                 paths: ["lib/a.ex"],
                 digest_before: "aaa",
                 digest_after: "bbb"
               },
               actor: @owner
             )
           )

    assert [%{status: :error, exit_code: 1, paths: ["lib/a.ex"], digest_before: "aaa"} = row] =
             calls(run_id)

    assert row.digest_after == "bbb"
  end
end
