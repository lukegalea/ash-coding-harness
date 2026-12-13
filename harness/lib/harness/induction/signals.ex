defmodule Harness.Induction.Signals do
  @moduledoc """
  The four induction records as typed Ash signals.

  Nothing here is emitted or listened to yet: no action declares `emit`, no
  resource declares `signals_in`, and no compiler flag is set. Declaring the
  records now gives an emitter action and a recorder resource a single
  vocabulary to depend on — each depends on this module and never on each
  other.

  The four records, in the order an induced candidate earns them:

    * `candidate_proposed` — a proposer produced a candidate inside a closed
      IR.
    * `candidate_evaluated` — the same candidate was scored against a
      recorded split of the cases, optimise and (when held out enough)
      calibration.
    * `assurance_claimed` — what the evaluation is allowed to be cited for,
      on the assurance ladder. `calibrated?` is always `false` here; the
      posterior gates nothing while it is.
    * `candidate_activated` — a person recorded that a candidate now governs
      something. Only ever a person's recorded act; nothing adopts
      automatically.

  A fifth record — the refutation — mirrors upstream Phase S1 when it lands,
  rather than being invented here.

  The digests are the records' identity. `candidate_digest` and
  `evaluation_digest` exclude `signal_id`, so a recorder treats two
  evaluations carrying one `evaluation_digest` as one fact, whatever emitted
  it twice (a durable host may re-run an effect that already succeeded). The
  generated `signal_id` is a `uuid_v7` the emitter sets at build time.

  "Signal" here means a typed fact passed between resources. It is not the
  wake-up a durable workflow engine awaits, and not a client session's wake
  topic.
  """

  use Ash.Signals

  @spaces [:laws, :judge_prompts, :failure_clusters, :coder_prompts]
  @levels [:advisory_ordering, :held_out_measurement, :certified_calibration, :gated_release]

  @doc "The induction IRs a record can name."
  def spaces, do: @spaces

  @doc "The assurance ladder, lowest rung first."
  def levels, do: @levels

  signals do
    signal :candidate_proposed do
      argument(:space, :atom, allow_nil?: false, constraints: [one_of: @spaces])
      argument(:candidate_key, :string, allow_nil?: false)
      argument(:candidate_digest, :string, allow_nil?: false)
      argument(:complexity, :integer, allow_nil?: false, constraints: [min: 0])
      argument(:proposer, :atom, allow_nil?: false)
      argument(:generation, :integer, allow_nil?: false, constraints: [min: 0])
      argument(:candidate, :map, allow_nil?: false)
    end

    signal :candidate_evaluated do
      argument(:space, :atom, allow_nil?: false, constraints: [one_of: @spaces])
      argument(:candidate_key, :string, allow_nil?: false)
      argument(:candidate_digest, :string, allow_nil?: false)
      argument(:seed, :integer, allow_nil?: false)
      argument(:options_digest, :string, allow_nil?: false)
      argument(:corpus_digest, :string, allow_nil?: false)
      argument(:split, :map, allow_nil?: false)
      argument(:optimise, :map, allow_nil?: false)
      argument(:calibration, :map, allow_nil?: true)
    end

    signal :assurance_claimed do
      argument(:space, :atom, allow_nil?: false, constraints: [one_of: @spaces])
      argument(:candidate_key, :string, allow_nil?: false)
      argument(:evaluation_digest, :string, allow_nil?: false)
      argument(:level, :atom, allow_nil?: false, constraints: [one_of: @levels])
      argument(:calibrated?, :boolean, allow_nil?: false)
      argument(:unknown_share, :string, allow_nil?: true)
      argument(:split, :map, allow_nil?: false)
    end

    signal :candidate_activated do
      argument(:space, :atom, allow_nil?: false, constraints: [one_of: @spaces])
      argument(:candidate_key, :string, allow_nil?: false)
      argument(:evaluation_digest, :string, allow_nil?: false)
      argument(:activated_by, :string, allow_nil?: false)
    end
  end
end
