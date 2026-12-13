defmodule Harness.Intent.ObservationTest do
  @moduledoc """
  The S2 observation compiler's contract: the referent extractors are pure,
  a referent compiles to exactly one kit query or is uncompilable with a
  reason, the note is capped and provenance-stamped, and the record carries
  the compiler version.
  """
  use ExUnit.Case, async: true

  alias Harness.Intent.Observation
  alias Harness.Intent.Record

  @declared %{
    ticket: "fix the hand-check in harness/lib/harness/note.ex and update README.md",
    goal: "keep harness/lib/harness/intent/observation.ex pure",
    files: [
      "harness/lib/harness/note.ex",
      "README.md",
      "harness/lib/harness/intent/observation.ex",
      "harness/lib/harness/intent/record.ex"
    ]
  }

  # --- the compiler (pure) ----------------------------------------------------

  describe "extract/1" do
    test "the same declared inputs yield the same referents, in a stable order" do
      a = Observation.extract(@declared)
      b = Observation.extract(@declared)

      assert a == b

      assert a == [
               %{token: "README.md", source: :ticket, kind: :path},
               %{token: "harness/lib/harness/intent/observation.ex", source: :goal, kind: :path},
               %{token: "harness/lib/harness/note.ex", source: :ticket, kind: :path}
             ]
    end

    test "absent or empty inputs extract nothing" do
      assert Observation.extract(%{ticket: nil, goal: nil, files: []}) == []
      assert Observation.extract(%{}) == []
      assert Observation.extract(nil) == []
    end
  end

  describe "compile/1" do
    test "a verbatim index path compiles to exactly one read" do
      result = Observation.compile(@declared)

      assert [%{token: "README.md", path: "README.md", query: {"read", %{"path" => "README.md"}}}] =
               Enum.filter(result.compiled, &(&1.token == "README.md"))
    end

    test "an unambiguous suffix compiles to exactly one read of the full path" do
      result = Observation.compile(@declared)

      assert [
               %{
                 path: "harness/lib/harness/note.ex",
                 query: {"read", %{"path" => "harness/lib/harness/note.ex"}}
               }
             ] =
               Enum.filter(result.compiled, &(&1.token == "harness/lib/harness/note.ex"))
    end

    test "the same declared inputs compile identically (purity)" do
      assert Observation.compile(@declared) == Observation.compile(@declared)
    end

    test "an absent token is uncompilable with a reason, never guessed" do
      result = Observation.compile(%{ticket: "touch missing.ex", files: ["a.ex"]})

      assert result.compiled == []

      assert [%{token: "missing.ex", reason: "not in the declared file index"}] =
               result.uncompilable
    end

    test "an ambiguous token is uncompilable with a counting reason" do
      result =
        Observation.compile(%{
          ticket: "read note.ex",
          files: ["harness/lib/one/note.ex", "harness/lib/two/note.ex"]
        })

      assert result.compiled == []
      assert [%{reason: "2 declared files end in \"note.ex\""}] = result.uncompilable
    end

    test "a module reference compiles through the file-naming convention (obs_v2)" do
      result =
        Observation.compile(%{
          ticket: "extend `Harness.Daemons.Pool` to cap its listeners",
          files: ["harness/lib/harness/daemons/pool.ex", "harness/lib/harness/note.ex"]
        })

      assert [%{token: "Harness.Daemons.Pool", path: "harness/lib/harness/daemons/pool.ex"}] =
               result.compiled

      assert [] == result.uncompilable
    end

    test "a module with no declared file is uncompilable, never guessed" do
      result =
        Observation.compile(%{
          ticket: "check `Ash.ForbiddenField` behaviour",
          files: ["harness/lib/harness/note.ex"]
        })

      assert result.compiled == []

      assert [%{reason: reason}] = result.uncompilable
      assert reason =~ "no declared file matches the module name's file convention"
    end

    test "an ambiguous module stem is uncompilable with a counting reason" do
      result =
        Observation.compile(%{
          ticket: "compare `Harness.Note` shapes",
          files: ["harness/lib/one/note.ex", "harness/lib/two/note.ex"]
        })

      assert result.compiled == []
      assert [%{reason: reason}] = result.uncompilable
      assert reason =~ "2 declared files match the module name's file convention"
    end

    test "a dotted path is a path referent, not a module referent" do
      result = Observation.compile(@declared)

      assert Enum.any?(result.compiled, &(&1.path == "harness/lib/harness/note.ex"))
      assert [] == result.uncompilable
    end

    test "every compiled referent carries exactly one query" do
      result = Observation.compile(@declared)

      assert Enum.all?(result.compiled, fn %{query: {tool, args}} ->
               tool == "read" and map_size(args) == 1 and is_binary(args["path"])
             end)
    end
  end

  describe "query_string/1" do
    test "the compiled kit query's canonical string" do
      assert Observation.query_string({"read", %{"path" => "harness/lib/harness/note.ex"}}) ==
               "read path=harness/lib/harness/note.ex"
    end
  end

  describe "note/1" do
    defp answer(path, content, extra \\ %{}) do
      Map.merge(
        %{
          token: Path.basename(path),
          source: :ticket,
          path: path,
          query: {"read", %{"path" => path}},
          content: content,
          total_lines: 12,
          digest: "sha256:deadbeef"
        },
        extra
      )
    end

    test "the note is provenance-stamped per answer" do
      note = Observation.note([answer("harness/lib/harness/note.ex", "line one\nline two")])

      assert note =~ "[observation intent #{Observation.version()}]"
      assert note =~ "read path=harness/lib/harness/note.ex"
      assert note =~ "referent \"note.ex\" (ticket)"
      assert note =~ "kit digest sha256:deadbeef"
      assert note =~ "12 lines"
      assert note =~ "a proposal, never enforced"
    end

    test "the note caps the answer count" do
      answers = for i <- 1..5, do: answer("f#{i}.ex", "content #{i}")
      note = Observation.note(answers)

      assert note =~ "f1.ex"
      assert note =~ "f3.ex"
      refute note =~ "f4.ex"
      assert Observation.caps().answers == 3
    end

    test "the note caps each answer's content" do
      long = String.duplicate("x", 5000)
      note = Observation.note([answer("long.ex", long)])

      assert byte_size(note) < 5000
      assert Observation.caps().answer_chars == 800
    end

    test "an empty answer list proposes nothing" do
      assert Observation.note([]) == nil
      assert Observation.note(nil) == nil
    end
  end

  describe "the observation.compile record" do
    test "the decision point is in the record's vocabulary, with the compiler version" do
      assert "observation.compile" in Record.decision_points()

      record =
        Record.build(%{
          run_id: "r1",
          decision_point: "observation.compile",
          mechanism: "read path=README.md",
          kind: "observation",
          subject: "README.md",
          outcome: "ok",
          compiler_version: Observation.version()
        })

      assert record.kind == :observation
      assert record.compiler_version == Observation.version()
      assert record.mechanism == "read path=README.md"

      # The compiler version is producer metadata, not decision content: two
      # evaluations of one decision agree in digest regardless of it.
      without =
        Record.build(%{
          run_id: "r1",
          decision_point: "observation.compile",
          mechanism: "read path=README.md",
          kind: "observation",
          subject: "README.md",
          outcome: "ok"
        })

      assert record.digest == without.digest
    end

    test "the version round-trips through the journal line" do
      record =
        Record.build(%{
          run_id: "r1",
          seq: 3,
          decision_point: "observation.compile",
          mechanism: nil,
          kind: "observation",
          subject: "ghost.ex",
          outcome: "error",
          compiler_version: Observation.version()
        })

      parsed = record |> Record.line() |> Record.from_line()

      assert parsed.compiler_version == Observation.version()
      assert parsed.decision_point == "observation.compile"
      assert parsed.outcome == :error
      assert parsed.seq == 3
    end
  end

  describe "propose/1 without a mission" do
    test "a run with no mission proposes nothing" do
      assert Observation.propose(nil) == :none
      assert Observation.propose(%{id: "r1"}) == :none
      assert Observation.propose(%{mission_id: "00000000-0000-0000-0000-000000000000"}) == :none
    end
  end
