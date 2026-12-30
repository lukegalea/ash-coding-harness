defmodule Harness.Mission.JudgeTest.Wire do
  @moduledoc """
  Stands in for the model behind `AshJudgments.Acceptance` (its `req_llm:`
  option): a decision is always `supports`; a verdict is
  `Application.get_env(:harness, :judge_test_verdict, "supports")`, citing the
  shortlist's first atom. Deterministic; nothing reaches a network. The judge
  calls each stage in a task, so the answer is read from the application
  environment, not the test's process.
  """

  def evaluate(_model, state, questions, _opts) do
    {:ok, %{object: Map.new(questions, fn {key, question} -> {key, answer(question, state)} end)}}
  end

  # One reply per question of the request: a decision (a choice whose options
  # include `irrelevant`), a verdict (the evidence choice), and the verdict's
  # per-atom companion choice (options `bears`/`does_not_bear`), which is how the
  # instrument reports its citations since ash_judgments#82.
  defp answer(question, state) do
    options = for {option, _description} <- question[:criteria] || %{}, do: to_string(option)

    cond do
      "irrelevant" in options ->
        %{
          "choice" => "supports",
          "probabilities" => %{"supports" => 0.9, "contradicts" => 0.05, "irrelevant" => 0.05},
          "confidence" => 0.9
        }

      "bears" in options ->
        citation(question[:instructions], state)

      true ->
        verdict = Application.get_env(:harness, :judge_test_verdict, "supports")

        %{
          "choice" => verdict,
          "probabilities" => %{verdict => 1.0},
          "confidence" => 1.0,
          "source_ids" =>
            if(verdict == "not_applicable", do: [], else: [first_shortlisted(state)])
        }
    end
  end

  defp citation(instructions, state) do
    [_, id] = Regex.run(~r/with id (\S+)\./, instructions || "")

    if id == first_shortlisted(state),
      do: %{
        "choice" => "bears",
        "probabilities" => %{"bears" => 0.9, "does_not_bear" => 0.1},
        "confidence" => 0.9
      },
      else: %{
        "choice" => "does_not_bear",
        "probabilities" => %{"bears" => 0.1, "does_not_bear" => 0.9},
        "confidence" => 0.9
      }
  end

  defp first_shortlisted(%{"shortlist" => [%{"id" => id} | _]}), do: id
  defp first_shortlisted(_state), do: nil
end

