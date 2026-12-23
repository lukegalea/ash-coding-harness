defmodule Fixture.Ask.Answer do
  @moduledoc """
  The asker's final answer to one question: a JSON object with exactly three keys.

    * `answer`: the value (a number, a string, a list, a list of rows), or `null` when
      the data cannot answer;
    * `refs`: the source keys of the rows the answer rests on, as the rows' `origins`
      name them (`source_record_id`); `[]` when it rests on none;
    * `gap`: `null`, or why the data cannot answer: one of `gap_kinds/0`.

  Exactly one of `answer` and `gap` is set. Anything else does not cast, and the run
  asks the model again, saying what was wrong.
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

  @doc "`value` as an answer, or what is wrong with it."
  @spec check(term()) :: {:ok, map()} | {:error, String.t()}
  def check(%{} = value) do
    value = Map.new(value, fn {k, v} -> {to_string(k), v} end)

    case problems(value) do
      [] -> {:ok, Map.take(value, @keys)}
      problems -> {:error, Enum.join(problems, "; ")}
    end
  end

  def check(_value),
    do: {:error, ~s(the answer must be one JSON object with the keys "answer", "refs" and "gap")}

  defp problems(value) do
    extra = Map.keys(value) -- @keys
    missing = @keys -- Map.keys(value)

    [
      extra != [] && "unknown keys: #{Enum.join(Enum.sort(extra), ", ")}",
      missing != [] && "missing keys: #{Enum.join(missing, ", ")}",
      not refs?(value["refs"]) && ~s("refs" must be a list of source keys, as strings),
      not (is_nil(value["gap"]) or value["gap"] in @gap_kinds) &&
        ~s("gap" must be null or one of #{Enum.join(@gap_kinds, ", ")}),
      (missing == [] and is_nil(value["answer"]) == is_nil(value["gap"])) &&
        ~s(set exactly one of "answer" and "gap")
    ]
    |> Enum.filter(&is_binary/1)
  end

  defp refs?(refs), do: is_list(refs) and Enum.all?(refs, &is_binary/1)
end
