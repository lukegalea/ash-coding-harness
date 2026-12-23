defmodule CqGrader.Evidence do
  @moduledoc """
  The evidence an answer cites, scored at source keys against the key's qualifying set
  (`CqGrader.Ref`, `CqGrader.Key`).

  What counts as cited is the answer's own `refs`, reduced to source keys, and only
  those the run's reads returned (the run record's `refs`). A citation the reads did not
  return, or one that names no source key, counts against precision and never for
  recall. The run record's `refs` are what an answer may cite, never what it cites, so
  they are not scored themselves.

    * `rows`, or `aggregate` with the qualifying keys listed: recall is the share of
      qualifying keys cited, precision the share of citations that qualify. With no
      qualifying key, recall is 1; with no citation, precision is 1 (recall carries it).
    * `aggregate` with only a digest: the cited set either hashes to it (recall and
      precision 1) or it does not, which is `out` only when both thresholds are 1 and
      `unknown` otherwise, since a digest says nothing about how near a set is.
    * `none`: nothing to cite, so `in`.

  The verdict is `unknown`, never `in`, when what it needs was not measured: the run
  recorded no `refs`, or its own evidence re-read (the `evidence` probe check) was
  capped or failed, so `refs` may be short.
  """

  alias CqGrader.Ref

  @doc """
  `{verdict, detail}` for the answer's citations, where `detail` holds `basis`,
  `recall`, `precision`, `cited`, `unbacked` and `qualifying` (counts) as they apply.
  `thresholds` is `%{recall: r, precision: p}`.
  """
  @spec score(map(), AshAcceptance.AgentRun.t(), map(), map()) ::
          {:in | :out | :unknown, map()}
  def score(answer, run, key, thresholds) do
    evidence = key["evidence"]

    cond do
      evidence["basis"] == "none" ->
        {:in, %{"basis" => "none"}}

      is_nil(run.refs) ->
        {:unknown, %{"basis" => evidence["basis"], "why" => "the run recorded no refs"}}

      reason = short_reread(run) ->
        {:unknown, %{"basis" => evidence["basis"], "why" => reason}}

      true ->
        measured(evidence, cited(answer, run), thresholds)
    end
  end

  defp cited(answer, run) do
    returned = run.refs |> Enum.flat_map(&ok_key/1) |> MapSet.new()
    refs = if is_list(answer["refs"]), do: answer["refs"], else: []
    keys = refs |> Enum.map(&Ref.source_key/1) |> Enum.uniq()
    named = for {:ok, k} <- keys, uniq: true, do: k
    unnamed = Enum.count(keys, &match?({:error, _}, &1))
    backed = Enum.filter(named, &MapSet.member?(returned, &1))

    %{backed: backed, total: length(named) + unnamed, unbacked: length(named) - length(backed)}
  end

  defp measured(%{"basis" => basis, "keys" => keys} = _evidence, cited, t) when is_list(keys) do
    qualifying = MapSet.new(keys)
    hits = Enum.count(cited.backed, &MapSet.member?(qualifying, &1))
    recall = ratio(hits, MapSet.size(qualifying))
    precision = ratio(hits, cited.total)

    verdict = if recall >= t.recall and precision >= t.precision, do: :in, else: :out

    {verdict,
     %{
       "basis" => basis,
       "recall" => recall,
       "precision" => precision,
       "qualifying" => MapSet.size(qualifying),
       "cited" => cited.total,
       "unbacked" => cited.unbacked
     }}
  end

  defp measured(%{"basis" => "aggregate", "sha256" => sha}, cited, t) do
    detail = %{"basis" => "aggregate", "cited" => cited.total, "unbacked" => cited.unbacked}

    cond do
      cited.total == length(cited.backed) and Ref.digest(cited.backed) == sha ->
        {:in, Map.merge(detail, %{"recall" => 1.0, "precision" => 1.0})}

      t.recall >= 1.0 and t.precision >= 1.0 ->
        {:out, Map.put(detail, "why", "the cited set does not hash to the key's digest")}

      true ->
        {:unknown, Map.put(detail, "why", "only the digest is known; nearness is not measured")}
    end
  end

  # The fixture's asker records its re-read as a probe check `evidence` whose output
  # says whether it was capped or a re-read failed.
  defp short_reread(run) do
    with %{} = check <- Enum.find(run.checks || [], &(&1["id"] == "evidence")),
         {:ok, %{} = output} <- Jason.decode(check["output"] || "") do
      cond do
        output["capped"] == true -> "the run's evidence re-read reached its cap"
        output["errors"] not in [nil, []] -> "a re-read of the run's evidence failed"
        true -> nil
      end
    else
      _ -> nil
    end
  end

  defp ok_key(ref) do
    case Ref.source_key(ref) do
      {:ok, key} -> [key]
      {:error, _} -> []
    end
  end

  defp ratio(_n, 0), do: 1.0
  defp ratio(n, d), do: n / d
end
