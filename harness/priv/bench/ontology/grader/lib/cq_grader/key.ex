defmodule CqGrader.Key do
  @moduledoc """
  The key a CQ draw is graded against: one JSON object per key file, written by the
  oracle, never by the app under test. A run record pins the file's SHA-256 at draw
  time; the grader re-checks that hash on the bytes it reads.

      {"format": 1, "cq": "open-loans", "answer_type": "count",
       "answer": 12, "gap": null,
       "evidence": {"basis": "rows", "keys": ["source=...;stream=...;external_id=...;region=..."]},
       "population": 40, "slot_values_exist": true}

  | Field | What |
  |---|---|
  | `answer` | the expected answer; `null` only for a `gap` CQ |
  | `gap` | for a `gap` CQ, the gap kind a correct answer names; otherwise `null` |
  | `evidence` | `basis` `rows` with every qualifying source key; `aggregate` with the `sha256` digest (`CqGrader.Ref.digest/1`) and `count` of the qualifying set, and optionally its `keys`; or `none` |
  | `population` | optional: how many entities the answer is drawn from (the `answer_not_population` check) |
  | `slot_values_exist` | optional: whether every drawn slot value names a row in the source (the `slot_value_exists` check) |

  The answer's shape follows the answer type: an integer for `count`, a list of
  identifiers for `set`, a list whose items are identifiers or lists of tied
  identifiers for `ranked`, `%{"columns" => [..], "rows" => [[..]]}` for `table`, a
  number for `ratio` and `duration` (in the template's tolerance unit), a string for
  `label`.

  The object is closed: an unknown field is a problem, as is a key that does not fit
  its template. A key with a problem grades nothing: the CQ is `unknown`, never `in`.
  """

  alias CqGrader.Ref

  @answer_types ~w(count set ranked table ratio duration label gap)
  @gap_kinds ~w(unreadable failed erased not_recorded archived)
  @fields ~w(format cq answer_type answer gap evidence population slot_values_exist)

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

  @doc "The key with its evidence keys canonical, or every problem found."
  @spec validate(map()) :: {:ok, map()} | {:error, [String.t()]}
  def validate(%{} = key) do
    {evidence, evidence_problems} = evidence(key["evidence"])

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
        ] ++ gap_problems(key) ++ evidence_problems ++ [empty_rows_problem(key, evidence)]

    case Enum.filter(problems, &is_binary/1) do
      [] -> {:ok, Map.put(key, "evidence", evidence)}
      problems -> {:error, problems}
    end
  end

  def validate(_), do: {:error, ["a key must be a JSON object"]}

  @doc """
  Why `key` does not fit `template` (a `cq.schema.json` record), as messages; `[]`
  when it fits. Every stream an evidence key names must be one the template's
  `min_evidence` names.
  """
  @spec misfit(map(), map()) :: [String.t()]
  def misfit(key, template) do
    min = template["min_evidence"] || %{}
    streams = min["streams"] || []
    evidence = key["evidence"]

    foreign =
      for k <- evidence_keys(evidence),
          Ref.stream(k) not in streams,
          uniq: true,
          do: Ref.stream(k)

    [
      key["cq"] != template["id"] && "the key is for #{key["cq"]}, not #{template["id"]}",
      key["answer_type"] != template["answer_type"] &&
        "the key's answer_type #{key["answer_type"]} is not the template's #{template["answer_type"]}",
      evidence["basis"] != min["basis"] &&
        "the key's evidence basis #{evidence["basis"]} is not the template's #{min["basis"]}",
      foreign != [] &&
        "the key cites streams the template does not name: #{Enum.join(foreign, ", ")}",
      (template["answer_type"] == "gap" and key["gap"] != template["expected_gap"]) &&
        "the key's gap #{inspect(key["gap"])} is not the template's #{inspect(template["expected_gap"])}"
    ]
    |> Enum.filter(&is_binary/1)
  end

  @doc "The source keys an evidence object lists (none for a digest without keys)."
  @spec evidence_keys(map()) :: [Ref.key()]
  def evidence_keys(%{"keys" => keys}) when is_list(keys), do: keys
  def evidence_keys(_), do: []

  # An oracle that collected no evidence must not write a key every citation (none
  # included) satisfies: a `rows` basis lists its keys unless the answer is empty.
  # A count is not held to as many keys as it counts, since one counted row can be
  # backed by rows of several streams.
  defp empty_rows_problem(key, %{"basis" => "rows", "keys" => []}) do
    not empty_answer?(key["answer_type"], key["answer"]) &&
      "evidence: a rows basis lists the qualifying keys of a non-empty answer"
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
    {keys, problems} = canonical_keys(e["keys"])
    extra = Enum.map(Map.keys(e) -- ~w(basis keys), &"evidence: unknown field #{&1}")
    missing = if is_list(e["keys"]), do: [], else: ["evidence: rows lists its keys"]
    {Map.put(e, "keys", keys), extra ++ missing ++ problems}
  end

  defp evidence(%{"basis" => "aggregate"} = e) do
    extra = Enum.map(Map.keys(e) -- ~w(basis sha256 count keys), &"evidence: unknown field #{&1}")

    {keys, key_problems} =
      if Map.has_key?(e, "keys"), do: canonical_keys(e["keys"]), else: {nil, []}

    problems =
      [
        not (is_binary(e["sha256"]) and e["sha256"] =~ ~r/\A[0-9a-f]{64}\z/) &&
          "evidence: an aggregate gives the sha256 digest of its qualifying set",
        not (is_integer(e["count"]) and e["count"] >= 0) &&
          "evidence: an aggregate gives the count of its qualifying set",
        (is_list(keys) and key_problems == [] and Ref.digest(keys) != e["sha256"]) &&
          "evidence: the listed keys do not hash to the stated sha256",
        (is_list(keys) and key_problems == [] and length(Enum.uniq(keys)) != e["count"]) &&
          "evidence: the listed keys are not the stated count"
      ]

    e = if is_list(keys), do: Map.put(e, "keys", keys), else: e
    {e, extra ++ key_problems ++ problems}
  end

  defp evidence(other),
    do:
      {%{},
       ["evidence must be an object with basis rows, aggregate or none (got #{inspect(other)})"]}

  defp canonical_keys(keys) when is_list(keys) do
    {ok, bad} =
      keys
      |> Enum.map(&Ref.source_key/1)
      |> Enum.split_with(&match?({:ok, _}, &1))

    {Enum.map(ok, &elem(&1, 1)), Enum.map(bad, fn {:error, why} -> "evidence: #{why}" end)}
  end

  defp canonical_keys(_), do: {[], ["evidence: keys must be a list"]}

  defp short(hash) when is_binary(hash), do: String.slice(hash, 0, 12)
  defp short(other), do: inspect(other)
end
