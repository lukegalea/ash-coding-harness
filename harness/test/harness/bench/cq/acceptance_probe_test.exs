defmodule Harness.Bench.Cq.AcceptanceProbeTest do
  @moduledoc """
  Probe: does `ash_acceptance`, at the vendored pin, carry what a CQ template
  needs? Three questions, each answered yes or no by a test below.

  1. **Metadata on a criterion.** Yes for an agent-run criterion
     (`AshAcceptance.AgentRun.Criterion`, data): a key it does not read (`"cq"`)
     is accepted, ignored by the verdict, and covered by `Criterion.hash/1`, so
     the lock protects it. No for a spec-module criterion (`AshAcceptance.Dsl`):
     its options are closed and an unknown one fails compilation.
  2. **A template locked by hash.** Yes through the `AshAcceptance.Lock` API
     over agent-run criteria: an edit at the same version is refused. No
     through `mix ash_acceptance.lock`, which reads spec modules only.
  3. **A second acceptance root.** Yes: a lock is read from any root
     (`Lock.read/1`), and a spec module compiled at run time from a file outside
     this project is declared and locked there, with an id declared in both
     refused.
  """

  use ExUnit.Case, async: true

  alias AshAcceptance.{AgentRun, Compile, Lock, Specs}
  alias AshAcceptance.AgentRun.Criterion

  @tree %{commit: String.duplicate("a", 40), id: String.duplicate("b", 40)}

  defp cq_criterion(meta \\ %{}) do
    %{
      "id" => "cq/probe/open-notices-as-of",
      "version" => 1,
      "item" => "cq/probe",
      "risk" => "medium",
      "wording" => "How many notices were open at {instant}?",
      "observe" => [%{"type" => "probe", "check" => "cq-open-notices-as-of"}],
      "cq" =>
        Map.merge(
          %{
            "archetype" => "as_of_count",
            "answer_type" => "count",
            "rule" => "Sent at or before the instant and not resolved at or before it.",
            "split" => "held_out",
            "key_sha256" => String.duplicate("c", 64)
          },
          meta
        )
    }
  end

  defp run(checks) do
    AgentRun.new!(%{
      "id" => "run-1",
      "agent" => "asker",
      "status" => "completed",
      "tree" => %{"commit" => @tree.commit, "id" => @tree.id},
      "answer" => %{"value" => 4},
      "checks" => checks
    })
  end

  defp probe(exit), do: %{"id" => "cq-open-notices-as-of", "kind" => "probe", "exit" => exit}

  defp declared(criteria) do
    Map.new(criteria, fn c ->
      {c["id"], %{ir: %{"version" => c["version"]}, hash: Criterion.hash(c), retired: nil}}
    end)
  end

  defp spec_source(module, wording) do
    """
    defmodule #{module} do
      use AshAcceptance.Spec,
        surfaces: Harness.Bench.Cq.ProbeHosts.Surfaces,
        personas: Harness.Bench.Cq.ProbeHosts.Personas,
        world: Harness.Bench.Cq.ProbeHosts.World

      item "CQ-SEALED" do
        title "Sealed questions"
      end

      criterion :open_notices do
        id "CQ-SEALED/AC-1"
        risk :medium
        wording given: "notices are recorded", when: "#{wording}", then: "the count is the key's"
        check suite: :script, test: "cq-open-notices-held"
      end
    end
    """
  end

  # Compiles `source` from a file under `root`; returns `module` (the one the caller names).
  defp compile_in(root, name, source, module \\ nil) do
    path = Path.join([root, "specs", name])
    File.write!(path, source)
    compiled = path |> Code.compile_file() |> Enum.map(&elem(&1, 0))
    if module, do: true = Module.concat([module]) in compiled
    module && Module.concat([module])
  end

  defp compile_hosts(root) do
    unless Code.ensure_loaded?(Harness.Bench.Cq.ProbeHosts.World) do
      compile_in(root, "hosts.exs", """
      defmodule Harness.Bench.Cq.ProbeHosts.Surfaces do
        @behaviour AshJourneys.SurfaceRegistry
        @impl true
        def surface(_id), do: nil
      end

      defmodule Harness.Bench.Cq.ProbeHosts.Personas do
        @behaviour AshJourneys.Persona
        @impl true
        def actor(_role, name, bindings), do: Map.fetch(bindings, name)
        @impl true
        def roles, do: []
      end

      defmodule Harness.Bench.Cq.ProbeHosts.World do
        @behaviour AshJourneys.World
        @impl true
        def seed(_world, _opts), do: {:ok, %{}}
        @impl true
        def pin_timestamps(_bindings, _clock, _pins), do: :ok
        @impl true
        def fixtures, do: []
      end
      """)
    end
  end

  describe "1. metadata on a criterion" do
    test "no: metadata never stands in for an observation" do
      no_observe = Map.delete(cq_criterion(), "observe")

      assert ["cq/probe/open-notices-as-of: needs at least one observation"] =
               Criterion.problems(no_observe)

      unknown_type = %{cq_criterion() | "observe" => [%{"type" => "answer_matches"}]}
      assert [msg] = Criterion.problems(unknown_type)
      assert msg =~ "is not an agent-run observation"
    end

    test "no: a probe that did not run, or exited non-zero, never reads as met" do
      assert %{"verdict" => "insufficient"} = Criterion.verdict(cq_criterion(), [run([])])
      assert %{"verdict" => "insufficient"} = Criterion.verdict(cq_criterion(), [])
      assert %{"verdict" => "not_met"} = Criterion.verdict(cq_criterion(), [run([probe(1)])])
    end

    test "no: a spec-module criterion's options are closed" do
      source = """
      defmodule Harness.Bench.Cq.ProbeClosedSpec do
        use AshAcceptance.Spec, surfaces: Harness.Bench.Cq.ProbeNoSurfaces

        item "CQ-1" do
          title "A question"
        end

        criterion :open_notices do
          id "CQ-1/AC-1"
          risk :medium
          archetype :as_of_count
          wording given: "notices", when: "asked", then: "counted"
          check suite: :script, test: "cq-open-notices-as-of"
        end
      end
      """

      log =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          assert_raise CompileError, fn -> Code.compile_string(source) end
        end)

      assert log =~ "undefined function archetype/1"
    end

    test "yes: an agent-run criterion carries it, its probe decides, and its hash covers it" do
      c = cq_criterion()
      assert Criterion.problems(c) == []
      assert %{"verdict" => "met"} = Criterion.verdict(c, [run([probe(0)])])

      base = Criterion.hash(c)

      for {field, value} <- [
            {"archetype", "count"},
            {"rule", "Sent before the instant."},
            {"split", "dev"},
            {"key_sha256", String.duplicate("d", 64)}
          ] do
        refute Criterion.hash(cq_criterion(%{field => value})) == base, field
      end

      assert {:ok, candidate} =
               Compile.run(%{}, %{}, [], tree: @tree, agent: [c], agent_runs: [run([probe(0)])])

      assert [%{"id" => "cq/probe/open-notices-as-of", "hash" => ^base, "verdict" => "met"}] =
               candidate.criteria
    end
  end

  describe "2. a template locked by hash" do
    test "no: an edit at the same version is refused, a lower version too" do
      locked = Lock.update(%{}, declared([cq_criterion()])) |> elem(1)

      edited = cq_criterion(%{"rule" => "Sent before the instant."})
      status = Lock.check(locked, declared([edited]))
      assert [{"cq/probe/open-notices-as-of", why}] = Lock.refused(status)
      assert why =~ "changed at version 1"
      assert {:error, [_]} = Lock.update(locked, declared([edited]))

      bumped = Lock.update(locked, declared([%{edited | "version" => 2}])) |> elem(1)
      assert [{_, why}] = Lock.refused(Lock.check(bumped, declared([cq_criterion()])))
      assert why =~ "below the locked version 2"
    end

    test "no: mix ash_acceptance.lock reads spec modules only, not criterion data" do
      assert {:error, [msg]} = Specs.declared([Harness.Bench.Cq.AcceptanceProbeTest])
      assert msg =~ "does not use AshAcceptance.Spec"
    end

    test "yes: the same template at the same version is current, a bump is recorded" do
      locked = Lock.update(%{}, declared([cq_criterion()])) |> elem(1)
      assert Lock.current?(Lock.check(locked, declared([cq_criterion()])))

      bumped = cq_criterion(%{"rule" => "Sent before the instant."}) |> Map.put("version", 2)
      assert %{bumped: ["cq/probe/open-notices-as-of"]} = Lock.check(locked, declared([bumped]))
    end
  end

  describe "3. a second acceptance root" do
    setup do
      root = Harness.TestTmp.setup_dir("cq-second-root")
      File.mkdir_p!(Path.join(root, "specs"))
      %{root: root}
    end

    test "no: an id declared by a spec in each root is refused, and an edit at the same version",
         %{root: root} do
      compile_hosts(root)

      v1 =
        compile_in(
          root,
          "v1.exs",
          spec_source("Harness.Bench.Cq.ProbeSealedV1", "the asker is asked"),
          "Harness.Bench.Cq.ProbeSealedV1"
        )

      {:ok, declared} = Specs.declared([v1])
      {:ok, lock} = Lock.update(%{}, declared)
      Lock.write(root, lock)

      edited =
        compile_in(
          root,
          "edited.exs",
          spec_source("Harness.Bench.Cq.ProbeSealedEdited", "it is asked again"),
          "Harness.Bench.Cq.ProbeSealedEdited"
        )

      assert {:error, [msg]} = Specs.declared([v1, edited])
      assert msg =~ "an id is never reused"

      {:ok, edited_declared} = Specs.declared([edited])
      {:ok, read} = Lock.read(root)
      assert [{"CQ-SEALED/AC-1", why}] = Lock.refused(Lock.check(read, edited_declared))
      assert why =~ "changed at version 1"
    end

    test "yes: a spec compiled from a file outside this project is declared and locked in its own root",
         %{root: root} do
      compile_hosts(root)

      module =
        compile_in(
          root,
          "sealed.exs",
          spec_source("Harness.Bench.Cq.ProbeSealedOwn", "the asker is asked"),
          "Harness.Bench.Cq.ProbeSealedOwn"
        )

      assert {:ok, %{"CQ-SEALED/AC-1" => %{hash: hash}} = declared} = Specs.declared([module])
      {:ok, lock} = Lock.update(%{}, declared)
      Lock.write(root, lock)

      assert Lock.path(root) == Path.join([root, "priv", "acceptance", "acceptance.lock.json"])
      assert {:ok, %{"CQ-SEALED/AC-1" => %{hash: ^hash}}} = Lock.read(root)
      assert Lock.current?(Lock.check(elem(Lock.read(root), 1), declared))
      refute Lock.path(root) == Lock.path(File.cwd!())
    end
  end
end
