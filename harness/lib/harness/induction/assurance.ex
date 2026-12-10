defmodule Harness.Induction.Assurance do
  @moduledoc """
  What an evaluation may be cited for.

  The ladder has four rungs — `advisory_ordering`,
  `held_out_measurement`, `certified_calibration`, `gated_release` — but a
  machine only ever earns the first two. `held_out_measurement` requires a
  calibration side that met its minimum held-out count; without one an
  evaluation is `advisory_ordering`: it may order candidates for a person,
  nothing more. The two upper rungs are a person's certification through a
  path that does not exist yet; this module never returns them.

  Every claim carries `calibrated?: false`: while the posterior says so, its
  probabilities gate nothing.
  """

  alias Harness.Induction.Record
  alias Harness.Induction.Signals

  @spec level(Signals.CandidateEvaluated.t()) ::
          :advisory_ordering | :held_out_measurement
  def level(%Signals.CandidateEvaluated{} = evaluation) do
    if evaluation.calibration && evaluation.calibration["evidence"] == "sufficient" do
      :held_out_measurement
    else
      :advisory_ordering
    end
  end

  @doc """
  The claim an evaluation earns: the space and candidate from the proposal,
  the evaluation's digest (its identity — re-execution is idempotent by
  digest), the ladder rung, and the partition manifest it was measured on.
  """
  @spec claim(
          Signals.CandidateProposed.t(),
          Signals.CandidateEvaluated.t(),
          AshInduction.Posterior.t(),
          map()
        ) ::
          {:ok, Signals.AssuranceClaimed.t()} | {:error, term()}
  def claim(proposed, evaluated, posterior, partition) do
    Signals.AssuranceClaimed.new(%{
      signal_id: Ash.UUIDv7.generate(),
      space: proposed.space,
      candidate_key: proposed.candidate_key,
      evaluation_digest: Record.digest(evaluated),
      level: level(evaluated),
      calibrated?: false,
      unknown_share: Record.decimal(posterior.unknown_share),
      split: partition.manifest
    })
  end
end
