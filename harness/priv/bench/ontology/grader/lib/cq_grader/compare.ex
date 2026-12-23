defmodule CqGrader.Compare do
  @moduledoc """
  An asker's answer compared with its key, by the template's answer type, `normalise`
  and `tolerance` (`../cq/cq.schema.json`).

  | Answer type | In when |
  |---|---|
  | `count` | the same integer |
  | `set` | the same identifiers, in any order, each once |
  | `ranked` | the same items in the same order; a tie group matches the same identifiers in any order |
  | `table` | the same columns (in any order) and the same rows, as a multiset unless `order` is `significant` |
  | `ratio`, `duration` | a number within the tolerance (exact when it is `null`) |
  | `label` | the same identifier |
  | `gap` | no answer, and the gap kind the key names |

  `identifier` normalises strings (`exact`, `trim`, `case_fold`), and integers are read
  as their decimal string where an identifier is expected. A member that is a record (a
  `set` or `ranked` answer over records lists addresses) is compared as the record its
  address names (`CqGrader.Address.record/1`), whatever `identifier` says: an address
  is never trimmed or case-folded. `decimal_scale` rounds every
  number before it is compared. A tolerance holds when every bound it gives (`abs`,
  `rel` of the key's value) holds.

  A non-gap key answered with a gap, or an answer of the wrong shape, is `out`: the
  asker answered, and the answer is wrong.
  """

  alias CqGrader.Address

  @doc """
  `{:in | :out, detail}` for `answer` (the asker's `%{"answer", "refs", "gap"}`) against
  `key` under `template`.
  """
  @spec verdict(map(), map(), map()) :: {:in | :out, String.t()}
  def verdict(template, %{} = answer, key) do
    got = answer["answer"]
    gap = answer["gap"]

    cond do
      key["answer_type"] == "gap" ->
        if is_nil(got) and gap == key["gap"],
          do: {:in, "the gap #{gap}, as the key says"},
          else: {:out, "the key is the gap #{key["gap"]}; the answer was #{describe(answer)}"}

      not is_nil(gap) ->
        {:out, "the answer is the gap #{inspect(gap)}; the key has an answer"}

      true ->
        typed(template["answer_type"], got, key["answer"], options(template))
    end
  end

  defp options(template) do
    normalise = template["normalise"] || %{}

    %{
      identifier: normalise["identifier"] || "exact",
      scale: normalise["decimal_scale"],
      ordered?: normalise["order"] == "significant",
      tolerance: template["tolerance"]
    }
  end

  defp typed("count", got, want, _o) when is_integer(got),
    do: same(got == want, "count #{got}", "count #{got}, the key is #{want}")

  defp typed("set", got, want, o) when is_list(got) do
    if Enum.all?(got, &scalar?/1) do
      got_ids = Enum.map(got, &ident(&1, o))
      want_ids = Enum.map(want, &ident(&1, o))

      cond do
        length(Enum.uniq(got_ids)) != length(got_ids) ->
          {:out, "the set lists an identifier twice"}

        MapSet.new(got_ids) == MapSet.new(want_ids) ->
          {:in, "the same #{length(want_ids)} identifiers"}

        true ->
          missing = MapSet.difference(MapSet.new(want_ids), MapSet.new(got_ids))
          extra = MapSet.difference(MapSet.new(got_ids), MapSet.new(want_ids))
          {:out, "#{MapSet.size(missing)} missing, #{MapSet.size(extra)} not in the key"}
      end
    else
      {:out, "a set answer lists identifiers"}
    end
  end

  defp typed("ranked", got, want, o) when is_list(got) do
    if Enum.all?(got, &rank_item?/1),
      do: same(ranks(got, o) == ranks(want, o), "the same ranking", "a different ranking"),
      else: {:out, "a ranked answer lists identifiers or tie groups"}
  end

  defp typed("table", %{"columns" => cols, "rows" => rows}, want, o)
       when is_list(cols) and is_list(rows) do
    want_cols = Enum.map(want["columns"], &ident(&1, o))
    got_cols = Enum.map(cols, &ident(&1, o))

    cond do
      Enum.sort(got_cols) != Enum.sort(want_cols) or
          length(Enum.uniq(got_cols)) != length(got_cols) ->
        {:out, "the columns are not the key's"}

      not Enum.all?(rows, &(is_list(&1) and length(&1) == length(cols))) ->
        {:out, "a row is not as long as the columns"}

      true ->
        order = Enum.map(want_cols, fn c -> Enum.find_index(got_cols, &(&1 == c)) end)
        got_rows = Enum.map(rows, fn row -> Enum.map(order, &Enum.at(row, &1)) end)
        table_rows(got_rows, want["rows"], o)
    end
  end

  defp typed(type, got, want, o) when type in ~w(ratio duration) and is_number(got) do
    same(near?(got, want, o), "#{got} is within the tolerance", "#{got}, the key is #{want}")
  end

  defp typed("label", got, want, o) when is_binary(got) or is_integer(got),
    do: same(ident(got, o) == ident(want, o), "the same label", "a different label")

  defp typed(type, got, _want, _o),
    do: {:out, "#{inspect(got, limit: 5)} is not a #{type} answer"}

  defp table_rows(got, want, o) do
    cond do
      length(got) != length(want) ->
        {:out, "#{length(got)} rows, the key has #{length(want)}"}

      o.ordered? ->
        same(
          Enum.zip(got, want) |> Enum.all?(fn {g, w} -> row_match?(g, w, o) end),
          "the same rows in order",
          "the rows differ"
        )

      true ->
        same(match_all?(want, got, o), "the same rows", "the rows differ")
    end
  end

  # Every key row takes one answer row it matches; a row matches at most one.
  defp match_all?([], [], _o), do: true

  defp match_all?([w | rest], got, o) do
    Enum.with_index(got)
    |> Enum.any?(fn {g, i} ->
      row_match?(g, w, o) and match_all?(rest, List.delete_at(got, i), o)
    end)
  end

  defp row_match?(got, want, o) do
    Enum.zip(got, want)
    |> Enum.all?(fn
      {g, w} when is_number(g) and is_number(w) -> near?(g, w, o)
      {g, w} when is_number(g) or is_number(w) -> false
      {g, w} -> scalar?(g) and scalar?(w) and ident(g, o) == ident(w, o)
    end)
  end

  defp ranks(items, o) do
    Enum.map(items, fn
      group when is_list(group) -> group |> Enum.map(&ident(&1, o)) |> Enum.sort()
      item -> [ident(item, o)]
    end)
  end

  defp near?(got, want, o) do
    g = scale(got, o.scale)
    w = scale(want, o.scale)

    case o.tolerance do
      nil ->
        g == w

      tolerance ->
        diff = abs(g - w)

        (is_nil(tolerance["abs"]) or diff <= tolerance["abs"]) and
          (is_nil(tolerance["rel"]) or diff <= tolerance["rel"] * abs(w))
    end
  end

  defp scale(n, nil), do: n * 1.0
  defp scale(n, digits), do: Float.round(n * 1.0, digits)

  defp ident(v, o) when is_integer(v), do: ident(Integer.to_string(v), o)

  defp ident("https://" <> _ = v, o) do
    case Address.record(v) do
      {:ok, record} -> {:record, record}
      {:error, _} -> plain(v, o)
    end
  end

  defp ident(v, o) when is_binary(v), do: plain(v, o)

  defp ident(v, _o), do: {:not_an_identifier, v}

  defp plain(v, o) do
    case o.identifier do
      "exact" -> v
      "trim" -> String.trim(v)
      "case_fold" -> v |> String.trim() |> String.downcase()
    end
  end

  defp scalar?(v), do: is_binary(v) or is_integer(v)
  defp rank_item?([_ | _] = group), do: Enum.all?(group, &scalar?/1)
  defp rank_item?(v), do: scalar?(v)

  defp same(true, yes, _no), do: {:in, yes}
  defp same(false, _yes, no), do: {:out, no}

  defp describe(%{"answer" => nil, "gap" => gap}), do: "the gap #{inspect(gap)}"
  defp describe(%{"answer" => got}), do: "the answer #{inspect(got, limit: 5)}"
end
