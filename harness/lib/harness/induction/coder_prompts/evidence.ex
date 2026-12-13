defmodule Harness.Induction.CoderPrompts.Evidence do
  @moduledoc """
  The recorded A/B draws a coder-prompt search and the expiry check read.

  A bench fire records one JSON line per ticket per arm per draw — the
  fire TSV's `resolved` column projected to
  `{"clauses": [...], "case": ..., "resolved": true|false, "draw": ...}`
  (the clauses arm names its clause ids; the baseline arm's `clauses` is
  `[]`). `Harness.Induction.CoderPrompts.Expiry` — the module's `expire/2`
  — reads the same rows, so the acceptance and the expiry check share one
  evidence shape.
  """

  alias Harness.Induction.CoderPrompts

  @doc "The evidence rows: one per JSONL line; malformed lines are skipped."
  @spec read(String.t()) :: [CoderPrompts.evidence_row()]
  def read(path) when is_binary(path) do
    path
    |> File.stream!()
    |> Enum.reduce([], fn line, rows ->
      case Jason.decode(line) do
        {:ok, %{"clauses" => clauses, "case" => case, "resolved" => resolved, "draw" => draw}}
        when is_list(clauses) and is_binary(case) and is_boolean(resolved) and is_binary(draw) ->
          [%{clauses: clauses, case: case, resolved: resolved, draw: draw} | rows]

        _other ->
          rows
      end
    end)
    |> Enum.reverse()
  end

  @doc "The outcomes table: `%{{clauses, case} => :met | :missed}`."
  @spec table([CoderPrompts.evidence_row()]) :: %{{[String.t()], String.t()} => atom()}
  def table(rows) when is_list(rows) do
    Map.new(rows, fn row ->
      {{row.clauses, row.case}, if(row.resolved, do: :met, else: :missed)}
    end)
  end

  @doc """
  The cases a row set speaks of. The bench's ground truth is that a ticket
  resolves (`:met`).
  """
  @spec cases([CoderPrompts.evidence_row()], atom()) :: [map()]
  def cases(rows, expected \\ :met) when is_list(rows) do
    rows
    |> Enum.map(& &1.case)
    |> Enum.uniq()
    |> Enum.map(&%{id: &1, expected: expected})
  end

  @doc """
  Run the coder-prompt IR over recorded evidence: `path` (the JSONL draws)
  plus the inducing failure history. Forwards `opts` (seed, split) to the
  run.
  """
  @spec propose(String.t(), [CoderPrompts.failure()], keyword()) ::
          {:ok, map()} | {:error, term()}
  def propose(path, failures, opts \\ []) do
    rows = read(path)

    CoderPrompts.propose(cases(rows),
      failures: failures,
      outcomes: table(rows),
      instructions: Keyword.get(opts, :instructions, "")
    )
  end
end
