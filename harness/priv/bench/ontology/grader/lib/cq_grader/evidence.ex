defmodule CqGrader.Evidence do
  @moduledoc """
  The evidence an answer cites, scored at addresses (`CqGrader.Address`) against the
  key's qualifying set, the minimal support (`CqGrader.Key`).

  What counts as cited is the answer's own `refs`, each read as the record it names, so
  two citations of one record (at two instants, or of two attributes) are one. Three
  rules hold whatever the thresholds:

    * **every address resolves in the slice** (`CqGrader.Slice`): a citation that is not
      an address, is outside the slice, or names no record the slice holds (a surrogate
      id the app under test made up is one) makes the evidence `out`;
    * **with `over_cite`** (`min_evidence.over_cite` in the template), the evidence holds
      at most `max(floor, factor × |minimal support|)` addresses, every one a record the
      run's reads returned and of a type the template's `min_evidence.types` names, and
      it contains the minimal support: over the cap, a citation the reads did not
      return, one of another type, or short of the support, is `out`. The cap is the
      rule for over-citing then, so `:min_precision` is not applied;
    * **without `over_cite`** there is no cap: recall and precision are held to
      `:min_recall` and `:min_precision`.

  A citation the run's reads did not return (the run record's `refs`, read as records
  too) counts against precision and never for recall. The run record's `refs` are what
  an answer may cite, never what it cites, so they are not scored themselves.

    * `rows`, or `aggregate` with the qualifying addresses listed: recall is the share of
      qualifying records cited, precision the share of citations that qualify. With no
      qualifying record, recall is 1; with no citation, precision is 1 (recall carries
      it).
    * `aggregate` with only a digest: the cited set either hashes to it (recall and
      precision 1) or it does not. Without `over_cite`, a set that does not hash to it is
      `out` when both thresholds are 1 (they ask for the set itself) and `unknown`
      otherwise, since a digest says nothing about how near a set is. With `over_cite`,
      a cited set no larger than the support's `count` cannot contain the support and is
      `out`; a larger one inside the cap is `unknown`, since containment cannot be read
      from a digest.
    * `none`: nothing to cite, so `in`.

  The verdict is `unknown`, never `in`, when what it needs was not measured: the run
  recorded no `refs`, its own evidence re-read (the `evidence` probe check) was capped
  or failed, so `refs` may be short, or the slice's addresses were not given or are not
  the ones the key pinned, so resolution cannot be checked.
  """

  alias CqGrader.{Address, Key, Slice}

  @shown 3

  @doc """
  `{verdict, detail}` for the answer's citations, where `detail` holds `basis`,
  `recall`, `precision`, `cited`, `unbacked`, `unresolved`, `qualifying` and `cap` as
  they apply. `slice` is the slice's record addresses (see `CqGrader.Slice.new/2`), and
  `thresholds` is `%{recall: r, precision: p}`.
  """
  @spec score(map(), AshAcceptance.AgentRun.t(), map(), map(), [String.t()] | nil, map()) ::
          {:in | :out | :unknown, map()}
  def score(answer, run, key, template, slice, thresholds) do
    evidence = key["evidence"]
    basis = evidence["basis"]

    cond do
      basis == "none" ->
        {:in, %{"basis" => "none"}}

      is_nil(run.refs) ->
        {:unknown, %{"basis" => basis, "why" => "the run recorded no refs"}}

      reason = short_reread(run) ->
        {:unknown, %{"basis" => basis, "why" => reason}}

      true ->
        case Slice.new(slice, key["slice"]) do
          {:ok, slice} ->
            over_cite = get_in(template, ["min_evidence", "over_cite"])
            cap = Key.cap(over_cite, Key.support_size(evidence))
            types = get_in(template, ["min_evidence", "types"]) || []
            measured(evidence, cited(answer, run, slice, types), cap, thresholds)

          {:error, why} ->
            {:unknown,
             %{"basis" => basis, "why" => "#{why}, so whether the citations resolve is unknown"}}
        end
    end
  end

  defp cited(answer, run, slice, types) do
    returned = run.refs |> Enum.flat_map(&record/1) |> MapSet.new()
    refs = if is_list(answer["refs"]), do: Enum.uniq(answer["refs"]), else: []

    {resolved, unresolved} =
      Enum.reduce(refs, {[], []}, fn ref, {resolved, unresolved} ->
        case Address.record(ref) do
          {:ok, record} ->
            if Slice.resolves?(slice, record),
              do: {[record | resolved], unresolved},
              else: {resolved, [unresolved_reason(ref, slice) | unresolved]}

          {:error, why} ->
            {resolved, [why | unresolved]}
        end
      end)

    resolved = resolved |> Enum.reverse() |> Enum.uniq()
    backed = Enum.filter(resolved, &MapSet.member?(returned, &1))

    off_type =
      for r <- resolved, type = Address.type(r), type not in types, uniq: true, do: type

    %{
      backed: backed,
      total: length(resolved) + length(unresolved),
      unbacked: length(resolved) - length(backed),
      unresolved: Enum.reverse(unresolved),
      off_type: off_type
    }
  end

  defp unresolved_reason(ref, slice) do
    cond do
      not String.starts_with?(ref, slice.base <> "/") ->
        "#{ref} is outside the slice #{slice.base}"

      Address.surrogate_shaped?(ref) ->
        "#{ref} names no record in the slice (its id looks like a surrogate, not a source key)"

      true ->
        "#{ref} names no record in the slice"
    end
  end

  defp measured(evidence, cited, cap, t) do
    detail =
      %{
        "basis" => evidence["basis"],
        "cited" => cited.total,
        "unbacked" => cited.unbacked,
        "unresolved" => length(cited.unresolved)
      }
      |> put_cap(cap)

    cond do
      cited.unresolved != [] ->
        {:out, Map.put(detail, "why", unresolved_why(cited.unresolved))}

      cap != nil and cited.total > cap ->
        {:out, Map.put(detail, "why", "#{cited.total} addresses cited, over the cap of #{cap}")}

      cap != nil and cited.unbacked > 0 ->
        {:out,
         Map.put(
           detail,
           "why",
           "#{cited.unbacked} citations name records the run's reads did not return"
         )}

      cap != nil and cited.off_type != [] ->
        {:out,
         Map.put(
           detail,
           "why",
           "the evidence cites types the template does not name: #{Enum.join(cited.off_type, ", ")}"
         )}

      true ->
        support(evidence, cited, cap, t, detail)
    end
  end

  defp support(%{"addresses" => qualifying}, cited, cap, t, detail) when is_list(qualifying) do
    qualifying = MapSet.new(qualifying)
    hits = Enum.count(cited.backed, &MapSet.member?(qualifying, &1))
    recall = ratio(hits, MapSet.size(qualifying))
    precision = ratio(hits, cited.total)

    detail =
      Map.merge(detail, %{
        "recall" => recall,
        "precision" => precision,
        "qualifying" => MapSet.size(qualifying)
      })

    cond do
      cap != nil and recall < 1.0 ->
        {:out, Map.put(detail, "why", "the evidence does not contain the minimal support")}

      cap != nil ->
        {:in, detail}

      recall >= t.recall and precision >= t.precision ->
        {:in, detail}

      true ->
        {:out, detail}
    end
  end

  defp support(%{"basis" => "aggregate", "sha256" => sha} = evidence, cited, cap, t, detail) do
    count = evidence["count"]

    cond do
      cited.total == length(cited.backed) and Address.digest(cited.backed) == sha ->
        {:in, Map.merge(detail, %{"recall" => 1.0, "precision" => 1.0})}

      cap != nil and length(cited.backed) <= count ->
        {:out,
         Map.put(
           detail,
           "why",
           "#{length(cited.backed)} records cited that do not hash to the digest cannot contain the minimal support of #{count}"
         )}

      cap != nil ->
        {:unknown,
         Map.put(
           detail,
           "why",
           "only the digest is known, so whether the evidence contains the minimal support is not measured"
         )}

      t.recall >= 1.0 and t.precision >= 1.0 ->
        {:out, Map.put(detail, "why", "the cited set does not hash to the key's digest")}

      true ->
        {:unknown, Map.put(detail, "why", "only the digest is known; nearness is not measured")}
    end
  end

  defp put_cap(detail, nil), do: detail
  defp put_cap(detail, cap), do: Map.put(detail, "cap", cap)

  defp unresolved_why(unresolved) do
    shown = unresolved |> Enum.take(@shown) |> Enum.join("; ")
    more = length(unresolved) - @shown
    suffix = if more > 0, do: "; and #{more} more", else: ""
    "#{length(unresolved)} citations do not resolve in the slice: #{shown}#{suffix}"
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

  defp record(ref) do
    case Address.record(ref) do
      {:ok, record} -> [record]
      {:error, _} -> []
    end
  end

  defp ratio(_n, 0), do: 1.0
  defp ratio(n, d), do: n / d
end