end

defmodule Harness.Intent.ObservationProposeTest do
  @moduledoc """
  The proposal path at the pre-model seam: a real mission and workspace, the
  note appended once, and no model call — the stub raises if anything in the
  plane reaches the model.
  """
  use ExUnit.Case, async: false

  alias Harness.Intent.Observation
  alias Harness.Intent.ObservationProposeTest.CountingModel

  # Counts the model calls the plane would have added: the stub only counts
  # (and raises) if something calls it. Nothing in the plane does.
  defmodule CountingModel do
    use Agent

    def start! do
      case Process.whereis(__MODULE__) do
        nil -> {:ok, _} = Agent.start(fn -> 0 end, name: __MODULE__)
        _pid -> Agent.update(__MODULE__, fn _ -> 0 end)
      end

      :ok
    end

    def calls, do: Agent.get(__MODULE__, & &1)

    def stream_text(_model, _messages, _opts) do
      Agent.update(__MODULE__, &(&1 + 1))
      raise "the observation plane must not reach the model"
    end
  end

  setup do
    {:ok, _} = Application.ensure_all_started(:harness)
    CountingModel.start!()

    # The mission row is committed and the key is unique in the table. A counter
    # (`System.unique_integer`) restarts in every VM, so a second `mix test` on the same
    # database (an agent's reruns, the evaluator's suite) drew an old row's key: the
    # "has already been taken" suite flake.

    previous_intent = Application.get_env(:harness, :observation_intent, false)
    runtime = Application.get_env(:harness, Harness.AgentRuntime, [])

    Application.put_env(:harness, :observation_intent, true)

    Application.put_env(
      :harness,
      Harness.AgentRuntime,
      Keyword.put(runtime, :req_llm, CountingModel)
    )

    on_exit(fn ->
      Application.put_env(:harness, :observation_intent, previous_intent)
      Application.put_env(:harness, Harness.AgentRuntime, runtime)
    end)

    root = Harness.TestTmp.setup_dir("observation-intent")
    File.mkdir_p!(Path.join(root, "harness/lib"))
    File.write!(Path.join(root, "harness/lib/note.ex"), "defmodule Note do\nend\n")
    File.write!(Path.join(root, "README.md"), "# the worktree\n")

    {:ok, version} = publish_version!()

    {:ok, workspace} =
      Ash.create(Harness.Mission.Workspace, %{path: root}, action: :provision, authorize?: false)

    {:ok, mission} =
      Ash.create(
        Harness.Execution.Mission,
        %{
          mission_key: "obs-intent-#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}",
          goal_item: "m1-ash-bench/r2-objections",
          goal_version: 1,
          criteria: [%{"id" => "X-AC-1", "observe" => []}],
          criteria_lock: "lock",
          write_scope: %{},
          agent_key: "obs-intent-test",
          agent_version_id: version.id,
          subject_type: "Harness.Mission.Workspace",
          subject_id: workspace.id
        },
        action: :define,
        authorize?: false
      )

    run = %{
      id: "obs-intent-run-#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}",
      mission_id: mission.id,
      subject_type: "Harness.Mission.Workspace",
      subject_id: workspace.id,
      input: "read harness/lib/note.ex and update README.md"
    }

    %{run: run, root: root}
  end

  test "the compiled answers are proposed through the kit, exactly once per run", %{run: run} do
    assert {:ok, note} = Observation.propose(run)
    assert note =~ "read path=harness/lib/note.ex"
    assert note =~ "defmodule Note do"
    assert note =~ "referent \"harness/lib/note.ex\" (ticket)"
  end

  test "the first model call carries the note, and the model is never called", %{run: run} do
    msgs = [%{role: :user, content: run.input}]

    assert {:ok, prepared} = Harness.AgentRuntime.prepare_messages(run, msgs)
    assert CountingModel.calls() == 0

    assert [%{role: :user} = note] =
             Enum.filter(prepared -- msgs, &(text_of(&1) =~ "observation intent"))

    assert text_of(note) =~ "<steering>"
    assert text_of(note) =~ "read path=harness/lib/note.ex"
    assert text_of(note) =~ "defmodule Note do"
  end

  test "a later call proposes nothing (once per run), and the model is never called", %{run: run} do
    msgs = [
      %{role: :user, content: run.input},
      %{role: :assistant, content: "on it"},
      %{role: :tool, tool_call_id: "c1", content: [%{text: "ok"}]}
    ]

    assert {:ok, prepared} = Harness.AgentRuntime.prepare_messages(run, msgs)
    assert prepared == msgs
    assert CountingModel.calls() == 0
  end

  test "the flag off proposes nothing", %{run: run} do
    Application.put_env(:harness, :observation_intent, false)
    msgs = [%{role: :user, content: run.input}]

    assert {:ok, prepared} = Harness.AgentRuntime.prepare_messages(run, msgs)
    assert prepared == msgs
    assert CountingModel.calls() == 0
  end

  defp text_of(%{content: content}) when is_binary(content), do: content

  defp text_of(%{content: parts}) when is_list(parts),
    do: Enum.map_join(parts, "", fn %{text: t} -> t end)

  defp publish_version! do
    Ash.create(
      Harness.Execution.AgentVersion,
      %{
        key: "obs-intent-test",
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
      actor: Harness.Execution.Identity.owner_actor()
    )
  end
end
