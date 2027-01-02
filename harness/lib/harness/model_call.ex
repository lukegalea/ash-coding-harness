defmodule Harness.ModelCall do
  @moduledoc """
  Journal of every model call the harness makes.

  A plain host resource (this version of `ash_agent` has no ModelCall
  fragment; the run fragment only counts calls, `model_calls`). Written by
  `Harness.AI.GuardedReqLLM`: opened `:streaming` at call time with the
  caller and the messages, finalized when the stream is consumed (the
  accumulated output and the provider-reported usage), or `:failed` when
  no stream came. A killed run leaves its last call `:streaming`; the P8
  recovery reconcile turns those `:failed`. P5 budgets a run's token
  spend from the rows its steps produced.
  """
  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table("model_calls")
    repo(Harness.Repo)
  end

  attributes do
    uuid_primary_key(:id)

    attribute :caller, :string do
      public?(true)
      writable?(true)
      allow_nil?(true)
      constraints(max_length: 255)
    end

    # The run a judge call belongs to (`Harness.Mission.Judge.Runs`, set by
    # `Harness.Exemplar.Judge.Chat`): the agent's own calls carry the run id in
    # `caller` (`run:<id>:<seq>`) and leave this nil.
    attribute :run_id, :uuid do
      public?(true)
      writable?(true)
      allow_nil?(true)
    end

    attribute :model, :string do
      public?(true)
      writable?(true)
      allow_nil?(false)
      constraints(max_length: 255)
    end

    attribute :status, :atom do
      public?(true)
      writable?(true)
      allow_nil?(false)
      default(:streaming)
    end

    attribute :input, Harness.Type.HarnessTerm do
      public?(true)
      writable?(true)
      sensitive?(true)
    end

    attribute :output, Harness.Type.HarnessTerm do
      public?(true)
      writable?(true)
      sensitive?(true)
    end

    attribute :usage, Harness.Type.HarnessTerm do
      public?(true)
      writable?(true)
    end

    attribute :error, :string do
      public?(true)
      writable?(true)
      allow_nil?(true)
    end

    # Which try of one model call this row is (`Harness.AI.GuardedReqLLM` asks
    # again when a stream stalls: one row per attempt, same caller), and
    # whether the attempt was cut off because the provider stopped answering.
    attribute :attempt, :integer do
      public?(true)
      writable?(true)
      allow_nil?(false)
      default(1)
    end

    attribute :stalled, :boolean do
      public?(true)
      writable?(true)
      allow_nil?(false)
      default(false)
    end

    # The reasoning cap the call ran under (`Harness.AI.ReasoningCap`), whether it ended the
    # stream, and the harness's own estimate of the reasoning the stream had produced.
    attribute :reasoning_cap, :integer do
      public?(true)
      writable?(true)
      allow_nil?(true)
    end

    attribute :cap_hit, :boolean do
      public?(true)
      writable?(true)
      allow_nil?(false)
      default(false)
    end

    attribute :reasoning_est, :integer do
      public?(true)
      writable?(true)
      allow_nil?(true)
    end

    attribute :started_at, :utc_datetime_usec do
      public?(true)
      writable?(true)
      default(&DateTime.utc_now/0)
    end

    attribute :completed_at, :utc_datetime_usec do
      public?(true)
      writable?(true)
      allow_nil?(true)
    end

    # Filled from req_llm's `[:req_llm, :request, :stop]` by
    # `Harness.Telemetry.Writer` (matched on `caller`): the journal's
    # usage (input, output, cached and reasoning tokens), time to first
    # chunk, duration and finish reason, and the model fingerprint the call
    # ran against (`Harness.Model.Fingerprint`).
    attribute :ttft_us, :integer do
      public?(true)
      writable?(true)
      allow_nil?(true)
    end

    attribute :duration_us, :integer do
      public?(true)
      writable?(true)
      allow_nil?(true)
    end

    attribute :finish_reason, :string do
      public?(true)
      writable?(true)
      allow_nil?(true)
      constraints(max_length: 64)
    end

    attribute :fingerprint, :string do
      public?(true)
      writable?(true)
      allow_nil?(true)
      constraints(max_length: 128)
    end

    # , for a run started under a registry key: the call's list-price
    # cost in micro-dollars (usage times `Harness.Model.Registry.price/1`;
    # `Harness.Model.Cost`), and, for a cloud model, the model id and provider
    # that actually served it as the response reported them
    # (`Harness.Model.Served`). All nil without a registry key.
    attribute :cost_micro_usd, :integer do
      public?(true)
      writable?(true)
      allow_nil?(true)
    end

    attribute :served_model, :string do
      public?(true)
      writable?(true)
      allow_nil?(true)
      constraints(max_length: 255)
    end

    attribute :served_provider, :string do
      public?(true)
      writable?(true)
      allow_nil?(true)
      constraints(max_length: 255)
    end
  end

  actions do
    defaults([:read])

    create :open do
      description("Open a journal row for a call in flight.")
      # Params, not arguments: Ash 3.37 arguments have no attribute mapping,
      # so the caller's %{caller:, model:, input:} map must hit accept.
      accept([:caller, :model, :input, :attempt, :reasoning_cap, :run_id])
    end

    update :finalize do
      description("Close a row when the stream is consumed or the call fails.")
      # Params, not arguments (see `open`).
      accept([:status, :output, :usage, :error, :stalled, :cap_hit, :reasoning_est])
      change(set_attribute(:completed_at, &DateTime.utc_now/0))
    end

    update :record_usage do
      description("Fill the call's usage and timings from its req_llm stop event.")

      accept([
        :usage,
        :ttft_us,
        :duration_us,
        :finish_reason,
        :fingerprint,
        :cost_micro_usd,
        :served_model,
        :served_provider
      ])
    end
  end

  policies do
    policy do
      description("owners read the journal")
      authorize_if(actor_attribute_equals(:roles, ["owner"]))
    end
  end
end