defmodule Harness.Mission.JudgeTest do
  @moduledoc """
  The judged stage of the harness's done-condition (`Harness.Mission.Judge`):
  the acceptance judge on the local-OpenAI-compatible components, with `AshJudgments.Acceptance`
  answering decide and verdict over a stand-in wire, and the span ledger writing
  each answer to the run's trace. No live model.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias AshAcceptance.AgentRun
  alias Harness.Mission.Judge

  @criterion %{
    "id" => "SYNTHETIC-1/AC-explains",
    "version" => 1,
    "wording" => "The answer explains which module allocates daemon ports."
  }

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)
    :ok
  end

  setup do
    saved = for key <- [:region, :profiles], do: {key, Application.get_env(:ash_judgments, key)}
    judge = Application.get_env(:harness, Judge)

    Application.put_env(:ash_judgments, :region, :ca)

    Application.put_env(:ash_judgments, :profiles, [
      [
        name: :harness_judge_test,
        model: "synthetic-judge",
        base_url: {:system, "HARNESS_JUDGE_TEST_URL", "http://judge.invalid/v1"},
        api_key: {:system, "HARNESS_JUDGE_TEST_KEY", "local"},
        residency: :in_cluster,
        region: :ca
      ]
    ])

    Judge.reset()

    on_exit(fn ->
      for {key, value} <- saved do
        if value == nil,
          do: Application.delete_env(:ash_judgments, key),
          else: Application.put_env(:ash_judgments, key, value)
      end

      if judge,
        do: Application.put_env(:harness, Judge, judge),
        else: Application.delete_env(:harness, Judge)

      Application.delete_env(:harness, :judge_test_verdict)
      Judge.reset()
    end)

    :ok
  end

  defp configure(settings \\ []) do
    embeddings = fn %{json: %{input: texts}} ->
      {:ok,
       %{
         "data" =>
           texts
           |> Enum.with_index()
           |> Enum.map(fn {t, i} ->
             %{"index" => i, "embedding" => [String.length(t) * 1.0, 1.0]}
           end)
       }}
    end

    instrument =
      {AshJudgments.Acceptance,
       profile: :harness_judge_test, req_llm: Harness.Mission.JudgeTest.Wire}

    Application.put_env(:harness, Judge,
      judge:
        [
          embedder:
            {Harness.Mission.Judge.Embeddings,
             base_url: "http://embed.invalid/v1", model: "synthetic-embed", http: embeddings},
          reranker: {Harness.Mission.Judge.LexicalReranker, []},
          decider: instrument,
          verdicter: instrument,
          ledger: {Harness.Mission.Judge.SpanLedger, []}
        ] ++ settings
    )
  end

  defp record(run_id) do
    AgentRun.new!(%{
      "id" => run_id,
      "agent" => "synthetic-coder",
      "status" => "completed",
      "answer" => "SYNTHETIC: Harness.Daemons.Pool allocates daemon ports from 4100.",
      "tool_calls" => [%{"name" => "grep", "ok" => true}]
    })
  end

  test "off: a judged criterion waits on a person, and nothing is called" do
    Application.delete_env(:harness, Judge)

    assert %{
             "verdict" => "insufficient",
             "reasons" => ["no judge is configured: a person decides"]
           } =
             Judge.verdict(@criterion, nil, evidence: {:ok, record(Ecto.UUID.generate())})
  end

  test "with no certified band, the instrument's supports is review, and the trace records it" do
    configure()
    run_id = Ecto.UUID.generate()

    assert %{
             "verdict" => "review",
             "cited" => [_cited],
             "judged" => [%{"model_verdict" => "supports"}]
           } =
             Judge.verdict(@criterion, nil, evidence: {:ok, record(run_id)})

    trace = Harness.Telemetry.trace_id(run_id)

    names =
      Harness.Telemetry.Span
      |> Ash.Query.filter(trace_id == ^trace)
      |> Ash.read!(authorize?: false)
      |> Enum.map(& &1.name)

    assert "acceptance.judge.verdict" in names
    assert "acceptance.judge.decision" in names
  end

  test "the done-condition's judged stage is this judge, over the evidence the package passes" do
    configure(
      band_table: %AshAcceptance.Bands{
        version: "synthetic-bt-1",
        certified_by: "a person",
        min_confidence: 0.5
      }
    )

    assert %{"verdict" => "met", "kind" => "judged"} =
             Harness.Mission.DoneCondition.judge(@criterion, %{}, %{},
               output: %{"value" => "SYNTHETIC"},
               evidence: {:ok, record(Ecto.UUID.generate())}
             )
  end

  test "a certified band admits the instrument's answer: met, or not_met for contradicts" do
    configure(
      band_table: %AshAcceptance.Bands{
        version: "synthetic-bt-1",
        certified_by: "a person",
        min_confidence: 0.5
      }
    )

    assert %{"verdict" => "met"} =
             Judge.verdict(@criterion, nil, evidence: {:ok, record(Ecto.UUID.generate())})

    # The stand-in decider says supports for every atom, so a contradicts verdict
    # disagrees with stage 3 and is not admitted: it waits on a person.
    Application.put_env(:harness, :judge_test_verdict, "contradicts")

    assert %{"verdict" => "review"} =
             Judge.verdict(@criterion, nil, evidence: {:ok, record(Ecto.UUID.generate())})
  end

  test "not_applicable never passes" do
    configure(
      band_table: %AshAcceptance.Bands{
        version: "synthetic-bt-1",
        certified_by: "a person",
        min_confidence: 0.5
      }
    )

    Application.put_env(:harness, :judge_test_verdict, "not_applicable")

    assert %{"verdict" => "insufficient"} =
             Judge.verdict(@criterion, nil, evidence: {:ok, record(Ecto.UUID.generate())})
  end

  test "no evidence, or a judge that cannot ready, is insufficient with the reason" do
    configure()

    assert %{"verdict" => "insufficient", "reasons" => ["no evidence: SYNTHETIC: store down"]} =
             Judge.verdict(@criterion, nil, evidence: {:error, "SYNTHETIC: store down"})

    Judge.reset()

    Application.put_env(:harness, Judge,
      judge: [
        embedder: {Harness.Mission.Judge.Embeddings, base_url: "", model: ""},
        reranker: {Harness.Mission.Judge.LexicalReranker, []},
        decider: {AshJudgments.Acceptance, profile: :harness_judge_test},
        verdicter: {AshJudgments.Acceptance, profile: :harness_judge_test},
        ledger: {Harness.Mission.Judge.SpanLedger, []}
      ]
    )

    assert %{"verdict" => "insufficient", "reasons" => ["the judge is unavailable: " <> _]} =
             Judge.verdict(@criterion, nil, evidence: {:ok, record(Ecto.UUID.generate())})
  end

  test "the lexical reranker puts the shared-word document first" do
    assert {:ok, [%{index: 0} | _]} =
             Harness.Mission.Judge.LexicalReranker.rerank(
               %{},
               "The page's main heading reads People.",
               [~s(- heading "People" [level=1]), ~s(- button "Save")],
               2
             )
  end
end
