defmodule Harness.Mission.LeadRolesTest do
  @moduledoc """
  The lead agent (`harness.role.lead`): one run delegates the coder, reviewer and verifier
  under one mission. The scripted coder writes a file inside the approved scope, the
  reviewer and verifier report, and the mission's probe criterion judges the file. The
  other cases check that a coder child cannot write outside the mission's scope and that
  an agent omitted from `admitted_agents` cannot be delegated to.

  Scripted model only; no network. SYNTHETIC data only.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias AshAgent.Invocation.Executor
  alias AshAgent.Run.Stepper
  alias Harness.Dev.Seeds
  alias Harness.Execution.{ClosedChildView, EditSet, Identity, Invocation, Run}
  alias Harness.Mission.{Catalogue, Missions, TaskTest}
  alias Harness.Repo
  alias Harness.RunInvariants
  alias Harness.TestSupport.ScriptedModel

  @owner Identity.owner_actor()
  @coder_key "harness.role.coder"
  @reviewer_key "harness.role.reviewer"
  @verifier_key "harness.role.verifier"

  @coder_tools ["read", "grep", "glob", "apply_edit", "write", "test", "diagnostics", "stop"]
  @reviewer_tools ["read", "grep", "glob", "stop"]
  @verifier_tools ["read", "grep", "glob", "test", "diagnostics", "stop"]

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)
    :ok
  end

  setup do
    runtime = Application.get_env(:harness, Harness.AgentRuntime, [])

    Application.put_env(
      :harness,
      Harness.AgentRuntime,
      runtime
      |> Keyword.put(:req_llm, ScriptedModel)
      |> Keyword.put_new(:model, "openai:gpt-4o-mini")
    )

    on_exit(fn -> Application.put_env(:harness, Harness.AgentRuntime, runtime) end)
    Seeds.seed_roles()

    root = Harness.TestTmp.dir("lead-roles")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "lib/keep.txt"), "keep\n")

    for args <- [
          ["init", "-q", "-b", "main"],
          ["add", "."],
          ["-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", "base"]
        ] do
      {_, 0} = System.cmd("git", ["-C", root | args], stderr_to_stdout: true)
    end

    {base, 0} = System.cmd("git", ["-C", root, "rev-parse", "HEAD"], stderr_to_stdout: true)
    workspace_id = Ecto.UUID.generate()

    Ecto.Adapters.SQL.query!(
      Repo,
      "INSERT INTO workspaces (id, path, status, base) VALUES ($1,$2,$3,$4)",
      [Ecto.UUID.dump!(workspace_id), root, "ready", String.trim(base)]
    )

    on_exit(fn ->
      Repo.query!("DELETE FROM workspaces WHERE id = $1", [Ecto.UUID.dump!(workspace_id)])
      File.rm_rf!(root)
    end)

    %{root: root, workspace_id: workspace_id}
  end

  test "the lead delegates coder, reviewer and verifier, the coder writes in scope, and the mission judges the file",
       %{root: root, workspace_id: workspace_id} do
    goal_item = "SYNTHETIC-LEAD-#{System.unique_integer([:positive])}"
    item = item(goal_item, "test -f lib/hello.txt && grep -q hello lib/hello.txt")
    {:ok, mission} = define_mission(item)

    assert {:ok, parent} =
             Missions.start(mission, %{
               input: item.prompt,
               variables: %{"goal" => item.goal},
               subject_type: "Harness.Mission.Workspace",
               subject_id: workspace_id
             })

    on_exit(fn -> cleanup(goal_item, parent.id) end)

    ScriptedModel.script_for!(parent.id, [
      {:tools,
       [
         delegate(
           "d1",
           @coder_key,
           "SYNTHETIC: write lib/hello.txt",
           %{
             "goal" => item.goal,
             "task" => "Create lib/hello.txt containing hello."
           },
           @coder_tools
         )
       ]},
      {:tools,
       [
         delegate(
           "d2",
           @reviewer_key,
           "SYNTHETIC: review the change",
           %{
             "goal" => item.goal,
             "change_summary" => "The coder added lib/hello.txt saying hello."
           },
           @reviewer_tools
         )
       ]},
      {:tools,
       [
         delegate(
           "d3",
           @verifier_key,
           "SYNTHETIC: verify the change",
           %{
             "goal" => item.goal,
             "acceptance" => "test -f lib/hello.txt && grep -q hello lib/hello.txt"
           },
           @verifier_tools
         )
       ]},
      "SYNTHETIC: done.",
      "SYNTHETIC: checked."
    ])

    coder_script = [
      {:tools,
       [
         {"w1", "write", %{"input" => %{"path" => "lib/hello.txt", "content" => "hello\n"}}}
       ]},
      "SYNTHETIC: wrote lib/hello.txt.",
      ~s({"summary": "Wrote lib/hello.txt.", "claims": [], "artifacts": [], "checks": []})
    ]

    reviewer_script = [
      "SYNTHETIC: the change reads well.",
      ~s({"summary": "The change reads well.", "claims": [], "artifacts": [], "checks": []})
    ]

    verifier_script = [
      "SYNTHETIC: the checks pass.",
      ~s({"summary": "The checks pass.", "claims": [], "artifacts": [], "checks": []})
    ]

    for {key, script} <- [
          {@coder_key, coder_script},
          {@reviewer_key, reviewer_script},
          {@verifier_key, verifier_script}
        ] do
      assert {:ok, :waiting} = step(parent)
      call = ready_call(parent)
      assert {:ok, :dispatched} = Executor.execute(Invocation, call.id, actor: @owner)

      child = Ash.get!(Run, child_id(parent, call), actor: @owner, load: [:agent_role])
      assert child.agent_key == key
      assert child.root_run_id == parent.id
      ScriptedModel.script_for!(child.id, script)

      assert :completed = complete_child(child, 40)
    end

    assert :completed = complete_parent(parent, 40)

    parent = Ash.get!(Run, parent.id, actor: @owner, load: [:agent_role])
    assert parent.status == :completed
    assert AshAgent.Mission.Verdict.passing?(parent.verdict["verdict"])
    assert Enum.map(parent.verdict["criteria"], & &1["id"]) == ["#{goal_item}/AC-file"]
    assert File.read!(Path.join(root, "lib/hello.txt")) == "hello\n"

    children =
      (tree(parent.id) -- [parent.id])
      |> Enum.map(&Ash.get!(Run, &1, actor: @owner))
      |> Enum.sort_by(& &1.created_on, {:asc, DateTime})

    assert Enum.map(children, & &1.agent_key) == [@coder_key, @reviewer_key, @verifier_key]
    assert RunInvariants.violations(parent) == []
  end

  test "a coder child writing outside the mission scope is refused", %{
    root: root,
    workspace_id: workspace_id
  } do
    goal_item = "SYNTHETIC-LEAD-OUT-#{System.unique_integer([:positive])}"
    item = item(goal_item, "test -f lib/hello.txt && grep -q hello lib/hello.txt")
    {:ok, mission} = define_mission(item, [@coder_key])

    assert {:ok, parent} =
             Missions.start(mission, %{
               input: item.prompt,
               variables: %{"goal" => item.goal},
               subject_type: "Harness.Mission.Workspace",
               subject_id: workspace_id
             })

    on_exit(fn -> cleanup(goal_item, parent.id) end)

    ScriptedModel.script_for!(parent.id, [
      {:tools,
       [
         delegate(
           "d1",
           @coder_key,
           "SYNTHETIC: write outside the scope",
           %{
             "goal" => item.goal,
             "task" => "Create docs/evil.txt."
           },
           @coder_tools
         )
       ]}
    ])

    assert {:ok, :waiting} = step(parent)
    call = ready_call(parent)
    assert {:ok, :dispatched} = Executor.execute(Invocation, call.id, actor: @owner)
    child = Ash.get!(Run, child_id(parent, call), actor: @owner)
    assert {:ok, ["lib/**"]} = Harness.Mission.PathScope.for_run(child.id)

    ScriptedModel.script_for!(child.id, [
      {:tools,
       [{"w1", "write", %{"input" => %{"path" => "docs/evil.txt", "content" => "no\n"}}}]},
      "SYNTHETIC: tried.",
      ~s({"summary": "Tried an out-of-scope write.", "claims": [], "artifacts": [], "checks": []})
    ])

    assert {:ok, status} = step(child)
    assert status in [:waiting, :queued]

    [write_call] = ready_calls(child)
    assert {:ok, _} = Executor.execute(Invocation, write_call.id, actor: @owner)
    write_call = Ash.get!(Invocation, write_call.id, actor: @owner)
    assert %{"value" => value} = write_call.result
    assert %{"ok" => false, "error" => error} = Jason.decode!(value)
    assert error =~ "out_of_scope"
    assert error =~ "outside the mission's write scope"
    refute File.exists?(Path.join(root, "docs/evil.txt"))
  end

  test "a child run takes its root's settings for the closed view, the test command and edits, and the ExUnit form",
       %{workspace_id: workspace_id} do
    goal_item = "SYNTHETIC-LEAD-CHILD-#{System.unique_integer([:positive])}"

    exunit = %{
      "id" => "#{goal_item}/AC-exunit",
      "version" => 1,
      "wording" => "The ExUnit check passes.",
      "observe" => [
        %{
          "type" => "exunit",
          "suite" => "unit",
          "test" => "test/calc_test.exs::adds two numbers"
        }
      ]
    }

    task_test = %{
      "id" => "#{goal_item}/AC-task-test",
      "version" => 1,
      "wording" => "The task's test command passes.",
      "observe" => [%{"type" => "probe", "check" => "task-test", "command" => "make check"}]
    }

    item = item(goal_item, "make check", [task_test, exunit])
    {:ok, mission} = define_mission(item, [@coder_key])

    assert {:ok, parent} =
             Missions.start(mission, %{
               input: item.prompt,
               variables: %{"goal" => item.goal, "_harness_child_view" => "closed"},
               subject_type: "Harness.Mission.Workspace",
               subject_id: workspace_id
             })

    on_exit(fn -> cleanup(goal_item, parent.id) end)

    ScriptedModel.script_for!(parent.id, [
      {:tools,
       [
         delegate(
           "d1",
           @coder_key,
           "SYNTHETIC: make check",
           %{
             "goal" => item.goal,
             "task" => "Run make check."
           },
           @coder_tools
         )
       ]}
    ])

    assert {:ok, :waiting} = step(parent)
    call = ready_call(parent)
    assert {:ok, :dispatched} = Executor.execute(Invocation, call.id, actor: @owner)
    child = Ash.get!(Run, child_id(parent, call), actor: @owner)

    assert ClosedChildView.view_for_run_id(parent.id) == "closed"
    assert ClosedChildView.view_for_run_id(child.id) == "closed"
    assert ClosedChildView.view(child) == "closed"

    original_root = child.root_run_id
    fake_root = Ecto.UUID.generate()

    try do
      Ecto.Adapters.SQL.query!(
        Repo,
        "UPDATE runs SET root_run_id = $1 WHERE id = $2",
        [Ecto.UUID.dump!(fake_root), Ecto.UUID.dump!(child.id)]
      )

      assert ClosedChildView.view_for_run_id(child.id) == "closed"
    after
      Ecto.Adapters.SQL.query!(
        Repo,
        "UPDATE runs SET root_run_id = $1 WHERE id = $2",
        [Ecto.UUID.dump!(original_root), Ecto.UUID.dump!(child.id)]
      )
    end

    assert TaskTest.for_run(parent.id) == "make check"
    assert TaskTest.for_run(child.id) == "make check"

    assert %{
             "kind" => "exunit",
             "suite" => "unit",
             "test" => "test/calc_test.exs::adds two numbers"
           } = TaskTest.exunit_for_run(child.id)

    for {seq, path, before, after_digest} <- [
          {1, "lib/a.ex", "a-before", "a-after"},
          {2, "docs/b.ex", "b-before", "b-after"}
        ] do
      Ash.Seed.seed!(Harness.ToolCall, %{
        run_id: child.id,
        seq: seq,
        tool: "write",
        args: %{"path" => path},
        status: :ok,
        paths: [path],
        digest_before: before,
        digest_after: after_digest
      })
    end

    edits = EditSet.read(%{run_id: child.id}, {:error, "no target"})

    assert [
             %{path: "docs/b.ex", within_scope: :no},
             %{path: "lib/a.ex", within_scope: :yes}
           ] = Enum.sort_by(edits.files, & &1.path)
  end

  test "an agent omitted from admitted_agents is refused", %{workspace_id: _workspace_id} do
    goal_item = "SYNTHETIC-LEAD-ADMIT-#{System.unique_integer([:positive])}"
    item = item(goal_item, "test -f lib/hello.txt")
    {:ok, mission} = define_mission(item, [@coder_key])

    assert {:ok, parent} =
             Missions.start(mission, %{input: item.prompt, variables: %{"goal" => item.goal}})

    on_exit(fn -> cleanup(goal_item, parent.id) end)

    ScriptedModel.script_for!(parent.id, [
      {:tools,
       [
         delegate(
           "d1",
           @reviewer_key,
           "SYNTHETIC: not admitted",
           %{
             "goal" => item.goal,
             "change_summary" => "The change."
           },
           @reviewer_tools
         )
       ]}
    ])

    assert {:ok, :waiting} = step(parent)
    call = ready_call(parent)
    assert {:ok, :failed} = Executor.execute(Invocation, call.id, actor: @owner)
    assert Ash.get!(Invocation, call.id, actor: @owner).status in [:failed, :rejected]
    assert children_of(parent) == []
  end

  # --- helpers -----------------------------------------------------------------------------

  defp item(goal_item, command, extra_criteria \\ []) do
    criterion = %{
      "id" => "#{goal_item}/AC-file",
      "version" => 1,
      "wording" => "lib/hello.txt exists and says hello.",
      "observe" => [
        %{"type" => "probe", "check" => "file-check", "command" => command}
      ]
    }

    %{
      goal_item: goal_item,
      goal_version: 1,
      goal: "Add lib/hello.txt, review it and verify it.",
      prompt: "SYNTHETIC: lead the coder, reviewer and verifier to add lib/hello.txt.",
      criteria: [criterion | extra_criteria],
      criteria_lock: Catalogue.criteria_lock([criterion | extra_criteria]),
      write_scope: %{"paths" => ["lib/**"]},
      max_prompt_tokens: 200_000,
      max_output_tokens: 60_000,
      max_tool_calls: 120,
      deadline: 600
    }
  end

  defp define_mission(item, delegate_to \\ [@coder_key, @reviewer_key, @verifier_key]) do
    Missions.define_and_approve_item(item,
      agent: "harness.role.lead",
      delegate_to: delegate_to
    )
  end

  defp step(run), do: Stepper.step(Run, run.id, actor: @owner)

  defp calls(run) do
    run_id = run.id

    Invocation
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.Query.sort(step_seq: :asc)
    |> Ash.read!(actor: @owner)
  end

  defp ready_calls(run), do: Enum.filter(calls(run), &(&1.status == :ready))

  defp ready_call(run), do: run |> calls() |> Enum.find(&(&1.status == :ready))

  defp child_id(parent, call) do
    id = parent.id

    Run
    |> Ash.Query.filter(parent_run_id == ^id and delegated_by_id == ^call.id)
    |> Ash.read_one!(actor: @owner)
    |> Map.fetch!(:id)
  end

  defp children_of(parent) do
    id = parent.id
    Run |> Ash.Query.filter(parent_run_id == ^id) |> Ash.read!(actor: @owner)
  end

  defp tree(root_id) do
    Run
    |> Ash.Query.filter(root_run_id == ^root_id)
    |> Ash.read!(actor: @owner)
    |> Enum.map(& &1.id)
  end

  defp complete_child(child, max) do
    Enum.reduce_while(1..max, :running, fn _, _ ->
      case step(child) do
        {:ok, :completed} ->
          {:halt, :completed}

        {:ok, status} when status in [:queued, :waiting] ->
          for call <- ready_calls(child) do
            assert {:ok, _} = Executor.execute(Invocation, call.id, actor: @owner)
          end

          {:cont, :running}

        {:ok, :failed} ->
          failed = Ash.get!(Run, child.id, actor: @owner)
          raise "child failed: #{inspect({failed.failure_class, failed.error_code})}"

        other ->
          raise "unexpected child step: #{inspect(other)}"
      end
    end)
  end

  defp complete_parent(parent, max) do
    Enum.reduce_while(1..max, :running, fn _, _ ->
      case step(parent) do
        {:ok, :completed} ->
          {:halt, :completed}

        {:ok, :failed} ->
          failed = Ash.get!(Run, parent.id, actor: @owner)

          raise "parent failed: #{inspect({failed.failure_class, failed.error_code, failed.verdict})}"

        {:ok, status} when status in [:queued, :waiting] ->
          for call <- ready_calls(parent) do
            assert {:ok, _} = Executor.execute(Invocation, call.id, actor: @owner)
          end

          {:cont, :running}

        other ->
          run = Ash.get!(Run, parent.id, actor: @owner)

          raise "unexpected parent step: #{inspect(other)} state=#{inspect({run.status, run.blocked_on, run.needs_step, run.verdict})}"
      end
    end)
  end

  defp delegate(id, key, task, variables, tools) do
    {id, "delegate",
     %{
       "input" => %{
         "agent" => key,
         "task" => task,
         "tools" => tools,
         "variables" => variables
       }
     }}
  end

  defp cleanup(goal_item, root_id) do
    ids =
      ([root_id] ++ tree(root_id))
      |> Enum.uniq()
      |> Enum.map(&Ecto.UUID.dump!/1)

    for sql <- [
          "DELETE FROM tool_calls WHERE run_id = ANY($1)",
          "DELETE FROM invocations WHERE run_id = ANY($1)",
          "DELETE FROM agent_steps WHERE run_id = ANY($1)",
          "DELETE FROM runs WHERE id = ANY($1)"
        ],
        do: Repo.query!(sql, [ids])

    Repo.query!("DELETE FROM agent_missions WHERE goal_item = $1", [goal_item])
  end
end
