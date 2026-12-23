defmodule CqGrader.Key do
  @moduledoc """
  The key a CQ draw is graded against: one JSON object per key file, written by the
  oracle, never by the app under test. A run record pins the file's SHA-256 at draw
  time; the grader re-checks that hash on the bytes it reads.

      {"format": 1, "cq": "open-loans", "answer_type": "count",
       "answer": 12, "gap": null,
       "slice": {"base": "https://library.example/dev-1", "sha256": "..."},
       "evidence": {"basis": "rows", "addresses": ["https://library.example/dev-1/loan/L0001", "..."]},
       "population": 40, "slot_values_exist": true}

  | Field | What |
  |---|---|
  | `answer` | the expected answer; `null` only for a `gap` CQ |
  | `gap` | for a `gap` CQ, the gap kind a correct answer names; otherwise `null` |
  | `slice` | the slice the draw's addresses resolve in: its `base` (`https://<authority>/<slice_id>`) and the `sha256` digest of its record addresses (`CqGrader.Slice`); required unless the basis is `none` |
  | `evidence` | `basis` `rows` with the address of every qualifying record (the minimal support); `aggregate` with the `sha256` digest (`CqGrader.Address.digest/1`) and `count` of the qualifying set, and optionally its `addresses`; or `none` |
  | `population` | optional: how many entities the answer is drawn from (the `answer_not_population` check) |
  | `slot_values_exist` | optional: whether every drawn slot value names a row in the source (the `slot_value_exists` check) |

  The answer's shape follows the answer type: an integer for `count`, a list of
  identifiers for `set`, a list whose items are identifiers or lists of tied
  identifiers for `ranked`, `%{"columns" => [..], "rows" => [[..]]}` for `table`, a
  number for `ratio` and `duration` (in the template's tolerance unit), a string for
  `label`. A `set` or `ranked` answer whose members are records lists their addresses.

  Evidence addresses are put in the canonical form of the record they name
  (`CqGrader.Address.record/1`), and each must be under the key's slice base.

  The object is closed: an unknown field is a problem, as is a key that does not fit
  its template. A key with a problem grades nothing: the CQ is `unknown`, never `in`.
  """

  alias CqGrader.Address

  @answer_types ~w(count set ranked table ratio duration label gap)
  @gap_kinds ~w(unreadable failed erased not_recorded archived)
  @fields ~w(format cq answer_type answer gap evidence population slot_values_exist slice)

  @doc "The gap kinds a key or an answer may name (`AshProvenance.Gap`)."
  @spec gap_kinds() :: [String.t()]
  def gap_kinds, do: @gap_kinds

  @doc """
  The key in `bytes`, checked against `sha256` (the hash the run record pinned).
  `{:error, problems}` when the bytes moved, do not parse, or the key is malformed.
  """
  @spec read(binary(), String.t()) :: {:ok, map()} | {:error, [String.t()]}
  def read(bytes, sha256) when is_binary(bytes) do
    actual = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

    if actual != sha256 do
      {:error, ["key file changed since admission (sha256 #{short(sha256)} -> #{short(actual)})"]}
    else
      case Jason.decode(bytes) do
        {:ok, %{} = key} -> validate(key)
        {:ok, _} -> {:error, ["a key must be a JSON object"]}
        {:error, e} -> {:error, ["key is not JSON (#{Exception.message(e)})"]}
      end
    end
  end

  @doc "The key with its evidence addresses canonical, or every problem found."
  @spec validate(map()) :: {:ok, map()} | {:error, [String.t()]}
  def validate(%{} = key) do
    {evidence, evidence_problems} = evidence(key["evidence"])
    slice_problems = slice_problems(key["slice"], evidence)

    problems =
      Enum.map(Map.keys(key) -- @fields, &"unknown field #{&1}") ++
        [
          key["format"] != 1 && "format must be 1",
          not (is_binary(key["cq"]) and key["cq"] != "") && "cq must name the template",
          key["answer_type"] not in @answer_types &&
            "answer_type must be one of #{Enum.join(@answer_types, ", ")}",
          not (is_nil(key["population"]) or
                 (is_integer(key["population"]) and key["population"] >= 0)) &&
            "population must be a non-negative integer",
          not (is_nil(key["slot_values_exist"]) or is_boolean(key["slot_values_exist"])) &&
            "slot_values_exist must be a boolean"
        ] ++
        gap_problems(key) ++
        slice_problems ++ evidence_problems ++ [empty_rows_problem(key, evidence)]

    case Enum.filter(problems, &is_binary/1) do
      [] -> {:ok, Map.put(key, "evidence", evidence)}
      problems -> {:error, problems}
    end
  end

  def validate(_), do: {:error, ["a key must be a JSON object"]}

  @doc """
  Why `key` does not fit `template` (a `cq.schema.json` record), as messages; `[]`
  when it fits. Every type an evidence address names must be one of the template's
  `min_evidence.types`, and an `over_cite` cap must hold the minimal support.
  """
  @spec misfit(map(), map()) :: [String.t()]
  def misfit(key, template) do
    min = template["min_evidence"] || %{}
    types = min["types"] || []
    evidence = key["evidence"]

    foreign =
      for a <- evidence_addresses(evidence),
          Address.type(a) not in types,
          uniq: true,
          do: Address.type(a)

    [
      key["cq"] != template["id"] && "the key is for #{key["cq"]}, not #{template["id"]}",
      key["answer_type"] != template["answer_type"] &&
        "the key's answer_type #{key["answer_type"]} is not the template's #{template["answer_type"]}",
      evidence["basis"] != min["basis"] &&
        "the key's evidence basis #{evidence["basis"]} is not the template's #{min["basis"]}",
      foreign != [] &&
        "the key cites types the template does not name: #{Enum.join(foreign, ", ")}",
      over_cite_problem(min["over_cite"], support_size(evidence)),
      (template["answer_type"] == "gap" and key["gap"] != template["expected_gap"]) &&
        "the key's gap #{inspect(key["gap"])} is not the template's #{inspect(template["expected_gap"])}"
    ]
    |> Enum.filter(&is_binary/1)
  end

  @doc "The addresses an evidence object lists (none for a digest without addresses)."
  @spec evidence_addresses(map()) :: [Address.t()]
  def evidence_addresses(%{"addresses" => addresses}) when is_list(addresses), do: addresses
  def evidence_addresses(_), do: []

  @doc """
  The size of the minimal support: how many qualifying records the evidence names, or
  the count an aggregate gives; `0` for `none`.
  """
  @spec support_size(map()) :: non_neg_integer()
  def support_size(%{"addresses" => addresses}) when is_list(addresses), do: length(addresses)
  def support_size(%{"count" => count}) when is_integer(count), do: count
  def support_size(_), do: 0

  @doc """
  The most addresses evidence may hold under `over_cite` (a template's
  `min_evidence.over_cite`) for a minimal support of `size`: `max(floor, factor ×
  size)`. `nil` when there is no cap.
  """
  @spec cap(map() | nil, non_neg_integer()) :: non_neg_integer() | nil
  def cap(nil, _size), do: nil
  def cap(%{"factor" => factor, "floor" => floor}, size), do: max(floor, factor * size)

  defp over_cite_problem(nil, _size), do: false

  defp over_cite_problem(%{"factor" => f, "floor" => fl} = over_cite, size)
       when is_integer(f) and is_integer(fl) do
    cap = cap(over_cite, size)

    cond do
      cap < size -> "the over_cite cap #{cap} is below the minimal support (#{size} addresses)"
      f < 1 or fl < 1 -> "over_cite gives a positive integer factor and floor"
      true -> false
    end
  end

  defp over_cite_problem(other, _size),
    do: "over_cite must give a positive integer factor and floor (got #{inspect(other)})"

  # An oracle that collected no evidence must not write a key every citation (none
  # included) satisfies: a `rows` basis lists its addresses unless the answer is empty.
  # A count is not held to as many addresses as it counts, since one counted record can
  # be backed by records of several types.
  defp empty_rows_problem(key, %{"basis" => "rows", "addresses" => []}) do
    not empty_answer?(key["answer_type"], key["answer"]) &&
      "evidence: a rows basis lists the qualifying addresses of a non-empty answer"
  end

  defp empty_rows_problem(_key, _evidence), do: false

  defp empty_answer?("count", 0), do: true
  defp empty_answer?(type, []) when type in ~w(set ranked), do: true
  defp empty_answer?("table", %{"rows" => []}), do: true
  defp empty_answer?(_type, _answer), do: false

  defp gap_problems(%{"answer_type" => "gap"} = key) do
    [
      key["gap"] not in @gap_kinds &&
        "a gap key names its gap kind (#{Enum.join(@gap_kinds, ", ")})",
      not is_nil(key["answer"]) && "a gap key has no answer",
      match?(%{"basis" => b} when b != "none", key["evidence"]) &&
        "a gap key's evidence basis is none"
    ]
  end

  defp gap_problems(key) do
    [
      not is_nil(key["gap"]) && "only a gap key names a gap",
      if(is_nil(key["answer"]),
        do: "a key with no answer grades nothing",
        else: shape_problem(key["answer_type"], key["answer"])
      )
    ]
  end

  defp shape_problem("count", n) when is_integer(n) and n >= 0, do: false

  defp shape_problem("set", list) when is_list(list),
    do: not Enum.all?(list, &scalar?/1) && "a set key lists identifiers"

  defp shape_problem("ranked", list) when is_list(list),
    do: not Enum.all?(list, &rank_item?/1) && "a ranked key lists identifiers or tie groups"

  defp shape_problem(t, n) when t in ~w(ratio duration) and is_number(n), do: false
  defp shape_problem("label", s) when is_binary(s) and s != "", do: false

  defp shape_problem("table", %{"columns" => [_ | _] = cols, "rows" => rows} = t)
       when is_list(rows) and map_size(t) == 2 do
    not (Enum.all?(cols, &is_binary/1) and
           Enum.all?(rows, &(is_list(&1) and length(&1) == length(cols)))) &&
      "a table key's rows are lists as long as its columns"
  end

  defp shape_problem(type, _answer), do: "the key's answer is not a #{type} answer"

  defp scalar?(v), do: is_binary(v) or is_integer(v)
  defp rank_item?([_ | _] = group), do: Enum.all?(group, &scalar?/1)
  defp rank_item?(v), do: scalar?(v)

  defp evidence(%{"basis" => "none"} = e) do
    {e, Enum.map(Map.keys(e) -- ["basis"], &"evidence: unknown field #{&1}")}
  end

  defp evidence(%{"basis" => "rows"} = e) do
    {addresses, problems} = canonical(e["addresses"])
    extra = Enum.map(Map.keys(e) -- ~w(basis addresses), &"evidence: unknown field #{&1}")

    missing =
      if is_list(e["addresses"]), do: [], else: ["evidence: rows lists its addresses"]

    {Map.put(e, "addresses", addresses), extra ++ missing ++ problems}
  end

  defp evidence(%{"basis" => "aggregate"} = e) do
    extra =
      Enum.map(Map.keys(e) -- ~w(basis sha256 count addresses), &"evidence: unknown field #{&1}")

    {listed, listed_problems} =
      if Map.has_key?(e, "addresses"), do: canonical(e["addresses"]), else: {nil, []}

    problems =
      [
        not (is_binary(e["sha256"]) and e["sha256"] =~ ~r/\A[0-9a-f]{64}\z/) &&
          "evidence: an aggregate gives the sha256 digest of its qualifying set",
        not (is_integer(e["count"]) and e["count"] >= 0) &&
          "evidence: an aggregate gives the count of its qualifying set",
        (is_list(listed) and listed_problems == [] and Address.digest(listed) != e["sha256"]) &&
          "evidence: the listed addresses do not hash to the stated sha256",
        (is_list(listed) and listed_problems == [] and length(listed) != e["count"]) &&
          "evidence: the listed addresses are not the stated count"
      ]

    e = if is_list(listed), do: Map.put(e, "addresses", listed), else: e
    {e, extra ++ listed_problems ++ problems}
  end

  defp evidence(other),
    do:
      {%{},
       ["evidence must be an object with basis rows, aggregate or none (got #{inspect(other)})"]}

  defp canonical(addresses) when is_list(addresses) do
    {ok, bad} =
      addresses
      |> Enum.map(&Address.record/1)
      |> Enum.split_with(&match?({:ok, _}, &1))

    {ok |> Enum.map(&elem(&1, 1)) |> Enum.uniq(),
     Enum.map(bad, fn {:error, why} -> "evidence: #{why}" end)}
  end

  defp canonical(_), do: {[], ["evidence: addresses must be a list"]}

  # A key whose evidence is cited needs the slice its addresses resolve in, and every
  # address it lists is under that slice's base.
  defp slice_problems(nil, %{"basis" => "none"}), do: []

  defp slice_problems(nil, _evidence),
    do: ["slice: a key whose evidence is cited gives the slice it resolves in"]

  defp slice_problems(%{} = slice, evidence) do
    base = slice["base"]

    elsewhere =
      for a <- evidence_addresses(evidence),
          is_binary(base),
          not String.starts_with?(a, base <> "/"),
          do: a

    Enum.map(Map.keys(slice) -- ~w(base sha256), &"slice: unknown field #{&1}") ++
      [
        not Address.base?(base) && "slice: base must be https://<authority>/<slice_id>",
        not (is_binary(slice["sha256"]) and slice["sha256"] =~ ~r/\A[0-9a-f]{64}\z/) &&
          "slice: sha256 is the digest of the slice's record addresses",
        (Address.base?(base) and elsewhere != []) &&
          "evidence: #{length(elsewhere)} addresses are outside the slice #{base}"
      ]
  end

  defp slice_problems(other, _evidence),
    do: ["slice must be an object with base and sha256 (got #{inspect(other)})"]

  defp short(hash) when is_binary(hash), do: String.slice(hash, 0, 12)
  defp short(other), do: inspect(other)
end
