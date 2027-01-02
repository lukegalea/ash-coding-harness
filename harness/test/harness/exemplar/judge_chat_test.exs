defmodule Harness.Exemplar.JudgeChatTest do
  @moduledoc """
  The exemplar's chat-completions judge components (`Harness.Exemplar.Judge.Chat`) through
  the acceptance cascade on a stubbed HTTP seam: the request bodies the model would get, how
  its JSON is read back, and what the judge does with no band table and with one. No network.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias AshAcceptance.AgentRun
  alias Harness.Exemplar.Judge.Chat
  alias Harness.Mission.Judge

  @criterion %{
    "id" => "exemplar/AC-explanations",
    "version" => 1,
    "kinds" => ["check"],
    "wording" => "Every rejected line's explanation cites its clause."
  }

  setup do
    saved = Application.get_env(:harness, Judge)
    Judge.reset()

    on_exit(fn ->
      if saved,
        do: Application.put_env(:harness, Judge, saved),
        else: Application.delete_env(:harness, Judge)

      Judge.reset()
    end)
  end

  # A model that answers `supports` (or `verdict`) and cites the first shortlisted id.
  defp stub(verdict \\ "supports") do
    fn %{json: json} ->
      content =
        case json["response_format"]["json_schema"]["name"] do
          "decision" ->
            Jason.encode!(%{"answer" => "supports", "confidence" => 0.9})

          "verdict" ->
            ids =
              json["response_format"]["json_schema"]["schema"]["properties"]["cited_ids"]["items"][
                "enum"
              ]

            Jason.encode!(%{
              "reason" => "the dossier cites it",
              "cited_ids" => Enum.take(ids, 1),
              "verdict" => verdict
            })
        end

      {:ok, %{status: 200, body: %{"choices" => [%{"message" => %{"content" => content}}]}}}
    end
  end

  defp configure(http, settings \\ [], model \\ "stub-judge") do
    chat = {Chat, model: model, api_key_env: "PATH", http: http}

    Application.put_env(:harness, Judge,
      judge:
        [
          embedder: {Harness.Exemplar.Judge.HashEmbedder, []},
          reranker: {Harness.Mission.Judge.LexicalReranker, []},
          decider: chat,
          verdicter: chat,
          ledger: {Harness.Mission.Judge.SpanLedger, []}
        ] ++ settings
    )
  end

  defp record do
    AgentRun.new!(%{
      "id" => Ecto.UUID.generate(),
      "agent" => "exemplar-ap",
      "status" => "completed",
      "checks" => [
        %{
          "id" => "rejection-dossier",
          "kind" => "probe",
          "exit" => 0,
          "output" =>
            "Line 3: billed 2 x $120.00. Cited clause \"3.1\". Explanation: \"too high\""
        },
        %{
          "id" => "coverage",
          "kind" => "probe",
          "exit" => 0,
          "output" => "all 7 lines have a proposed decision"
        }
      ]
    })
  end

  test "a decision asks for a schema-constrained answer and reads probabilities from the stated confidence" do
    request = AshAcceptance.Cascade.Prompts.decision("the claim")
    body = Chat.decision_body("m", request, %{id: "a1", text: "evidence"})

    assert body["response_format"]["json_schema"]["schema"]["properties"]["answer"]["enum"] ==
             ["supports", "contradicts", "irrelevant"]

    assert body["messages"] |> List.last() |> Map.fetch!("content") =~ "evidence"

    response = %{
      "choices" => [%{"message" => %{"content" => ~s({"answer":"contradicts","confidence":0.8})}}]
    }

    assert {:ok, %{answer: "contradicts", probabilities: p}} =
             Chat.parse_decision(response, ["supports", "contradicts", "irrelevant"])

    assert_in_delta Enum.sum(Map.values(p)), 1.0, 1.0e-9
    assert_in_delta p["contradicts"], 0.8, 1.0e-9

    assert {:error, {:bad_response, _}} =
             Chat.parse_decision(%{"choices" => [%{"message" => %{"content" => "nope"}}]}, [
               "supports",
               "contradicts",
               "irrelevant"
             ])

    bad = %{"choices" => [%{"message" => %{"content" => ~s({"answer":"maybe","confidence":1})}}]}

    assert {:error, {:bad_response, _}} =
             Chat.parse_decision(bad, ["supports", "contradicts", "irrelevant"])

    for outside <- ["1.01", "-0.1", "95", ~s("0.8")] do
      response = %{
        "choices" => [
          %{"message" => %{"content" => ~s({"answer":"contradicts","confidence":#{outside}})}}
        ]
      }

      assert {:error, {:bad_response, _}} =
               Chat.parse_decision(response, ["supports", "contradicts", "irrelevant"])
    end

    for {stated, expected} <- [{"0", 0.0}, {"1", 1.0}] do
      response = %{
        "choices" => [
          %{"message" => %{"content" => ~s({"answer":"contradicts","confidence":#{stated}})}}
        ]
      }

      assert {:ok, %{answer: "contradicts", probabilities: p}} =
               Chat.parse_decision(response, ["supports", "contradicts", "irrelevant"])

      assert p["contradicts"] === expected
      assert_in_delta Enum.sum(Map.values(p)), 1.0, 1.0e-9
    end
  end

  test "the chat judge's identity names the stated-confidence instrument" do
    {:ok, conf} = Chat.configure(model: "m", api_key_env: "PATH", http: stub())
    assert {:ok, %{"instrument" => "harness-chat"}} = Chat.identity(conf)
  end

  test "a band table for the package chat-completions adapter does not cover the harness chat instrument" do
    band = %AshAcceptance.Bands{
      version: "synthetic-bt-1",
      certified_by: "a person",
      instrument: "chat-completions",
      min_confidence: 0.5
    }

    configure(stub(), band_table: band)
    entry = Judge.verdict(@criterion, nil, evidence: {:ok, record()})
    assert %{"verdict" => "review", "judged" => [judged]} = entry
    assert judged["band"] == "review"
    assert judged["band_reason"] =~ "covers only the instrument it was certified with"
    assert Enum.any?(entry["reasons"], &(&1 =~ "covers only the instrument"))
  end

  test "with no certified band the model's supports is review, with the model's reading in the reasons" do
    configure(stub())
    entry = Judge.verdict(@criterion, nil, evidence: {:ok, record()})
    assert %{"verdict" => "review", "cited" => [_ | _]} = entry
    assert Enum.any?(entry["reasons"], &(&1 =~ "the model said supports"))
  end

  test "with a certified band, the chat judge's verdict waits on a person: it states no measured confidence" do
    # The chat-completions verdicter is the package's schema-constrained verdict
    # adapter, which reports no instrument confidence; a certified table needs
    # one, and a verdict without it is never admitted (AshAcceptance.Bands).
    band = %AshAcceptance.Bands{
      version: "synthetic-bt-1",
      certified_by: "a person",
      instrument: "harness-chat",
      min_confidence: 0.5
    }

    configure(stub(), band_table: band)
    entry = Judge.verdict(@criterion, nil, evidence: {:ok, record()})
    assert %{"verdict" => "review", "judged" => [judged]} = entry
    assert judged["band"] == "review"
    assert judged["band_reason"] =~ "no usable confidence"
    assert Enum.any?(entry["reasons"], &(&1 =~ "confidence"))
  end

  test "a model that cannot answer in the schema stops the judge: insufficient, never met" do
    configure(fn _request ->
      {:ok, %{status: 200, body: %{"choices" => [%{"message" => %{"content" => "not json"}}]}}}
    end)

    assert %{"verdict" => "insufficient", "reasons" => [reason]} =
             Judge.verdict(@criterion, nil, evidence: {:ok, record()})

    assert reason =~ "the judge is unavailable"
  end

  test "each judge chat call is journaled as a model call against the run, at list price" do
    model = "deepseek/deepseek-v4.1-flash-1017"

    usage = %{
      "prompt_tokens" => 1_000,
      "completion_tokens" => 500,
      "prompt_tokens_details" => %{"cached_tokens" => 0}
    }

    base = stub()

    http = fn request ->
      {:ok, %{status: 200, body: body}} = base.(request)
      {:ok, %{status: 200, body: Map.merge(body, %{"usage" => usage, "model" => model})}}
    end

    chat = {Chat, model: model, api_key_env: "PATH", http: http}

    Application.put_env(:harness, Judge,
      judge: [
        embedder: {Harness.Exemplar.Judge.HashEmbedder, []},
        reranker: {Harness.Mission.Judge.LexicalReranker, []},
        decider: chat,
        verdicter: chat,
        ledger: {Harness.Mission.Judge.SpanLedger, []}
      ]
    )

    run = %Harness.Execution.Run{id: Ecto.UUID.generate()}
    assert %{"verdict" => "review"} = Judge.verdict(@criterion, run, evidence: {:ok, record()})
    Chat.await_journal()

    rows =
      Harness.ModelCall |> Ash.Query.filter(run_id == ^run.id) |> Ash.read!(authorize?: false)

    assert [_ | _] = rows
    assert Enum.all?(rows, &(&1.caller in ["judge.decision", "judge.verdict"]))
    assert Enum.all?(rows, &(&1.status == :completed))
    # 1,000 in at $0.02/M + 500 out at $0.20/M = 120 micro-dollars a call
    assert Enum.all?(rows, &(&1.cost_micro_usd == 120))

    report = Harness.Exemplar.Runner.model_calls(run)
    assert report["rows"] == length(rows)
    assert report["cost_micro_usd"] == 120 * length(rows)
    assert report["unknown_cost_rows"] == 0
  end

  test "an answer with no usage leaves its cost unknown, not zero" do
    configure(stub())
    run = %Harness.Execution.Run{id: Ecto.UUID.generate()}
    assert %{"verdict" => "review"} = Judge.verdict(@criterion, run, evidence: {:ok, record()})
    Chat.await_journal()

    rows =
      Harness.ModelCall |> Ash.Query.filter(run_id == ^run.id) |> Ash.read!(authorize?: false)

    assert [_ | _] = rows
    assert Enum.all?(rows, &(&1.status == :completed))
    assert Enum.all?(rows, &(&1.cost_micro_usd == nil))

    report = Harness.Exemplar.Runner.model_calls(run)
    assert report["rows"] == length(rows)
    assert report["cost_micro_usd"] == nil
    assert report["unknown_cost_rows"] == length(rows)
  end

  test "a failed answer is journaled with its status only, not the response text" do
    configure(fn request ->
      # Let the judge's start-up canary pass; fail the actual answer.
      if Jason.encode!(request.json) =~ "People" do
        stub().(request)
      else
        {:ok, %{status: 500, body: %{"error" => "the-internal-response-text"}}}
      end
    end)

    run = %Harness.Execution.Run{id: Ecto.UUID.generate()}

    assert %{"verdict" => "insufficient"} =
             Judge.verdict(@criterion, run, evidence: {:ok, record()})

    Chat.await_journal()

    rows =
      Harness.ModelCall |> Ash.Query.filter(run_id == ^run.id) |> Ash.read!(authorize?: false)

    assert [_ | _] = rows
    assert Enum.all?(rows, &(&1.status == :failed))
    assert Enum.all?(rows, &(&1.error == "http 500"))
    refute Enum.any?(rows, &(&1.error =~ "the-internal-response-text"))
  end

  test "the judge's start-up canary calls are not charged to the first run" do
    me = self()
    base = stub()

    http = fn request ->
      send(me, {:binding, Harness.Mission.Judge.Runs.lookup()})
      base.(request)
    end

    configure(http)
    run = %Harness.Execution.Run{id: Ecto.UUID.generate()}
    assert %{"verdict" => "review"} = Judge.verdict(@criterion, run, evidence: {:ok, record()})
    Chat.await_journal()

    bindings = collect_bindings([])
    assert nil in bindings
    assert run.id in bindings
  end

  test "judge repeats and controls are reported separately from the run's verdict" do
    model = "deepseek/deepseek-v4.1-flash-1017"

    usage = %{
      "prompt_tokens" => 1_000,
      "completion_tokens" => 500,
      "prompt_tokens_details" => %{"cached_tokens" => 0}
    }

    base = stub()

    http = fn request ->
      {:ok, %{status: 200, body: body}} = base.(request)
      {:ok, %{status: 200, body: Map.merge(body, %{"usage" => usage, "model" => model})}}
    end

    configure(http, [], model)
    run = %Harness.Execution.Run{id: Ecto.UUID.generate()}

    assert %{"verdict" => "review"} = Judge.verdict(@criterion, run, evidence: {:ok, record()})
    Chat.await_journal()
    verdict_report = Harness.Exemplar.Runner.model_calls(run)
    assert verdict_report["rows"] > 0

    assert %{"verdict" => "review"} =
             Judge.verdict(@criterion, run,
               evidence: {:ok, record()},
               journal_scope: "repeat"
             )

    assert %{"verdict" => "review"} =
             Judge.verdict(@criterion, run,
               evidence: {:ok, record()},
               journal_scope: "control"
             )

    Chat.await_journal()

    rows =
      Harness.ModelCall |> Ash.Query.filter(run_id == ^run.id) |> Ash.read!(authorize?: false)

    assert Enum.any?(
             rows,
             &(&1.caller == "judge.repeat.decision" or &1.caller == "judge.repeat.verdict")
           )

    assert Enum.any?(
             rows,
             &(&1.caller == "judge.control.decision" or &1.caller == "judge.control.verdict")
           )

    assert Harness.Exemplar.Runner.model_calls(run)["rows"] == verdict_report["rows"]

    repeat = Harness.Exemplar.Runner.model_calls(run, :repeat)
    control = Harness.Exemplar.Runner.model_calls(run, :control)
    assert repeat["rows"] > 0
    assert control["rows"] > 0
    assert repeat["cost_micro_usd"] == 120 * repeat["rows"]
    assert control["cost_micro_usd"] == 120 * control["rows"]
    assert verdict_report["rows"] + repeat["rows"] + control["rows"] == length(rows)
  end

  test "an empty usage is unknown, and the report counts the calls with no known cost" do
    model = "deepseek/deepseek-v4.1-flash-1017"

    configure(
      fn request ->
        {:ok, %{status: 200, body: body}} = stub().(request)
        {:ok, %{status: 200, body: Map.merge(body, %{"usage" => %{}, "model" => model})}}
      end,
      [],
      model
    )

    run = %Harness.Execution.Run{id: Ecto.UUID.generate()}
    assert %{"verdict" => "review"} = Judge.verdict(@criterion, run, evidence: {:ok, record()})
    Chat.await_journal()

    rows =
      Harness.ModelCall |> Ash.Query.filter(run_id == ^run.id) |> Ash.read!(authorize?: false)

    assert [_ | _] = rows
    assert Enum.all?(rows, &(&1.cost_micro_usd == nil))

    report = Harness.Exemplar.Runner.model_calls(run)
    assert report["rows"] == length(rows)
    assert report["cost_micro_usd"] == nil
    assert report["unknown_cost_rows"] == length(rows)
  end

  test "a usage with only one token count is unknown" do
    model = "deepseek/deepseek-v4.1-flash-1017"

    for partial <- [
          %{"prompt_tokens" => 1_000},
          %{"completion_tokens" => 500}
        ] do
      configure(
        fn request ->
          {:ok, %{status: 200, body: body}} = stub().(request)
          {:ok, %{status: 200, body: Map.merge(body, %{"usage" => partial, "model" => model})}}
        end,
        [],
        model
      )

      Judge.reset()
      run = %Harness.Execution.Run{id: Ecto.UUID.generate()}
      assert %{"verdict" => "review"} = Judge.verdict(@criterion, run, evidence: {:ok, record()})
      Chat.await_journal()

      rows =
        Harness.ModelCall |> Ash.Query.filter(run_id == ^run.id) |> Ash.read!(authorize?: false)

      assert [_ | _] = rows

      assert Enum.all?(rows, &(&1.cost_micro_usd == nil)),
             "partial usage #{inspect(partial)} was priced"

      report = Harness.Exemplar.Runner.model_calls(run)
      assert report["cost_micro_usd"] == nil
      assert report["unknown_cost_rows"] == length(rows)
    end
  end

  test "await_journal logs when it gives up on pending writes" do
    task =
      Task.Supervisor.async_nolink(Harness.Exemplar.Judge.TaskSupervisor, fn ->
        Process.sleep(150)
      end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert Chat.await_journal(20) == :ok
      end)

    assert log =~ "gave up waiting"
    Task.await(task, 1_000)
  end

  test "a verdict still answers when the journal task supervisor is not registered" do
    configure(stub())
    name = Harness.Exemplar.Judge.TaskSupervisor
    pid = Process.whereis(name)
    ref = Process.monitor(pid)
    Process.unregister(name)

    try do
      run = %Harness.Execution.Run{id: Ecto.UUID.generate()}
      assert %{"verdict" => "review"} = Judge.verdict(@criterion, run, evidence: {:ok, record()})
    after
      Process.demonitor(ref, [:flush])
      if Process.whereis(name) == nil, do: Process.register(pid, name)
    end
  end

  defp collect_bindings(acc) do
    receive do
      {:binding, value} -> collect_bindings([value | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "an unset key is refused at load, and the message names the variable, not a value" do
    Application.put_env(:harness, Judge,
      judge: [
        embedder: {Harness.Exemplar.Judge.HashEmbedder, []},
        reranker: {Harness.Mission.Judge.LexicalReranker, []},
        decider: {Chat, model: "m", api_key_env: "EXEMPLAR_NO_SUCH_KEY_VAR"},
        verdicter: {Chat, model: "m", api_key_env: "EXEMPLAR_NO_SUCH_KEY_VAR"},
        ledger: {Harness.Mission.Judge.SpanLedger, []}
      ]
    )

    assert %{"verdict" => "insufficient", "reasons" => [reason]} =
             Judge.verdict(@criterion, nil, evidence: {:ok, record()})

    assert reason =~ "EXEMPLAR_NO_SUCH_KEY_VAR"
  end
end
