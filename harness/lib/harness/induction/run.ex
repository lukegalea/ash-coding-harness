defmodule Harness.Induction.Run do
  @moduledoc """
  One induction run over a case corpus, read back as records.

  The invariant a durable host relies on: `run/3` reads nothing but its
  arguments — no database, no clock, no process state — so an Ash action can
  wrap it and a workflow activity can call that action. The search is
  deterministic in its seed and options, so a replayed or re-run call yields
  the same digests (`candidate_digest`, `evaluation_digest`); only the
  generated `signal_id`s differ. A recorder keys facts by digest and treats
  a re-emitted record as the same fact.

  The learner sees only the optimise side: `context/2` is built from it and
  the kernel's cases are it. The calibration side is scored afterwards with
  the same space, where a refused evaluation is a miss (`{:evaluate_error,
  reason}`), never a crash. A candidate earns posterior mass only by being
  exact on its optimise side and only by beating the empty programme (the
  root is the dummy score).
  """

  alias Harness.Induction.{Assurance, Record, Signals, Split}

  @defaults [
    seed: 0,
    max_generations: 3,
    max_evaluations: 2000,
    early_stop_rounds: 0,
    split: [],
    top_k: 20
  ]

  @type result :: %{
          candidates: [Signals.CandidateProposed.t()],
          evaluations: [Signals.CandidateEvaluated.t()],
          claims: [Signals.AssuranceClaimed.t()],
          partition: Split.partition(),
          posterior: AshInduction.Posterior.t(),
          search: map()
        }

  @spec run(ir :: module(), cases :: [map()], opts :: keyword()) ::
          {:ok, result()} | {:error, term()}
  def run(ir, cases, opts \\ []) do
    # caller values win on known keys; an IR's own options (outcomes:, say)
    # pass through untouched, because context/2 reads them from here
    opts = Keyword.merge(@defaults, opts)

    ids = Enum.map(cases, &Map.fetch!(&1, :id))

    with {:ok, partition} <- Split.partition(ids, opts[:split]),
         :ok <- Split.verify(partition) do
      optimise = same_side(cases, partition.optimise)
      calibration = same_side(cases, partition.calibration)
      context = ir.context(optimise, opts)

      search_opts =
        Keyword.merge(
          [
            context: context,
            seed: opts[:seed],
            max_generations: opts[:max_generations],
            max_evaluations: opts[:max_evaluations],
            early_stop_rounds: opts[:early_stop_rounds],
            concurrency: 1
          ],
          ir.search_opts()
        )

      options_digest = Record.digest(Keyword.delete(search_opts, :context))

      with {:ok, search} <-
             AshInduction.search(ir.space(), ir.proposers(), ir.scorer(), optimise, search_opts) do
        root = Enum.find(search.candidates, &(&1.proposer == :root))

        if root do
          minimum = partition.manifest["minimum_held_out"]
          posterior = posterior_of(search, root, opts)

          records =
            Enum.map(search.candidates, fn entry ->
              {:ok, proposed} =
                Signals.CandidateProposed.new(%{
                  signal_id: Ash.UUIDv7.generate(),
                  space: ir.name(),
                  candidate_key: Record.key(ir.name(), entry.key),
                  candidate_digest: Record.digest(entry.key),
                  candidate: ir.describe(entry.candidate),
                  complexity: trunc(entry.complexity_score),
                  proposer: entry.proposer,
                  generation: entry.generation
                })

              {:ok, evaluated} =
                Signals.CandidateEvaluated.new(%{
                  signal_id: Ash.UUIDv7.generate(),
                  space: ir.name(),
                  candidate_key: Record.key(ir.name(), entry.key),
                  candidate_digest: Record.digest(entry.key),
                  seed: opts[:seed],
                  options_digest: options_digest,
                  corpus_digest: Record.corpus_digest(cases),
                  split: partition.manifest,
                  optimise:
                    Split.measure(outcomes(entry.predictions, optimise, ir, context),
                      minimum_held_out: minimum
                    ),
                  calibration:
                    Split.measure(calibration_outcomes(entry, calibration, ir, context),
                      minimum_held_out: minimum
                    )
                })

              %{proposed: proposed, evaluated: evaluated}
            end)

          claims =
            Enum.map(records, fn %{proposed: proposed, evaluated: evaluated} ->
              {:ok, claim} = Assurance.claim(proposed, evaluated, posterior, partition)
              claim
            end)

          {:ok,
           %{
             candidates: Enum.map(records, & &1.proposed),
             evaluations: Enum.map(records, & &1.evaluated),
             claims: claims,
             partition: partition,
             posterior: posterior,
             search: search
           }}
        else
          {:error, :root_not_evaluated}
        end
      else
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # -- helpers ---------------------------------------------------------------

  defp same_side(cases, side_ids), do: Enum.filter(cases, &(&1.id in side_ids))

  defp outcomes(predictions, cases, ir, _context) do
    predictions
    |> Enum.zip(cases)
    |> Enum.map(fn {prediction, case} ->
      %{id: case.id, predicted: ir.normalise(prediction), actual: ir.actual(case)}
    end)
  end

  defp calibration_outcomes(entry, calibration, ir, context) do
    Enum.map(calibration, fn case ->
      prediction =
        case ir.space().evaluate(entry.candidate, case, context) do
          {:ok, prediction} -> ir.normalise(prediction)
          {:error, reason} -> [{:evaluate_error, reason}]
        end

      %{id: case.id, predicted: prediction, actual: ir.actual(case)}
    end)
  end

  defp posterior_of(search, root, opts) do
    entries =
      search.candidates
      |> Enum.filter(&(&1.error_score == 0))
      |> Enum.map(&%{candidate: &1.candidate, key: &1.key, score: &1.total_score})

    AshInduction.Posterior.compute(entries,
      top_k: opts[:top_k],
      temperature: 1.0,
      dummy_score: root.total_score
    )
  end
end
