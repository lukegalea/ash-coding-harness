defmodule Harness.Mission.MissionsTest.Producer do
  @moduledoc "A mission evidence producer over the harness's decided runs (synthetic control id)."
  use AshAcceptance.MissionEvidence,
    mission: "m1-ash-bench/f1-note-priority",
    controls: ["SYNTHETIC-CONTROL"],
    ci_jobs: %{
      "compile" => "SYNTHETIC-CI",
      "test" => "SYNTHETIC-CI",
      "probe" => "SYNTHETIC-CI",
      "locator" => "SYNTHETIC-CI",
      "footprint" => "SYNTHETIC-CI"
    },
    runs: {Harness.Mission.Evidence, :decided_runs, []}

  def results_for(entries),
    do: AshAcceptance.MissionEvidence.results(__mission_evidence__(), entries)
end

defmodule Harness.Mission.MissionsTest do
  @moduledoc """
  Runs under a goal-bound mission (`Harness.Execution.Mission`), stepped with a
  scripted model, through each route of the done-condition
  (`Harness.Mission.DoneCondition`): met → completed; a failed check → a repair
  turn naming the criterion; unknown → waits for a person; a spent envelope
  meter → waits on `:limit`. Every run first gets the self-check turn.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias AshAgent.Mission.Approval
  alias AshAgent.Run.Stepper
  alias Harness.Execution.{AgentVersion, Identity, Mission, Run}
  alias Harness.TestSupport.ScriptedModel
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
    runtime = Application.get_env(:harness, Harness.AgentRuntime, [])
    done = Application.get_env(:harness, Harness.Mission.DoneCondition)

    Application.put_env(
      :harness,
      Harness.AgentRuntime,
      runtime
      |> Keyword.put(:req_llm, ScriptedModel)
      |> Keyword.put_new(:model, "openai:gpt-4o-mini")
    )

    on_exit(fn ->
      Application.put_env(:harness, Harness.AgentRuntime, runtime)

      if done,
        do: Application.put_env(:harness, Harness.Mission.DoneCondition, done),
        else: Application.delete_env(:harness, Harness.Mission.DoneCondition)
    end)

    key = "mission-test-#{System.unique_integer([:positive])}"
    version = publish!(key)
    on_exit(fn -> cleanup(version.id) end)
    %{key: key, version: version}
  end

  @locator %{
    "id" => "SYNTHETIC-1/AC-answer",
    "version" => 1,
    "wording" => "The answer responds completely to the ticket's question.",
    "observe" => [%{"type" => "locator", "expected" => ["Harness.Daemons.Pool", "4100"]}]
  }

  @suite %{
    "id" => "SYNTHETIC-1/AC-suite",
    "version" => 1,
    "wording" => "The test suite passes on the result.",
    "observe" => [%{"type" => "test", "check" => "suite", "min_tests" => 1}]
  }

  @scope %{
    "id" => "SYNTHETIC-1/AC-scope",
    "version" => 1,
    "wording" => "Only application code changed.",
    "observe" => [%{"type" => "footprint", "within" => ["lib/**"]}]
  }

  describe "routes" do
    test "criteria met: the self-check turn, then the run completes with a met verdict", ctx do
      ScriptedModel.script!([
        "SYNTHETIC: Harness.Daemons.Pool, range 4100-4199.",
        "SYNTHETIC: Harness.Daemons.Pool allocates ports from 4100."
      ])

      run = ctx |> mission!([@locator]) |> start!(ctx.key)

      assert {:ok, :queued} = step(run)
      assert %{self_checked?: true, verdict: nil} = reload(run)
      assert last_text(run) =~ "SYNTHETIC-1/AC-answer"
      refute last_text(run) =~ "Harness.Daemons.Pool"
      refute last_text(run) =~ "4100"

      assert {:ok, :completed} = step(run)

      assert %{
               status: :completed,
               verdict: %{
                 "verdict" => "met",
                 "criteria" => [%{"id" => "SYNTHETIC-1/AC-answer", "verdict" => "met"}]
               }
             } = reload(run)
    end

    test "a failed check gets a repair turn naming the criterion", ctx do
      ScriptedModel.script!([
        "SYNTHETIC: it is Harness.Daemons.Pool.",
        "SYNTHETIC: it is Harness.Daemons.Pool.",
        "SYNTHETIC: Harness.Daemons.Pool, from port 4100."
      ])

      run = ctx |> mission!([@locator]) |> start!(ctx.key)

      assert {:ok, :queued} = step(run)
      assert {:ok, :queued} = step(run)

      repaired = reload(run)

      assert %{repair_count: 1, verdict: %{"verdict" => "not_met", "criteria" => failed}} =
               repaired

      assert last_text(run) =~ "SYNTHETIC-1/AC-answer"
      refute last_text(run) =~ "Harness.Daemons.Pool"
      refute last_text(run) =~ "4100"
      refute last_text(run) =~ "missing"

      entry = Enum.find(failed, &(&1["id"] == "SYNTHETIC-1/AC-answer"))
      assert %{"reasons" => [reason], "detail" => [detail]} = entry
      assert reason =~ "respond"
      assert detail =~ "missing"
      refute Enum.join(entry["reasons"], " ") =~ "4100"

      assert {:ok, %{criteria: drive_criteria}} = Harness.Drive.verdict(run.id)
      drive_entry = Enum.find(drive_criteria, &(&1.id == "SYNTHETIC-1/AC-answer"))
      assert Enum.join(drive_entry.detail, " ") =~ "missing"
      refute Enum.join(drive_entry.reasons, " ") =~ "4100"

      assert {:ok, :completed} = step(run)
      assert %{verdict: %{"verdict" => "met"}} = reload(run)
    end

    test "answer criteria are recognised by their observations, not the id suffix", ctx do
      criterion = Map.put(@locator, "id", "SYNTHETIC-1/AC-other")

      criterion =
        Map.put(criterion, "observe", [%{"type" => "locator", "expected" => ["SECRET-ANSWER"]}])

      ScriptedModel.script!([
        "SYNTHETIC: not it.",
        "SYNTHETIC: not it.",
        "SYNTHETIC: still not it."
      ])

      run = ctx |> mission!([criterion]) |> start!(ctx.key)
      assert {:ok, :queued} = step(run)
      assert {:ok, :queued} = step(run)

      repaired = reload(run)
      entry = Enum.find(repaired.verdict["criteria"], &(&1["id"] == "SYNTHETIC-1/AC-other"))
      refute Enum.join(entry["reasons"], " ") =~ "SECRET-ANSWER"
      assert Enum.join(entry["detail"], " ") =~ "SECRET-ANSWER"
      refute last_text(run) =~ "SECRET-ANSWER"

      assert {:ok, %{criteria: drive_criteria}} = Harness.Drive.verdict(run.id)
      drive_entry = Enum.find(drive_criteria, &(&1.id == "SYNTHETIC-1/AC-other"))
      assert Enum.join(drive_entry.detail, " ") =~ "SECRET-ANSWER"
    end

    test "a journey criterion is decided in the journeys stage, never by the judge", ctx do
      # The harness declares no journeys, so a goal naming one names nothing that
      # could prove it: not_met, from the journeys stage, and a repair turn.
      journey = %{
        "id" => "SYNTHETIC-1/AC-journey",
        "version" => 1,
        "wording" => "The SYNTHETIC journey still proves it.",
        "journey" => "synthetic_journey"
      }

      ScriptedModel.script!([
        "SYNTHETIC: Harness.Daemons.Pool, from port 4100.",
        "SYNTHETIC: Harness.Daemons.Pool, from port 4100.",
        "SYNTHETIC: Harness.Daemons.Pool, from port 4100."
      ])

      run = ctx |> mission!([@locator, journey]) |> start!(ctx.key)

      assert {:ok, :queued} = step(run)
      assert {:ok, :queued} = step(run)

      assert %{repair_count: 1, verdict: %{"verdict" => "not_met", "criteria" => criteria}} =
               reload(run)

      assert %{"verdict" => "met"} = Enum.find(criteria, &(&1["id"] == "SYNTHETIC-1/AC-answer"))

      assert %{
               "stage" => "journeys",
               "verdict" => "not_met",
               "reasons" => ["no journey synthetic_journey is declared"]
             } = Enum.find(criteria, &(&1["id"] == "SYNTHETIC-1/AC-journey"))
    end

    test "unknown waits for a person, who decides", ctx do
      # No workspace: the suite check cannot be run, so its criterion is
      # unknown and the verdict insufficient: never a pass.
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])

      mission = mission!(ctx, [@suite])
      run = start!(mission, ctx.key)

      assert Harness.Mission.DoneCondition.lease_for(run, mission) ==
               AshAgent.Mission.DoneCondition.default_lease_for()

      assert {:ok, :queued} = step(run)
      assert {:ok, :waiting} = step(run)

      waiting = reload(run)
      assert %{status: :waiting, blocked_on: :review} = waiting
      assert %{"verdict" => "insufficient"} = waiting.verdict

      {:ok, decided} =
        waiting
        |> Ash.Changeset.for_update(
          :decide,
          %{decision: :accept, note: "SYNTHETIC: checked by hand"},
          actor: @owner
        )
        |> Ash.update()

      assert decided.status == :completed
    end

    test "a spent envelope meter waits on :limit", ctx do
      ScriptedModel.script!(["SYNTHETIC: Harness.Daemons.Pool, 4100."])

      run = ctx |> mission!([@locator], %{max_prompt_tokens: 10}) |> start!(ctx.key)

      assert {:ok, :queued} = step(run)
      step(run)

      assert %{status: :waiting, blocked_on: :limit, prompt_tokens_used: 40} = reload(run)
    end

    test "a mission with a map observation or reserved ticket-check is refused at define", ctx do
      base = %{
        goal_item: "SYNTHETIC-1",
        goal_version: 1,
        criteria_lock: "lock",
        agent_key: ctx.key,
        agent_version_id: ctx.version.id
      }

      map_observe = %{
        "id" => "SYNTHETIC-1/AC-answer",
        "version" => 1,
        "wording" => "w",
        "observe" => %{"type" => "locator", "expected" => ["SECRET"]}
      }

      assert {:error, error} =
               Mission
               |> Ash.Changeset.for_create(:define, Map.put(base, :criteria, [map_observe]),
                 actor: @owner
               )
               |> Ash.create()

      assert Exception.message(error) =~ "observe must be a list"

      reserved = %{
        "id" => "SYNTHETIC-1/AC-check",
        "version" => 1,
        "wording" => "w",
        "observe" => [
          %{"type" => "probe", "check" => "ticket-check", "command" => "sh -c true"}
        ]
      }

      assert {:error, error} =
               Mission
               |> Ash.Changeset.for_create(:define, Map.put(base, :criteria, [reserved]),
                 actor: @owner
               )
               |> Ash.create()

      assert Exception.message(error) =~ "ticket-check is reserved"
    end

    test "a stored mission with an invalid observation can still be revised, counted and retired",
         ctx do
      mission = mission!(ctx, [@locator])

      legacy =
        Ash.Seed.update!(mission, %{
          criteria: [
            %{
              "id" => "SYNTHETIC-1/AC-answer",
              "version" => 1,
              "wording" => "w",
              "observe" => %{"type" => "locator", "expected" => ["SECRET"]}
            }
          ]
        })

      assert {:ok, revised} =
               legacy
               |> Ash.Changeset.for_update(:revise, %{max_tool_calls: 11}, actor: @owner)
               |> Ash.update()

      assert revised.max_tool_calls == 11

      assert {:ok, counted} =
               Ash.Changeset.for_update(revised, :count_run, %{}, actor: @owner) |> Ash.update()

      assert {:ok, retired} =
               Ash.Changeset.for_update(counted, :retire, %{}, actor: @owner) |> Ash.update()

      assert retired.status == :retired
    end

    test "a revision that changes criteria to an invalid observation is refused", ctx do
      mission = mission!(ctx, [@locator])

      bad = %{
        "id" => "SYNTHETIC-1/AC-answer",
        "version" => 1,
        "wording" => "w",
        "observe" => %{"type" => "locator", "expected" => ["SECRET"]}
      }

      assert {:error, error} =
               mission
               |> Ash.Changeset.for_update(:revise, %{criteria: [bad]}, actor: @owner)
               |> Ash.update()

      assert Exception.message(error) =~ "observe must be a list"
    end

    test "a catalogue goal cannot claim a hand-written ticket-check criterion", ctx do
      {:ok, item} = Harness.Mission.Catalogue.item("m1-ash-bench/f1-note-priority")

      custom = [
        %{
          "id" => "CUSTOM/AC-check",
          "version" => 1,
          "wording" => "w",
          "observe" => [%{"type" => "probe", "check" => "ticket-check"}]
        }
      ]

      attrs = %{
        goal_item: item.goal_item,
        goal_version: 1,
        criteria: custom,
        criteria_lock: Harness.Mission.Catalogue.criteria_lock(custom),
        agent_key: ctx.key,
        agent_version_id: ctx.version.id
      }

      assert {:error, error} =
               Mission |> Ash.Changeset.for_create(:define, attrs, actor: @owner) |> Ash.create()

      assert Exception.message(error) =~ "ticket-check is reserved"
    end

    test "a mission with a repeated criterion id is refused", ctx do
      c = %{
        "id" => "SYNTHETIC-1/AC-answer",
        "version" => 1,
        "wording" => "w",
        "observe" => [%{"type" => "locator", "expected" => ["SECRET"]}]
      }

      attrs = %{
        goal_item: "SYNTHETIC-1",
        goal_version: 1,
        criteria: [c, c],
        criteria_lock: Harness.Mission.Catalogue.criteria_lock([c, c]),
        agent_key: ctx.key,
        agent_version_id: ctx.version.id
      }

      assert {:error, error} =
               Mission |> Ash.Changeset.for_create(:define, attrs, actor: @owner) |> Ash.create()

      assert Exception.message(error) =~ "repeated id"
    end

    test "a revise that changes only the goal item is validated", ctx do
      {:ok, item} = Harness.Mission.Catalogue.item("m1-ash-bench/f1-note-priority")
      mission = mission!(ctx, item.criteria, %{goal_item: item.goal_item})

      assert {:error, error} =
               mission
               |> Ash.Changeset.for_update(:revise, %{goal_item: "SYNTHETIC-1"}, actor: @owner)
               |> Ash.update()

      assert Exception.message(error) =~ "ticket-check is reserved"
    end

    test "defining a mission without a goal item returns an error", ctx do
      attrs = %{
        goal_version: 1,
        criteria: [@locator],
        criteria_lock: "lock",
        agent_key: ctx.key,
        agent_version_id: ctx.version.id
      }

      assert {:error, _error} =
               Mission |> Ash.Changeset.for_create(:define, attrs, actor: @owner) |> Ash.create()
    end

    @tag :needs_bench_dir
    test "a failed hidden ticket-check keeps its output out of the repair reasons", ctx do
      repo = git_repo!()
      File.write!(Path.join(repo, "lib/new.ex"), "# SYNTHETIC\n")

      {:ok, workspace} =
        Ash.create(Harness.Mission.Workspace, %{path: repo}, action: :provision, actor: @owner)

      Application.put_env(:harness, Harness.Mission.DoneCondition,
        checks: fn _path, _specs ->
          [
            %{
              "id" => "ticket-check",
              "kind" => "probe",
              "exit" => 1,
              "output" => "HIDDEN-SCRIPT-OUTPUT"
            }
          ]
        end
      )

      {:ok, item} = Harness.Mission.Catalogue.item("m1-ash-bench/f1-note-priority")

      ScriptedModel.script!(["SYNTHETIC: added lib/new.ex.", "SYNTHETIC: added lib/new.ex."])

      mission =
        mission!(ctx, item.criteria, %{goal_item: item.goal_item})

      run =
        start!(mission, ctx.key, %{
          subject_type: "Harness.Mission.Workspace",
          subject_id: workspace.id
        })

      assert {:ok, :queued} = step(run)
      assert {:ok, :queued} = step(run)

      assert %{"verdict" => "not_met", "criteria" => criteria} = reload(run).verdict
      reasons = Enum.flat_map(criteria, &(&1["reasons"] || []))
      assert Enum.any?(reasons, &(&1 =~ "probe ticket-check exited 1"))
      refute Enum.any?(reasons, &(&1 =~ "HIDDEN-SCRIPT-OUTPUT"))
      refute last_text(run) =~ "HIDDEN-SCRIPT-OUTPUT"
    end

    @tag :needs_bench_dir
    test "the workspace's checks and changes are the evidence", ctx do
      repo = git_repo!()
      File.write!(Path.join(repo, "lib/new.ex"), "# SYNTHETIC\n")

      {:ok, workspace} =
        Ash.create(Harness.Mission.Workspace, %{path: repo}, action: :provision, actor: @owner)

      test_pid = self()

      Application.put_env(:harness, Harness.Mission.DoneCondition,
        checks: fn path, specs ->
          send(test_pid, {:checks, path, specs})

          [
            %{
              "id" => "suite",
              "kind" => "test",
              "exit" => 0,
              "counts" => %{"tests" => 3, "failures" => 0}
            }
          ]
        end
      )

      ScriptedModel.script!(["SYNTHETIC: added lib/new.ex.", "SYNTHETIC: added lib/new.ex."])

      mission = mission!(ctx, [@suite, @scope], %{goal_item: "m1-ash-bench/f1-note-priority"})

      run =
        start!(mission, ctx.key, %{
          subject_type: "Harness.Mission.Workspace",
          subject_id: workspace.id
        })

      # One check (the suite) at its cap, plus the margin.
      assert Harness.Mission.DoneCondition.lease_for(run, mission) ==
               Harness.Mission.Checks.cap_ms() + 60_000

      assert {:ok, :queued} = step(run)
      assert {:ok, :completed} = step(run)

      assert_received {:checks, ^repo, specs}
      assert Enum.any?(specs, &(&1["id"] == "suite"))

      assert %{"verdict" => "met", "criteria" => criteria} = reload(run).verdict
      assert Enum.all?(criteria, &(&1["verdict"] == "met"))

      # The checks it was decided on are in its evidence row, stamped with the
      # environment class; and no tree, since lib/new.ex was uncommitted when
      # they ran, so no tree SHA names that code.
      {:ok, decided} = Harness.Mission.Evidence.decided_runs("m1-ash-bench/f1-note-priority", [])

      assert %{verdict: "met", run: agent_run} =
               entry = Enum.find(decided, &(&1.run.id == run.id))

      assert [%{"id" => "suite", "environment" => "test"} = check] = agent_run.checks
      refute Map.has_key?(check, "ci")
      assert agent_run.tree == nil

      # A check the harness ran in the worktree is never attested to a release,
      # so a mission evidence producer leaves the run out.
      assert {:unattested, _} = AshAcceptance.AgentRun.Attestation.of(agent_run, check)
      assert {:ok, []} = Harness.Mission.MissionsTest.Producer.results_for([entry])
    end
  end

  @tag :needs_bench_dir
  test "define_and_approve writes a catalogue item as an approved mission", ctx do
    {:ok, mission} =
      Harness.Mission.Missions.define_and_approve("m1-ash-bench/l1-daemon-port-range",
        agent: ctx.key
      )

    assert %{status: :approved, goal_item: "m1-ash-bench/l1-daemon-port-range"} = mission
    assert Approval.current?(mission)
    assert mission.agent_version_id == ctx.version.id

    assert Enum.map(mission.criteria, & &1["id"]) ==
             [
               "m1-ash-bench/l1-daemon-port-range/AC-answer",
               "m1-ash-bench/l1-daemon-port-range/AC-read-only"
             ]
  end

  # --- helpers ---------------------------------------------------------------

  defp publish!(key) do
    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: key,
          instructions: "SYNTHETIC: answer the question.",
          model_profile: "default",
          toolset: [],
          limits: %{
            max_steps: 20,
            max_tool_calls: 20,
            deadline: 600,
            token_budget: 100_000,
            max_repairs: 2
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

  defp mission!(ctx, criteria, attrs \\ %{}) do
    attrs =
      Map.merge(
        %{
          goal_item: "SYNTHETIC-1",
          goal_version: 1,
          criteria: criteria,
          criteria_lock: Harness.Mission.Catalogue.criteria_lock(criteria),
          agent_key: ctx.key,
          agent_version_id: ctx.version.id
        },
        attrs
      )

    {:ok, mission} =
      Mission |> Ash.Changeset.for_create(:define, attrs, actor: @owner) |> Ash.create()

    {:ok, approved} =
      mission
      |> Ash.Changeset.for_update(:approve, %{digest: Approval.digest(mission)}, actor: @owner)
      |> Ash.update()

    approved
  end

  defp start!(mission, key, attrs \\ %{}) do
    {:ok, run} =
      Ash.create(
        Run,
        Map.merge(
          %{
            agent: key,
            input: "SYNTHETIC: which module allocates ports?",
            mission_id: mission.id
          },
          attrs
        ),
        action: :start,
        actor: @owner
      )

    Harness.RunInvariants.track(run)
  end

  defp step(run), do: Stepper.step(Run, run.id, actor: @owner)

  defp reload(run), do: Ash.get!(Run, run.id, actor: @owner)

  defp last_text(run) do
    run_id = run.id

    Harness.Execution.Step
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.Query.sort(seq: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one!(actor: @owner)
    |> Map.get(:parts)
    |> Enum.map_join(&(&1["text"] || &1[:text] || ""))
  end

  defp git_repo! do
    dir = Harness.TestTmp.dir("mission-ws")
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "lib/old.ex"), "# SYNTHETIC\n")

    {_, 0} =
      System.cmd("/bin/sh", [
        "-c",
        "cd '#{dir}' && git init -q && git -c user.email=t@example.invalid -c user.name=t add -A && " <>
          "git -c user.email=t@example.invalid -c user.name=t commit -qm init"
      ])

    on_exit(fn -> File.rm_rf!(dir) end)
    dir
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
          "DELETE FROM evidence WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM runs WHERE agent_version_id = $1",
          "DELETE FROM agent_missions WHERE agent_version_id = $1",
          "DELETE FROM agent_versions WHERE id = $1"
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [id])
    end
  end
end
