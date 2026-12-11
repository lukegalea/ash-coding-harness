defmodule Harness.Induction.LawsTest do
  use ExUnit.Case, async: true

  alias Harness.Induction.{Laws, Record}
  alias Harness.Induction.Laws.{Scorer, Space}

  @planted_line %{kind: :line, all: ["Repo.query!"], none: ["Allowlist.check"], window: nil}
  @planted_mount %{kind: :mount, all: ["Repo.query!"], none: [], window: nil}
  @planted_window %{kind: :window, all: ["Repo.query!"], none: ["Config.checked"], window: 3}
  @planted_file %{kind: :file, all: ["Repo.query!"], none: ["Audit.tagged"], window: nil}

  # -- fixtures ---------------------------------------------------------------

  defp file(id, entries) do
    lines =
      [{"defmodule Demo.#{id} do", false}] ++
        Enum.map(entries, &{elem(&1, 0), elem(&1, 1)}) ++ [{"end", false}]

    violations =
      lines
      |> Enum.with_index(1)
      |> Enum.filter(fn {{_text, flagged?}, _no} -> flagged? end)
      |> Enum.map(fn {{_text, _flagged?}, no} -> no end)

    %{
      id: String.downcase(id),
      file: "lib/demo/#{String.downcase(id)}.ex",
      source: lines |> Enum.map(&elem(&1, 0)) |> Enum.join("\n"),
      violations: violations
    }
  end

  defp rotate_case(kind, i) do
    a = [
      {"    def run#{i}a, do: Repo.query!(\"select #{i}a\")", true},
      {"    value#{i} = Ash.read!(Demo.Query.a#{i}())", false}
    ]

    b = [
      {"    def run#{i}b, do: Repo.query!(\"select #{i}b\")", false},
      {"    Allowlist.check(:b#{i})", false}
    ]

    c = [
      {"    IO.inspect({:c#{i}, 1})", false},
      {"    rows#{i} = Repo.all(Demo.Query.c#{i}())", false}
    ]

    entries = Enum.drop([a, a, b, c], rem(i, 3)) ++ Enum.take([a, a, b, c], rem(i, 3))

    file("S#{i}", List.flatten(entries))
    |> then(&%{&1 | id: "line#{i}", file: "lib/demo/line#{i}.ex"})
    |> tap(fn _ -> kind end)
  end

  defp line_fixture, do: for(i <- 1..8, do: rotate_case(:line, i))

  defp mount_case(i) do
    file("Live#{i}", [
      {"  def warm#{i}, do: Repo.query!(\"warm #{i}\")", false},
      {"  def mount(_params, _session, socket) do", false},
      {"    rows = Repo.query!(\"select mount #{i}\")", true},
      {"    {:ok, assign(socket, :rows, rows)}", false},
      {"  end", false},
      {"", false},
      {"  def handle_params(_params, _url, socket) do", false},
      {"    {:noreply, assign(socket, :rows, Repo.query!(\"select params #{i}\"))}", false},
      {"    other#{i} = Ash.read!(Demo.Query.p#{i}())", false},
      {"  end", false}
    ])
    |> then(&%{&1 | id: "mount#{i}", file: "lib/demo/mount#{i}.ex"})
  end

  defp mount_fixture, do: for(i <- 1..8, do: mount_case(i))

  defp window_case(i) do
    file("Win#{i}", [
      {"  def b#{i}, do: Repo.query!(\"b #{i}\")", false},
      {"    q1#{i} = Ash.read!(Demo.Query.y#{i}())", false},
      {"    Config.checked(:b#{i})", false},
      {"  def a#{i}, do: Repo.query!(\"a #{i}\")", true},
      {"    p1#{i} = Ash.read!(Demo.Query.w#{i}())", false},
      {"    p2#{i} = Repo.all(Demo.Query.x#{i}())", false},
      {"    p3#{i} = IO.inspect(:p3#{i})", false},
      {"    Config.checked(:a#{i})", false}
    ])
    |> then(&%{&1 | id: "win#{i}", file: "lib/demo/win#{i}.ex"})
  end

  defp window_fixture, do: for(i <- 1..8, do: window_case(i))

  defp file_case(i) do
    entries =
      if rem(i, 2) == 0 do
        [
          {"  def q#{i}, do: Repo.query!(\"q #{i}\")", true},
          {"  def r#{i}, do: Ash.read!(Demo.Query.r#{i}())", false}
        ]
      else
        [
          {"  def q#{i}, do: Repo.query!(\"q #{i}\")", false},
          {"  def r#{i}, do: Ash.read!(Demo.Query.r#{i}())", false},
          {"  Audit.tagged(:q#{i})", false}
        ]
      end

    file("F#{i}", entries)
    |> then(&%{&1 | id: "file#{i}", file: "lib/demo/file#{i}.ex"})
  end

  defp file_fixture, do: for(i <- 1..8, do: file_case(i))

  # -- helpers ----------------------------------------------------------------

  defp search!(cases, extra \\ []) do
    opts =
      Keyword.merge(Laws.search_opts(),
        context: Laws.context(cases, []),
        seed: 7,
        concurrency: 1
      )

    assert {:ok, search} =
             AshInduction.search(
               Space,
               Laws.proposers(),
               Scorer,
               cases,
               Keyword.merge(opts, extra)
             )

    search
  end

  # -- the planted answers ------------------------------------------------------

  test "the planted :line detector is the unique exact answer" do
    cases = line_fixture()
    search = search!(cases)
    top = hd(search.candidates)

    assert top.key == Space.canonical_key(@planted_line)
    assert top.error_score == 0
    assert top.candidate == @planted_line
  end

  test "the planted :mount detector is the unique exact answer" do
    cases = mount_fixture()
    search = search!(cases)
    top = hd(search.candidates)

    assert top.key == Space.canonical_key(@planted_mount)
    assert top.error_score == 0
    assert top.candidate == @planted_mount
  end

  test "the planted :window detector is the unique exact answer" do
    cases = window_fixture()
    search = search!(cases)
    top = hd(search.candidates)

    assert top.key == Space.canonical_key(@planted_window)
    assert top.error_score == 0
    assert top.candidate == @planted_window
  end

  test "the planted :file detector is the unique exact answer" do
    cases = file_fixture()
    search = search!(cases)
    top = hd(search.candidates)

    assert top.key == Space.canonical_key(@planted_file)
    assert top.error_score == 0
    assert top.candidate == @planted_file
  end

  test "the search is deterministic in concurrency" do
    keys_by_concurrency =
      for concurrency <- [1, 4] do
        cases = line_fixture()

        search!(cases, concurrency: concurrency).candidates
        |> Enum.map(& &1.key)
      end

    assert [keys] = Enum.uniq(keys_by_concurrency)
    assert length(keys) > 0
  end

  # -- feasibility gate ---------------------------------------------------------

  defmodule GateProposer do
    @behaviour AshInduction.Proposer

    @planted %{kind: :line, all: ["Repo.query!"], none: ["Allowlist.check"], window: nil}

    @impl true
    def name, do: :gate

    @impl true
    def propose(_parents, _cases, _ctx, rng) do
      bad_law = %{
        id: "induced",
        name: "x",
        category: :x,
        title: "x",
        summary: "x",
        detectors: [
          %{kind: :custom, tier: :review, hint: "x", check: fn _source, _meta -> [] end}
        ]
      }

      {[@planted, %{kind: :line, all: ["Not.In.Vocab"], none: [], window: nil}, bad_law], rng}
    end
  end

  test "refused candidates are counted, never ranked" do
    cases = line_fixture()
    opts = Keyword.merge(Laws.search_opts(), context: Laws.context(cases, []), seed: 7)

    assert {:ok, search} =
             AshInduction.search(
               Space,
               [Harness.Induction.LawsTest.GateProposer],
               Scorer,
               cases,
               opts
             )

    assert search.invalid == 2
    keys = Enum.map(search.candidates, & &1.key)

    refute Space.canonical_key(%{kind: :line, all: ["Not.In.Vocab"], none: [], window: nil}) in keys

    assert hd(search.candidates).key == Space.canonical_key(@planted_line)
    assert hd(search.candidates).error_score == 0
  end

  test "every candidate's law projects through the vendored validator" do
    for candidate <- [@planted_line, @planted_mount, @planted_window, @planted_file] do
      assert [%{id: "induced"}] =
               AshAgentTools.Laws.project_laws(extra_laws: [Laws.law(candidate)])
    end
  end

  test "the root projects and hits nothing" do
    root = Space.root([])

    assert [%{id: "induced"}] = AshAgentTools.Laws.project_laws(extra_laws: [Laws.law(root)])
    case = hd(line_fixture())
    assert {:ok, []} = Space.evaluate(root, case, Laws.context(line_fixture(), []))
  end

  # -- end to end ---------------------------------------------------------------

  test "propose/2 ranks the planted detector and records its evaluation honestly" do
    cases = line_fixture()

    run =
      Stream.iterate(1, &(&1 + 1))
      |> Enum.find_value(fn n ->
        case Laws.propose(cases, seed: 7, split: [salt: "fixture.laws.smoke#{n}"]) do
          {:ok, %{partition: %{optimise: optimise}} = run} when length(optimise) >= 3 -> run
          _ -> nil
        end
      end)

    top_evaluation = hd(run.evaluations)
    top_claim = hd(run.claims)

    assert hd(run.candidates).candidate |> Map.take(["kind", "all", "none", "window"]) == %{
             "kind" => "line",
             "all" => ["Repo.query!"],
             "none" => ["Allowlist.check"],
             "window" => nil
           }

    # at the default minimum neither side holds enough outcomes to be evidence
    assert top_evaluation.calibration["measured"] == length(run.partition.calibration)
    assert top_evaluation.optimise["evidence"] == "insufficient"
    assert top_claim.level == :advisory_ordering
    assert top_claim.calibrated? == false
    assert top_claim.unknown_share < "0.5"

    # a low minimum lets both sides measure; the planted detector is exact
    assert {:ok, run_measured} =
             Laws.propose(cases,
               seed: 7,
               split: [salt: "fixture.laws.smoke4", minimum_held_out: 1]
             )

    assert hd(run_measured.evaluations).optimise["accuracy"] == "1"
    assert hd(run_measured.evaluations).calibration["evidence"] == "sufficient"
    assert hd(run_measured.claims).level == :held_out_measurement
    assert hd(run_measured.claims).calibrated? == false
  end

  test "the described candidate carries its law as data" do
    described = Laws.describe(@planted_line)

    assert described["law"][:id] == "induced"

    assert [%{pattern: %{"source" => source, "opts" => opts}}] = described["law"][:detectors]
    assert source =~ "Repo"
    assert is_list(opts)
  end

  test "re-execution is idempotent by digest" do
    cases = line_fixture()

    assert {:ok, one} =
             Laws.propose(cases, seed: 7, split: [salt: "laws-replay-v1", minimum_held_out: 1])

    assert {:ok, two} =
             Laws.propose(cases, seed: 7, split: [salt: "laws-replay-v1", minimum_held_out: 1])

    assert Enum.map(one.candidates, & &1.candidate_digest) ==
             Enum.map(two.candidates, & &1.candidate_digest)

    assert one.evaluations |> Enum.map(& &1.corpus_digest) ==
             two.evaluations |> Enum.map(& &1.corpus_digest)

    assert Record.digest(hd(one.evaluations)) == Record.digest(hd(two.evaluations))
  end
end
