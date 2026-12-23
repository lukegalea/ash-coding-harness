defmodule Fixture.Ask.Answer do
  @moduledoc """
  The asker's final answer to one question: a JSON object with exactly three keys.

    * `answer`: the value (a number, a string, a list, a list of rows), or `null` when
      the data cannot answer;
    * `refs`: the source keys of the rows the answer rests on, each exactly as a row's
      `origins` show it (`source_record_id`, `source=..;stream=..;external_id=..;region=..`);
    * `gap`: `null`, or why the data cannot answer: one of `gap_kinds/0`.

  Exactly one of `answer` and `gap` is set. **An answer cites**: one that is not a gap
  and not empty (`0`, `[]`, `""`, `{}`) has at least one source key in `refs`. Every
  competency question with an answer needs evidence (`min_evidence.basis` is `none` only
  for a gap question), so the rule holds for every question the asker is given. Anything
  else does not cast, and the run asks the model again, saying what was wrong.

  The record writes each cited key as its address (`Fixture.Ask.Address`); the model only
  copies what it was shown.
  """
  use Ash.Type

  @gap_kinds ~w(unreadable failed erased not_recorded archived)
  @keys ~w(answer refs gap)

  @doc "The gap kinds an answer may name."
  @spec gap_kinds() :: [String.t()]
  def gap_kinds, do: @gap_kinds

  @impl true
  def storage_type(_constraints), do: :map

  @impl true
  def cast_input(nil, _constraints), do: {:ok, nil}
  def cast_input(value, _constraints), do: check(value)

  @impl true
  def cast_stored(nil, _constraints), do: {:ok, nil}
  def cast_stored(value, _constraints), do: check(value)

  @impl true
  def dump_to_native(nil, _constraints), do: {:ok, nil}

  def dump_to_native(value, _constraints) do
    case check(value) do
      {:ok, answer} -> {:ok, answer}
      {:error, _message} -> :error
    end
  end

  @doc """
  `value` as an answer, or what is wrong with it. `cites?: false` drops only the rule that
  an answer cites, for reading what a run said after its answer was refused.
  """
  @spec check(term(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def check(value, opts \\ [])

  def check(%{} = value, opts) do
    value = Map.new(value, fn {k, v} -> {to_string(k), v} end)

    case problems(value) ++ citing(value, Keyword.get(opts, :cites?, true)) do
      [] -> {:ok, Map.take(value, @keys)}
      problems -> {:error, Enum.join(problems, "; ")}
    end
  end

  def check(_value, _opts),
    do: {:error, ~s(the answer must be one JSON object with the keys "answer", "refs" and "gap")}

  @doc "Whether `value` is an empty answer (`0`, `[]`, `\"\"` or `{}`), which may cite nothing."
  @spec empty?(term()) :: boolean()
  def empty?(value), do: value in [0, [], "", %{}]

  defp citing(%{"answer" => answer, "refs" => []}, true)
       when not is_nil(answer) do
    if empty?(answer),
      do: [],
      else: [
        ~s("refs" is empty: cite the source_record_id of every row the answer rests on, ) <>
          "copied from the rows' origins; a count or an aggregate shows no rows, so read the " <>
          "same filter as rows to cite them"
      ]
  end

  defp citing(_value, _cites?), do: []

  defp problems(value) do
    extra = Map.keys(value) -- @keys
    missing = @keys -- Map.keys(value)

    [
      extra != [] && "unknown keys: #{Enum.join(Enum.sort(extra), ", ")}",
      missing != [] && "missing keys: #{Enum.join(missing, ", ")}",
      not refs?(value["refs"]) &&
        ~s("refs" must be a list of source keys, each a source_record_id as the rows show it ) <>
          "(source=..;stream=..;external_id=..;region=..)",
      not (is_nil(value["gap"]) or value["gap"] in @gap_kinds) &&
        ~s("gap" must be null or one of #{Enum.join(@gap_kinds, ", ")}),
      (missing == [] and is_nil(value["answer"]) == is_nil(value["gap"])) &&
        ~s(set exactly one of "answer" and "gap")
    ]
    |> Enum.filter(&is_binary/1)
  end

  defp refs?(refs), do: is_list(refs) and Enum.all?(refs, &Fixture.Ask.Address.source_key?/1)
end
