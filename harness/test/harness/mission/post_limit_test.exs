defmodule Harness.Mission.PostLimitTest do
  use ExUnit.Case, async: false

  require Ash.Query

  alias AshAgent.Run.Stepper
  alias Harness.Drive
  alias Harness.Execution.{AgentVersion, Evidence, Identity, Invocation, Run}
  alias Harness.Mission.PostLimit
  alias Harness.Repo
  alias Harness.TestSupport.ScriptedModel

  @owner Identity.owner_actor()

  @calc_fixed """
  defmodule Calc do
    def add(a, b), do: a + b
  end
  """

  @calc_buggy """
  defmodule Calc do
    def add(a, b), do: a - b
  end
  """

  @test_file """
  defmodule CalcTest do
    use ExUnit.Case

    test "adds two numbers" do
      assert Calc.add(2, 3) == 5
    end
  end
  """

  @task """
  ---
  title: Fix Calc.add
  scope:
  - lib/**
  exunit:
    suite: unit
    test: test/calc_test.exs::adds two numbers
  ---
  Fix Calc.add so it returns the sum.
  """

  setup do
    {:ok, _} = Application.ensure_all_started(:harness)

    unless table?("agent_missions") do
      raise "harness test database is not migrated (agent_missions missing)"
    end

    runtime = Application.get_env(:harness, Harness.AgentRuntime, [])
    done = Application.get_env(:harness, Harness.Mission.DoneCondition)

    Application.put_env(
      :harness,
      Harness.AgentRuntime,
      runtime
      |> Keyword.put(:req_llm, ScriptedModel)
      |> Keyword.put_new(:model, "openai:gpt-4o-mini")
    )

    Application.put_env(:harness, Harness.Mission.DoneCondition,
      checks: fn _worktree, _specs -> [] end
    )

    repo = git_repo!()
    worktrees = Harness.TestTmp.dir("post-limit-worktrees")
    System.put_env("HARNESS_DRIVE_WORKTREES", worktrees)
    key = "post-limit-#{System.unique_integer([:positive])}"
    version = publish!(key)

    on_exit(fn ->
      System.delete_env("HARNESS_DRIVE_WORKTREES")
      Application.put_env(:harness, Harness.AgentRuntime, runtime)

      if done,
        do: Application.put_env(:harness, Harness.Mission.DoneCondition, done),
        else: Application.delete_env(:harness, Harness.Mission.DoneCondition)

      cleanup(version.id)
      File.rm_rf!(repo)
      File.rm_rf!(worktrees)
    end)

    %{repo: repo, key: key, worktrees: worktrees}
  end

  test "latest/1 keeps the deciding row when a later post_limit row exists" do
    run_id = Ecto.UUID.generate()

    on_exit(fn ->
      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM evidence WHERE run_id = $1", [
        Ecto.UUID.dump!(run_id)
      ])
    end)

    run = %{id: run_id, mission_id: nil}
    deciding = [%{"id" => "task-exunit", "kind" => "test", "exit" => 0}]

    post_limit = [
      %{"id" => "task-exunit", "kind" => "test", "exit" => 0, "source" => "post_limit"}
    ]

    assert :ok = Harness.Mission.Evidence.record(run, deciding, nil)
    Process.sleep(5)
    assert :ok = Harness.Mission.Evidence.record(run, post_limit, nil)

    latest = Harness.Mission.Evidence.latest(run_id)
    post = Harness.Mission.Evidence.post_limit(run_id)

    assert latest.checks == deciding
    assert post.checks == post_limit
    refute latest.id == post.id
    assert {:ok, [^post]} = Harness.Mission.Evidence.post_limit_rows(run_id)
  end

  test "only the tool-call limit triggers the pass" do
    assert :skip =
             PostLimit.maybe_record(%{
               id: "x",
               status: :waiting,
               blocked_on: :limit,
               error_code: "max_steps"
             })

    assert :skip =
             PostLimit.maybe_record(%{
               id: "x",
               status: :waiting,
               blocked_on: :budget,
               error_code: "token_budget"
             })

    assert :skip = PostLimit.maybe_record(%{id: "x", status: :completed})
  end

  test "a passing post-limit check records source post_limit and the run stays unacceptable",
       %{repo: repo, key: key, worktrees: wts} do
    run_id = parked_on_tool_limit!(repo, key, wts)

    row = wait_for_post_limit!(run_id)
    [check] = Enum.filter(row.checks, &(&1["source"] == "post_limit"))

    assert check["id"] == "task-exunit"
    assert check["kind"] == "test"
    assert check["exit"] == 0
    assert check["results"]["format"] == 1

    assert Enum.any?(
             check["results"]["checks"],
             &(&1["name"] == "adds two numbers" and &1["status"] == "passed")
           )

    run = Ash.get!(Run, run_id, actor: @owner)
    assert run.status == :waiting
    assert run.blocked_on == :limit
    assert run.verdict == nil

    assert {:ok, %{digest: digest}} = Drive.diff(run_id)
    assert {:error, _} = Drive.decide(run_id, :accept, digest: digest, actor: @owner)
    assert {:error, _} = Drive.land(run_id, task: @task)
    assert git!(repo, ["show", "main:lib/calc.ex"]) =~ "a - b"
  end

  test "a requeue that parks again does not run the post-limit check twice",
       %{repo: repo, key: key, worktrees: wts} do
    run_id = parked_on_tool_limit!(repo, key, wts)
    _first = wait_for_post_limit!(run_id)

    assert length(post_limit_rows(run_id)) == 1

    run = Ash.get!(Run, run_id, actor: @owner)

    {:ok, requeued} =
      run
      |> Ash.Changeset.for_update(:extend_envelope, %{tool_calls: 1}, actor: @owner)
      |> Ash.update()

    assert requeued.status == :queued

    ScriptedModel.script!([{:tools, [{"c2", "glob", %{"pattern" => "lib/*"}}]}])
    assert {:ok, status} = Stepper.step(Run, run_id, actor: @owner)
    assert status in [:waiting, :queued]
    execute_ready!(run_id)

    assert {:ok, :waiting} = Stepper.step(Run, run_id, actor: @owner)
    parked = Ash.get!(Run, run_id, actor: @owner)
    assert parked.status == :waiting and parked.blocked_on == :limit

    assert :skip = PostLimit.maybe_record(parked)
    assert length(post_limit_rows(run_id)) == 1
    _ = wait_for_post_limit!(run_id)
    assert length(post_limit_rows(run_id)) == 1
  end

  defp parked_on_tool_limit!(repo, key, wts) do
    ScriptedModel.script!([{:tools, [{"c1", "glob", %{"pattern" => "lib/*"}}]}])

    assert {:ok, %{run_id: run_id}} =
             Drive.submit(@task,
               repo: repo,
               agent: key,
               key: key,
               envelope: [max_tool_calls: 1]
             )

    File.write!(Path.join([wts, key, "lib/calc.ex"]), @calc_fixed)

    assert {:ok, status} = Stepper.step(Run, run_id, actor: @owner)
    assert status in [:waiting, :queued]
    execute_ready!(run_id)

    assert {:ok, :waiting} = Stepper.step(Run, run_id, actor: @owner)
    parked = Ash.get!(Run, run_id, actor: @owner)
    assert parked.status == :waiting
    assert parked.blocked_on == :limit
    assert parked.error_code == "envelope_tool_calls"

    run_id
  end

  defp post_limit_rows(run_id) do
    Evidence
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.read!(authorize?: false)
    |> Enum.filter(fn row ->
      Enum.any?(row.checks || [], &(&1["source"] == "post_limit"))
    end)
  end

  defp wait_for_post_limit!(run_id, tries \\ 100) do
    case post_limit_rows(run_id) do
      [row | _] ->
        row

      [] when tries > 0 ->
        Process.sleep(50)
        wait_for_post_limit!(run_id, tries - 1)

      [] ->
        flunk("no post_limit evidence row was recorded for #{run_id}")
    end
  end

  defp execute_ready!(run_id) do
    Invocation
    |> Ash.Query.filter(run_id == ^run_id and status == :ready)
    |> Ash.read!(actor: @owner)
    |> Enum.each(&AshAgent.Invocation.Executor.execute(Invocation, &1.id, actor: @owner))
  end

  defp git_repo! do
    dir = Harness.TestTmp.dir("post-limit-repo")
    File.mkdir_p!(Path.join(dir, "lib"))
    File.mkdir_p!(Path.join(dir, "test"))

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule CalcPostLimit.MixProject do
      use Mix.Project

      def project do
        [app: :calc_post_limit, version: "0.1.0", elixir: "~> 1.18", deps: []]
      end
    end
    """)

    File.write!(Path.join(dir, "lib/calc.ex"), @calc_buggy)
    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")
    File.write!(Path.join(dir, "test/calc_test.exs"), @test_file)

    for args <- [
          ["init", "-q", "-b", "main"],
          ["add", "."],
          ["-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", "base"]
        ] do
      {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    end

    dir
  end

  defp publish!(key) do
    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: key,
          instructions: "SYNTHETIC: do the task.",
          model_profile: "default",
          toolset: [%{"target" => "Harness.ToolCall.kit_glob"}],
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

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    String.trim(out)
  end

  defp table?(name) do
    case Ecto.Adapters.SQL.query(Repo, "SELECT to_regclass($1)::text", [name]) do
      {:ok, %{rows: [[found]]}} -> found != nil
      _ -> false
    end
  end

  defp cleanup(version_id) do
    id = Ecto.UUID.dump!(version_id)

    for sql <- [
          "DELETE FROM evidence WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM tool_calls WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM invocations WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM workspaces WHERE id IN (SELECT subject_id::uuid FROM runs WHERE agent_version_id = $1 AND subject_type = 'Harness.Mission.Workspace')",
          "DELETE FROM runs WHERE agent_version_id = $1",
          "DELETE FROM agent_missions WHERE agent_version_id = $1",
          "DELETE FROM agent_versions WHERE id = $1"
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [id])
    end
  end
end
