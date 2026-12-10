defmodule Harness.Bench.MissionArmTest do
  @moduledoc """
  The `harness-mission` bench arm's wiring (`Harness.Bench.MissionArm`): the
  mission a ticket's run starts under, the arm's envelope on it, the judge-off
  guarantee, the bench row's mission columns, and the catalogue's root
  override. No model call.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  alias Harness.Bench.MissionArm
  alias Harness.Execution.{AgentVersion, Identity}
  alias Harness.Mission.Catalogue
  alias Harness.Repo

  @owner Identity.owner_actor()

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)

    unless table?("agent_missions") do
      raise "harness test database is not migrated (agent_missions missing): run `mix ecto.migrate`"
    end

    :ok
  end

  setup do
    judge = System.get_env("HARNESS_MISSION_JUDGE")
    System.delete_env("HARNESS_MISSION_JUDGE")
    root = Application.get_env(:harness, :catalogue_root)

    on_exit(fn ->
      if judge,
        do: System.put_env("HARNESS_MISSION_JUDGE", judge),
        else: System.delete_env("HARNESS_MISSION_JUDGE")

      if root,
        do: Application.put_env(:harness, :catalogue_root, root),
        else: Application.delete_env(:harness, :catalogue_root)
    end)

    :ok
  end

  describe "the arm envelope" do
    test "no meter that binds, and the omp arms' 45-minute wall cap" do
      assert MissionArm.envelope() == [
               max_tool_calls: 10_000,
               max_prompt_tokens: 100_000_000,
               deadline: 2_700
             ]
    end

    @tag :needs_bench_dir
    test "the catalogue's own envelope would bind, which is why it is overridden" do
      {:ok, item} = Catalogue.item("m1-ash-bench/f1-note-priority")
      assert item.max_tool_calls < MissionArm.envelope()[:max_tool_calls]
      assert item.max_prompt_tokens < MissionArm.envelope()[:max_prompt_tokens]
    end
  end

  describe "tickets and criteria" do
    test "the item key is the set above the tickets directory plus the ticket id" do
      assert MissionArm.item_key("/w/harness/missions/m1-ash-bench/tickets", "r3-envelope") ==
               "m1-ash-bench/r3-envelope"
    end

    @tag :needs_bench_dir
    test "every m1 bench ticket is deterministic, so the arm can run every one judge-off" do
      keys = Enum.filter(Catalogue.keys(), &String.starts_with?(&1, "m1-ash-bench/"))

      # one key per ticket file: the set grows (f5-f9, r4), so count the files rather than a number
      tickets =
        Path.join(Catalogue.root(), "m1-ash-bench/tickets/*.md") |> Path.wildcard() |> length()

      assert length(keys) == tickets
      assert length(keys) >= 16
      assert :ok = MissionArm.preflight(keys)
    end

    test "a ticket with a criterion that has no observation is refused, naming it" do
      item = %{
        criteria: [
          %{
            "id" => "X/AC-suite",
            "version" => 1,
            "wording" => "w",
            "observe" => [%{"type" => "test", "check" => "suite"}]
          },
          %{"id" => "X/AC-prose", "version" => 1, "wording" => "The result is good."}
        ]
      }

      assert {:error, {:judged_criteria, ["X/AC-prose"]}} = MissionArm.refuse_judged(item)
    end

    test "preflight names every problem" do
      assert {:error, reason} = MissionArm.preflight(["m1-ash-bench/no-such-ticket"])
      assert reason =~ "no-such-ticket"
    end
  end

  describe "judge off" do
    test "the arm refuses to start when the judge switch is on" do
      System.put_env("HARNESS_MISSION_JUDGE", "1")
      assert {:error, :judge_enabled} = MissionArm.ensure_judge_off()
      assert {:error, reason} = MissionArm.preflight(["m1-ash-bench/r2-objections"])
      assert reason =~ "HARNESS_MISSION_JUDGE"
    end

    test "unset, empty and 0 all mean off" do
      for v <- ["", "0"] do
        System.put_env("HARNESS_MISSION_JUDGE", v)
        assert :ok = MissionArm.ensure_judge_off()
      end

      System.delete_env("HARNESS_MISSION_JUDGE")
      assert :ok = MissionArm.ensure_judge_off()
    end

    test "prepare defines no mission when the judge is on" do
      System.put_env("HARNESS_MISSION_JUDGE", "1")
      before = mission_count()

      assert {:error, :judge_enabled} =
               MissionArm.prepare("m1-ash-bench/r2-objections", %{id: "ws-1"}, "any")

      assert mission_count() == before
    end
  end

  describe "prepare and the run's attributes" do
    setup do
      key = "mission-arm-test-#{System.unique_integer([:positive])}"
      version = publish!(key)
      on_exit(fn -> cleanup(version.id) end)
      %{key: key, version: version}
    end

    @tag :needs_bench_dir
    test "an approved mission with the arm envelope, bound to the workspace", ctx do
      assert {:ok, mission} =
               MissionArm.prepare("m1-ash-bench/r2-objections", %{id: "ws-7"}, ctx.key)

      assert mission.status == :approved
      assert mission.goal_item == "m1-ash-bench/r2-objections"
      assert mission.max_tool_calls == 10_000
      assert mission.max_prompt_tokens == 100_000_000
      assert mission.deadline == 2_700
      assert mission.agent_key == ctx.key
      assert mission.agent_version_id == ctx.version.id
      assert mission.subject_type == "Harness.Mission.Workspace"
      assert mission.subject_id == "ws-7"
      assert Enum.all?(mission.criteria, &(&1["observe"] != []))
    end

    @tag :needs_bench_dir
    test "the run starts with the mission and the unchanged bench attributes", ctx do
      {:ok, mission} = MissionArm.prepare("m1-ash-bench/r2-objections", %{id: "ws-7"}, ctx.key)
      attrs = MissionArm.run_attrs(mission, "bench-r2-objections-1", "Fix it.", %{id: "ws-7"})

      assert attrs == %{
               agent: ctx.key,
               run_key: "bench-r2-objections-1",
               input: "Fix it.",
               subject_type: "Harness.Mission.Workspace",
               subject_id: "ws-7",
               mission_id: mission.id
             }
    end
  end

  describe "the bench row" do
    test "the mission's last verdict and the repair turns used" do
      assert MissionArm.row_extras(%{verdict: %{"verdict" => "met"}, repair_count: 2}) == [
               "met",
               "2"
             ]

      assert MissionArm.row_extras(%{verdict: %{"verdict" => "not_met"}, repair_count: 3}) == [
               "not_met",
               "3"
             ]
    end

    test "a run that never got a verdict reads none, and no repairs reads 0" do
      assert MissionArm.row_extras(%{verdict: nil, repair_count: nil}) == ["none", "0"]
      assert MissionArm.row_extras(%{}) == ["none", "0"]
    end

    test "the extra header columns match the row's" do
      assert MissionArm.extras_header() == ["mission_verdict", "repairs"]
    end
  end

  describe "the catalogue root" do
    setup do
      %{tmp_dir: Harness.TestTmp.setup_dir("harness-catalogue-root")}
    end

    test "a configured root is where tickets and check scripts are read from", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join([dir, "m1-ash-bench", "tickets"]))
      File.mkdir_p!(Path.join([dir, "m1-ash-bench", "checks"]))

      File.write!(
        Path.join([dir, "m1-ash-bench", "tickets", "f9-synthetic.md"]),
        "prompt:\n  SYNTHETIC: do the thing.\n"
      )

      File.write!(Path.join([dir, "m1-ash-bench", "checks", "f9.exs"]), "# SYNTHETIC check\n")

      Application.put_env(:harness, :catalogue_root, dir)

      assert Catalogue.root() == dir
      assert {:ok, item} = Catalogue.item("m1-ash-bench/f9-synthetic")
      assert item.prompt =~ "SYNTHETIC: do the thing."
      assert [%{"script" => script}] = Enum.filter(item.checks, &(&1["id"] == "ticket-check"))
      assert script == Path.join([dir, "m1-ash-bench", "checks", "f9.exs"])
    end

    @tag :needs_bench_dir
    test "unset, it is this checkout's missions directory" do
      Application.delete_env(:harness, :catalogue_root)
      assert Path.basename(Catalogue.root()) == "missions"
      assert File.dir?(Path.join(Catalogue.root(), "m1-ash-bench"))
    end
  end

  # --- helpers ---------------------------------------------------------------

  defp publish!(key) do
    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: key,
          instructions: "SYNTHETIC: do the ticket.",
          model_profile: "default",
          toolset: [],
          limits: %{
            max_steps: 20,
            max_tool_calls: 20,
            deadline: 600,
            token_budget: 100_000,
            max_repairs: 3
          },
          output_type: "string"
        },
        action: :create_draft,
        actor: @owner
      )

    {:ok, published} =
      Ash.update(draft, %{authority: %{"type" => "requester"}},
        action: :apply_publish,
        actor: @owner
      )

    published
  end

  defp mission_count do
    %{rows: [[n]]} = Ecto.Adapters.SQL.query!(Repo, "SELECT count(*) FROM agent_missions")
    n
  end

  defp table?(name) do
    case Ecto.Adapters.SQL.query(Repo, "SELECT to_regclass('#{name}')") do
      {:ok, %{rows: [[nil]]}} -> false
      {:ok, _} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp cleanup(version_id) do
    id = Ecto.UUID.dump!(version_id)

    for sql <- [
          "DELETE FROM agent_missions WHERE agent_version_id = $1",
          "DELETE FROM agent_versions WHERE id = $1"
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [id])
    end
  end
end
