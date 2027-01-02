defmodule Harness.Induction.JudgePrompts.Evidence do
  @moduledoc """
  The recorded judge outcomes a judge-prompt search learns from.

  A bench arm records one JSON line per judged criterion — `{"clauses":
  [...], "case": ..., "outcome": ...}` (see `Harness.Mission.SelfCheck`).
  This module reads such a file into the outcomes table the IR's Space
  evaluates, derives the cases (the bench's ground truth is that every
  criterion of a run ticket should be `:met`; a recorded table a person
  curates can say otherwise), and runs the search.

  The last line wins per `{clauses, case}` within one criterion version; a
  newer `criterion_version` supersedes older rows for that case, so versions
  are never pooled. A bench may re-judge a case under a repaired run, and the
  newest verdict within the newest version is the evidence.
  """

  alias Harness.Induction.JudgePrompts

  @expected_default :met
  @outcomes %{"met" => :met, "not_met" => :not_met, "insufficient" => :insufficient}

  @doc "The outcomes table: `%{{clauses, case} => outcome}` from a JSONL file."
  @spec read(String.t()) :: %{{[atom()], String.t()} => atom()}
  def read(path) when is_binary(path) do
    path
    |> File.stream!()
    |> Enum.reduce(%{}, fn line, table ->
      with {:ok, row} <- Jason.decode(line),
           {:ok, clauses, case, outcome} <- parse(row) do
        version = criterion_version(row)

        Map.update(table, {clauses, case}, {version, outcome}, fn
          {current, old} when current > version -> {current, old}
          _older -> {version, outcome}
        end)
      else
        _unreadable -> table
      end
    end)
    |> Map.new(fn {key, {_version, outcome}} -> {key, outcome} end)
  end

  defp criterion_version(%{"criterion_version" => version}) when is_integer(version), do: version
  defp criterion_version(_row), do: 0

  @doc """
  One decoded line, in the vocabulary: the clauses `Harness.Mission.Catalogue` declares and
  the three verdicts. `:error` for any other line. A clause or verdict the search does not
  know is no evidence about the ones it does, and a file never makes an atom.
  """
  @spec parse(term()) :: {:ok, [atom()], String.t(), atom()} | :error
  def parse(%{"clauses" => names, "case" => case, "outcome" => outcome})
      when is_list(names) and is_binary(case) and is_map_key(@outcomes, outcome) do
    known = Map.new(Harness.Mission.Catalogue.self_check_clauses(), &{Atom.to_string(&1), &1})

    if Enum.all?(names, &is_map_key(known, &1)),
      do: {:ok, Enum.map(names, &Map.fetch!(known, &1)), case, Map.fetch!(@outcomes, outcome)},
      else: :error
  end

  def parse(_row), do: :error

  @doc """
  The cases a table speaks of. The bench's ground truth is `:met`; pass
  `expected:` when a person-curated table says otherwise for some cases.
  """
  @spec cases(%{{[atom()], String.t()} => atom()}, atom()) :: [map()]
  def cases(table, expected \\ @expected_default) when is_map(table) do
    table
    |> Enum.map(fn {{_clauses, case}, _outcome} -> %{id: case, expected: expected} end)
    |> Enum.uniq_by(& &1.id)
  end

  @doc """
  Run the judge-prompt IR over a recorded evidence file. Forwards `opts`
  (seed, split) to `Harness.Induction.Run`.
  """
  @spec propose(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def propose(path, opts \\ []) do
    table = read(path)
    JudgePrompts.propose(cases(table), Keyword.put(opts, :outcomes, table))
  end
end
