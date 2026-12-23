defmodule CqGrader do
  @moduledoc """
  Grades one competency-question draw: an asker's run against the draw's key, under its
  template. The verdict is `in`, `out` or `unknown`.

  **It refuses to grade in a VM where code that is not its own is loaded**
  (`CqGrader.Isolation`): `grade/4` returns `{:error, {:isolation, modules}}` and grades
  nothing.

  **What it cannot measure is `unknown`, never `in`:**

    * a template that does not validate against `cq.schema.json` (an old form included),
      checked here rather than trusted to the caller;
    * no run, a run that does not read as an `AshAcceptance.AgentRun`, a run that did
      not complete, or a completed run with no answer;
    * no key, a key whose bytes moved since the draw pinned them, a malformed key, or a
      key that does not fit its template (`CqGrader.Key`);
    * a draw that fails one of its template's presuppositions, so it does not test the
      asker (an empty key answer for `answer_nonempty`, an answer the size of the
      population for `answer_not_population`, a slot value with no row for
      `slot_value_exists`), or a key that does not say;
    * evidence that was not measured (`CqGrader.Evidence`).

  One run that did not complete is graded all the same: a `failed` run whose answer is
  not a gap, is not empty and cites nothing, when its own `evidence` check says so
  (`"uncited": true`, the fixture's asker). Every CQ with an answer needs evidence, so
  that answer is compared with the key and its evidence is `out`: a missing citation
  fails on `min_evidence`, never drops out of the tally as an unmeasured draw.

  Otherwise the answer is compared with the key (`CqGrader.Compare`) and its citations
  are scored (`CqGrader.Evidence`). The draw is `in` only when both are `in`, and `out`
  when either is `out`.

  Citations are addresses (`CqGrader.Address`), and each must resolve in the slice the
  key was computed over: `:slice` is that slice's record addresses, which the key pins
  by digest (`CqGrader.Slice`). Without it, evidence that is cited is `unknown`.

  A template's `min_evidence.over_cite` caps over-citing. Without one there is no cap,
  and the evidence thresholds apply: they default to 1.0 for recall and for precision,
  and are a parameter (`:min_recall`, `:min_precision`) until they are calibrated.
  """

  alias AshAcceptance.AgentRun
  alias CqGrader.{Compare, CqLib, Evidence, Isolation, Key}

  @typedoc "One graded draw, as JSON-ready data."
  @type row :: %{required(String.t()) => term()}

  @doc """
  Grades `run` (an `AgentRun` or its decoded JSON, or `nil`) against `key` (`{bytes,
  sha256}`: the key file's bytes and the hash the run record pinned, or `nil`) under
  `template` (a `cq.schema.json` record). Options: `:slice` (the slice's record
  addresses), `:min_recall` and `:min_precision`.

  Returns `{:ok, row}`, where `row` holds `cq`, `verdict`, `reasons` and each layer
  (`presuppositions`, `answer`, `evidence`), or `{:error, {:isolation, modules}}`.
  """
  @spec grade(map(), {binary(), String.t()} | nil, AgentRun.t() | map() | nil, keyword()) ::
          {:ok, row()} | {:error, {:isolation, [module()]}}
  def grade(template, key, run, opts \\ []) do
    case Isolation.check() do
      :ok -> {:ok, row(template, key, run, opts)}
      {:error, modules} -> {:error, {:isolation, modules}}
    end
  end

  defp row(template, key, run, opts) do
    thresholds = %{
      recall: Keyword.get(opts, :min_recall, 1.0),
      precision: Keyword.get(opts, :min_precision, 1.0)
    }

    slice = Keyword.get(opts, :slice)

    base = %{"cq" => template["id"], "presuppositions" => nil, "answer" => nil, "evidence" => nil}

    with :ok <- template(template),
         {:ok, key} <- key(key, template),
         :ok <- presuppositions(template, key),
         {:ok, run, answer, ended} <- run(run, key) do
      graded(base, template, key, {run, answer, ended}, thresholds, slice)
    else
      {:unknown, layer, reasons} ->
        base
        |> Map.put(layer, %{"verdict" => "unknown", "reasons" => reasons})
        |> Map.merge(%{"verdict" => "unknown", "reasons" => reasons})
    end
  end

  defp graded(base, template, key, {run, answer, ended}, thresholds, slice) do
    {answer_verdict, answer_detail} = Compare.verdict(template, answer, key)

    {evidence_verdict, evidence_detail} =
      case ended do
        :completed ->
          Evidence.score(answer, run, key, template, slice, thresholds)

        :uncited ->
          {:out,
           %{
             "basis" => key["evidence"]["basis"],
             "cited" => 0,
             "why" =>
               "the run failed because its answer cites nothing, and every answer to this CQ cites its evidence"
           }}
      end

    verdict =
      cond do
        :out in [answer_verdict, evidence_verdict] -> :out
        :unknown in [answer_verdict, evidence_verdict] -> :unknown
        true -> :in
      end

    reasons =
      [
        answer_verdict != :in && "answer: #{answer_detail}",
        evidence_verdict != :in && "evidence: #{evidence_detail["why"] || "below the thresholds"}"
      ]
      |> Enum.filter(&is_binary/1)

    Map.merge(base, %{
      "verdict" => Atom.to_string(verdict),
      "reasons" => reasons,
      "run" => run.id,
      "presuppositions" => %{"verdict" => "in"},
      "answer" => %{"verdict" => Atom.to_string(answer_verdict), "detail" => answer_detail},
      "evidence" => Map.put(evidence_detail, "verdict", Atom.to_string(evidence_verdict))
    })
  end

  defp template(template) do
    case CqLib.template_problems(template) do
      [] -> :ok
      problems -> {:unknown, "template", Enum.map(problems, &"the template: #{&1}")}
    end
  end

  defp key(nil, _template), do: {:unknown, "key", ["no key"]}

  defp key({bytes, sha256}, template) when is_binary(bytes) and is_binary(sha256) do
    with {:ok, key} <- Key.read(bytes, sha256),
         [] <- Key.misfit(key, template) do
      {:ok, key}
    else
      {:error, problems} -> {:unknown, "key", problems}
      problems when is_list(problems) -> {:unknown, "key", problems}
    end
  end

  defp key(_other, _template), do: {:unknown, "key", ["the key is not {bytes, sha256}"]}

  defp presuppositions(template, key) do
    failed =
      Enum.flat_map(template["presuppositions"] || [], fn p ->
        case presupposition(p, key) do
          nil -> []
          reason -> ["#{p}: #{reason}"]
        end
      end)

    if failed == [], do: :ok, else: {:unknown, "presuppositions", failed}
  end

  defp presupposition("answer_nonempty", key) do
    if empty?(key["answer"]), do: "the key's answer is empty, so the draw tests nothing"
  end

  defp presupposition("answer_not_population", %{"population" => nil}),
    do: "the key does not give the population"

  defp presupposition("answer_not_population", %{"population" => population} = key) do
    if size(key["answer"]) == population,
      do: "the key's answer is the whole population (#{population}), so the draw tests nothing"
  end

  defp presupposition("answer_not_population", _key), do: "the key does not give the population"

  defp presupposition("slot_value_exists", key) do
    case key["slot_values_exist"] do
      true -> nil
      false -> "a drawn slot value names no row in the source"
      nil -> "the key does not say whether its slot values exist"
    end
  end

  defp empty?(answer), do: answer in [nil, 0, [], ""] or match?(%{"rows" => []}, answer)

  defp size(n) when is_integer(n), do: n
  defp size(list) when is_list(list), do: length(list)
  defp size(%{"rows" => rows}), do: length(rows)
  defp size(_other), do: nil

  defp run(nil, _key), do: {:unknown, "answer", ["no run"]}

  defp run(%AgentRun{} = run, key), do: completed(run, key)

  defp run(%{} = json, key) do
    case AgentRun.new(json) do
      {:ok, run} ->
        completed(run, key)

      {:error, problems} ->
        {:unknown, "answer", ["the run does not read: #{Enum.join(problems, "; ")}"]}
    end
  end

  defp run(_other, _key), do: {:unknown, "answer", ["the run is not a run record"]}

  defp completed(%AgentRun{status: "completed", answer: %{} = answer} = run, _key),
    do: {:ok, run, answer, :completed}

  defp completed(%AgentRun{status: "completed"}, _key),
    do: {:unknown, "answer", ["the run completed with no {answer, refs, gap} object"]}

  defp completed(%AgentRun{status: "failed", answer: %{} = answer} = run, key) do
    if uncited?(answer, key) and says_uncited?(run),
      do: {:ok, run, answer, :uncited},
      else: {:unknown, "answer", ["the run did not complete (failed)"]}
  end

  defp completed(%AgentRun{status: status}, _key),
    do: {:unknown, "answer", ["the run did not complete (#{status})"]}

  # An answer that is not a gap, is not empty, and cites nothing, to a CQ whose evidence
  # is cited: what the grader checks itself, beside what the run's check says.
  defp uncited?(answer, key) do
    key["evidence"]["basis"] != "none" and is_nil(answer["gap"]) and
      not empty?(answer["answer"]) and answer["refs"] in [nil, []]
  end

  # The fixture's asker records why the run failed as its probe check `evidence`, whose
  # output says `uncited` when the last answer cited nothing.
  defp says_uncited?(run) do
    with %{} = check <- Enum.find(run.checks || [], &(&1["id"] == "evidence")),
         {:ok, %{"uncited" => true}} <- Jason.decode(check["output"] || "") do
      true
    else
      _ -> false
    end
  end
end
