defmodule Harness.Induction.JudgePrompts.Evidence do
  @moduledoc """
  The recorded judge outcomes a judge-prompt search learns from.

  A bench arm records one JSON line per judged criterion — `{"clauses":
  [...], "case": ..., "outcome": ...}` (see `Harness.Mission.SelfCheck`).
  This module reads such a file into the outcomes table the IR's Space
  evaluates, derives the cases (the bench's ground truth is that every
  criterion of a run ticket should be `:met`; a recorded table a person
  curates can say otherwise), and runs the search.

  The last line wins per `{clauses, case}`: a bench may re-judge a case
  under a repaired run, and the newest verdict is the evidence.
  """

  alias Harness.Induction.JudgePrompts

  @expected_default :met

  @doc "The outcomes table: `%{{clauses, case} => outcome}` from a JSONL file."
  @spec read(String.t()) :: %{{[atom()], String.t()} => atom()}
  def read(path) when is_binary(path) do
    path
    |> File.stream!()
    |> Enum.reduce(%{}, fn line, table ->
      case Jason.decode(line) do
        {:ok, %{"clauses" => clauses, "case" => case, "outcome" => outcome}}
        when is_list(clauses) and is_binary(case) ->
          Map.put(table, {Enum.map(clauses, &String.to_atom/1), case}, String.to_atom(outcome))

        _other ->
          table
      end
    end)
  end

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
