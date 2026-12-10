defmodule Harness.Mission.JourneysTest do
  @moduledoc """
  The journeys stage's host side (`Harness.Mission.Journeys`), with a stand-in
  runner and declared journeys: no command runs and no browser is involved.
  """
  use ExUnit.Case, async: false

  alias Harness.Mission.Journeys

  @journey %{
    module: __MODULE__,
    ir: %{"id" => "synthetic", "locales" => ["en"]},
    hash: "SYNTHETIC"
  }

  setup do
    previous = Application.get_env(:harness, Journeys)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:harness, Journeys, previous),
        else: Application.delete_env(:harness, Journeys)
    end)

    dir = Path.join(System.tmp_dir!(), "journeys-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "harness"))
    on_exit(fn -> File.rm_rf!(dir) end)
    %{worktree: dir}
  end

  defp configure(declared, runner) do
    Application.put_env(:harness, Journeys, declared: declared, runner: runner)
  end

  defp refuse_to_run, do: fn _cwd, command -> flunk("ran #{command}") end

  describe "an application that declares no journey" do
    test "writes no manifest, touches nothing and decides nothing", %{worktree: wt} do
      configure({:ok, %{}}, refuse_to_run())

      refute Journeys.declared?()
      assert Journeys.record_before(wt) == :ok
      assert Journeys.touched(wt) == {:ok, []}
      assert Journeys.entries([], wt) == []
    end

    test "a goal that names a journey names nothing that could prove it", %{worktree: wt} do
      configure({:ok, %{}}, fn _cwd, _command -> {:ok, 1, ""} end)

      assert [%{"id" => "item/AC-j", "verdict" => "not_met"}] =
               Journeys.entries([%{"id" => "item/AC-j", "journey" => "synthetic"}], wt)
    end
  end

  describe "an application that declares journeys" do
    test "record_before writes the manifest with the manifest task", %{worktree: wt} do
      test_pid = self()

      configure({:ok, %{"synthetic" => @journey}}, fn cwd, command ->
        send(test_pid, {:ran, cwd, command})
        {:ok, 0, ""}
      end)

      assert Journeys.record_before(wt) == :ok
      assert_received {:ran, cwd, command}
      assert cwd == Path.join(wt, "harness")
      assert command =~ "mix ash_agent.manifest --out"
      assert command =~ Journeys.before_path(wt)
    end

    test "no manifest before the change: the touched journeys are unknown", %{worktree: wt} do
      configure({:ok, %{"synthetic" => @journey}}, fn _cwd, _command -> {:ok, 1, ""} end)

      assert [%{"id" => "journeys/touched", "verdict" => "insufficient", "reasons" => [reason]}] =
               Journeys.entries([], wt)

      assert reason =~ "no semantic manifest was recorded before the change"
    end

    test "a touched journey on an uncommitted change waits on a person", %{worktree: wt} do
      File.mkdir_p!(Path.dirname(Journeys.before_path(wt)))
      File.write!(Journeys.before_path(wt), "{}")

      configure({:ok, %{"synthetic" => @journey}}, fn
        _cwd, "mix ash_agent.journeys --touched " <> rest ->
          [_, out] = Regex.run(~r/--out '([^']+)'/, rest)

          File.write!(
            out,
            Jason.encode!(%{
              "journeys" => [
                %{
                  "id" => "synthetic",
                  "reasons" => [
                    %{"symbol" => "action:SYNTHETIC", "change" => "changed", "via" => []}
                  ]
                }
              ]
            })
          )

          {:ok, 0, ""}

        _cwd, "git status" <> _ ->
          {:ok, 0, " M lib/synthetic.ex\n"}
      end)

      assert [
               %{
                 "id" => "journeys/synthetic",
                 "journey" => "synthetic",
                 "verdict" => "insufficient",
                 "reasons" => [reason]
               }
             ] =
               Journeys.entries([], wt)

      assert reason =~ "en: unapproved"
    end

    test "a touched query that fails is unknown, never an empty list", %{worktree: wt} do
      File.mkdir_p!(Path.dirname(Journeys.before_path(wt)))
      File.write!(Journeys.before_path(wt), "{}")

      configure({:ok, %{"synthetic" => @journey}}, fn _cwd, _command ->
        {:ok, 1, "SYNTHETIC failure"}
      end)

      assert {:error, reason} = Journeys.touched(wt)
      assert reason =~ "exited 1: SYNTHETIC failure"
    end
  end
end
