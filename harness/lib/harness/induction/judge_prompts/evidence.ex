defmodule Harness.Induction.JudgePrompts.Evidence do
  @moduledoc """
  The recorded judge outcomes a judge-prompt search learns from.

  A bench arm records one JSON line per judged criterion — `{"clauses":
  [...], "case": ..., "outcome": ...}` (see `Harness.Mission.SelfCheck`).
  This module reads such a file into the outcomes table the IR's Space
  evaluates, derives the cases (the bench's ground truth is that every
  criterion of a run ticket should be `:met`; a recorded table a person
  curates can say otherwise), and runs the search.

  The newest `criterion_version` for a case (across all clause sets) is the
  only one read; an older version of the same case is dropped, not pooled
  with the newer one. A row without a version is version 1. Within that
  version the last line wins per `{clauses, case}`: a bench may re-judge a
  case under a repaired run, and the newest verdict is the evidence.
  """

  alias Harness.Induction.JudgePrompts

  @expected_default :met
  @outcomes %{"met" => :met, "not_met" => :not_met, "insufficient" => :insufficient}

  @doc "A row's criterion version; a row without one is version 1."
  @spec criterion_version(map()) :: pos_integer()
  def criterion_version(%{"criterion_version" => version})
      when is_integer(version) and version > 0,
      do: version

  def criterion_version(_row), do: 1

  @doc "Rows at the newest criterion version of their case, across all clause sets."
  @spec newest_rows([map()]) :: [map()]
  def newest_rows(rows) when is_list(rows) do
    newest =
      Enum.reduce(rows, %{}, fn row, acc ->
        case Map.get(row, "case") do
          case_id when is_binary(case_id) ->
            Map.update(acc, case_id, criterion_version(row), &max(&1, criterion_version(row)))

          _other ->
            acc
        end
      end)

    Enum.filter(rows, fn row ->
      case_id = Map.get(row, "case")
      is_binary(case_id) and criterion_version(row) == Map.get(newest, case_id, 1)
    end)
  end

  @doc "The outcomes table: `%{{clauses, case} => outcome}` from a JSONL file."
  @spec read(String.t()) :: %{{[atom()], String.t()} => atom()}
  def read(path) when is_binary(path) do
    path
    |> File.stream!()
    |> Enum.reduce([], fn line, rows ->
      with {:ok, row} <- Jason.decode(line),
           {:ok, clauses, case, outcome} <- parse(row) do
        [{clauses, case, outcome, criterion_version(row)} | rows]
      else
        _unreadable -> rows
      end
    end)
    |> then(fn parsed ->
      newest =
        Enum.reduce(parsed, %{}, fn {_clauses, case, _outcome, version}, acc ->
          Map.update(acc, case, version, &max(&1, version))
        end)

      parsed
      |> Enum.filter(fn {_clauses, case, _outcome, version} ->
        version == Map.get(newest, case, 1)
      end)
      |> Enum.reduce(%{}, fn {clauses, case, outcome, _version}, table ->
        Map.put(table, {clauses, case}, outcome)
      end)
    end)
  end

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
