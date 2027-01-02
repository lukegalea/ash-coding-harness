defmodule Harness.Promotion do
  @moduledoc """
  The promotion plane: the slot `mission.judge.admission` and the resources that
  carry the `ash_promotion` fragments (`docs/design/2026-12-30-promotion-slots.md`).

  A slot is a named implementation point that serves one current implementation and
  changes only by promotion: it holds at most three candidates (`shadow`, `current`,
  `retired` warm until purged) and moves through the recorded acts `build_shadow →
  ShadowRun → promote (a person) → purge`, with `rollback` while the retired side is
  warm. The fragments supply the attributes, actions, state machine and validations;
  this module is the host side, exactly as `Harness.Execution` hosts the `ash_agent`
  fragments: the postgres tables, the relationships, the policies and the timestamps.

  What the package never reads itself, the host binds in `config/config.exs`:

    * `Harness.Promotion.Proposals` (`AshPromotion.Proposal`) — the harness's
      proposal records: the check a run's evidence row carries and the acceptance
      a person recorded on the run.
    * `Harness.Promotion.Residual` (`AshPromotion.Residual`) — the route a slot's
      `:unknown` takes: the judge, for a question.

  This first merge is recording only: the seed opens the slot and admits its
  initial judge resident, and no harness path promotes, rolls back or replays a
  slot. The fragment acts stay declared for the package's usage rules; host
  policies expose only reads, so an authorized caller cannot change a resident.
  """

  # Declared before the resources that reference it: a nested module compiles
  # in source order, and the slot's DSL names this validation.
  defmodule Validations.TrimWorker do
    @moduledoc """
    Allows the fragment's trim sweep worker, and only that worker, through the
    sweep_trim policy. The job context carries the Oban job as a struct, so
    this check reads its fields directly rather than through Access.
    """
    use Ash.Policy.SimpleCheck

    @impl true
    def describe(_opts), do: "the promotion trim sweep worker"

    @impl true
    def match?(_actor, context, _opts) do
      ctx = Map.get(context.subject, :context) || %{}

      case ctx do
        %{ash_oban: %{job: %Oban.Job{worker: "AshPromotion.Slot.AshOban.Worker.SweepTrim"}}} ->
          true

        _ ->
          false
      end
    end
  end

  defmodule Validations.TrimRead do
    @moduledoc """
    Allows the scheduled sweeps' reads with no actor: the trim sweep worker
    (`AshPromotion.Slot.AshOban.Worker.SweepTrim`) and the AshOban scheduler
    reads of slots that carry only the private `ash_oban?` marker, no job, and
    were not loaded through a relationship (`accessing_from` is not set). Another
    worker's job, even with the scheduler marker, and any actor other than an
    owner are refused.
    """
    use Ash.Policy.SimpleCheck

    @worker "AshPromotion.Slot.AshOban.Worker.SweepTrim"

    @impl true
    def describe(_opts), do: "the scheduled promotion sweeps read"

    @impl true
    def match?(nil, context, _opts) do
      ctx = Map.get(context.subject, :context) || %{}

      case Map.get(ctx, :ash_oban) do
        %{job: %Oban.Job{worker: @worker}} -> true
        nil -> scheduler_read?(ctx)
        _ -> false
      end
    end

    def match?(_actor, _context, _opts), do: false

    defp scheduler_read?(%{private: %{ash_oban?: true}} = ctx) do
      is_nil(Map.get(ctx, :accessing_from))
    end

    defp scheduler_read?(_ctx), do: false
  end

  defmodule Validations.SeedOnly do
    @moduledoc """
    `Slot.admit_seed_resident` is valid only on an empty slot: no current
    candidate and epoch 0 — a slot that has ever served changes only by
    promotion (`docs/design/2026-12-30-promotion-slots.md`).
    """
    use Ash.Resource.Validation

    @impl true
    def validate(changeset, _opts, _ctx) do
      slot = changeset.data

      if is_nil(slot.current_candidate_id) and slot.epoch == 0 do
        :ok
      else
        {:error,
         field: :current_candidate_id,
         message: "the slot already has a resident; it changes only by promotion"}
      end
    end
  end

  defmodule Slot do
    @moduledoc """
    The named implementation point: the host side of the `AshPromotion.Slot`
    fragment in table `promotion_slots`.
    """
    use Ash.Resource,
      domain: Harness.Domain,
      data_layer: AshPostgres.DataLayer,
      authorizers: [Ash.Policy.Authorizer],
      extensions: [AshAgent.Effects],
      fragments: [AshPromotion.Slot]

    # When the row was created and last written: the house naming, as `Harness.Execution.Run`.
    attributes do
      create_timestamp(:created_on, public?: true)
      update_timestamp(:modified_on, public?: true)
    end

    postgres do
      table("promotion_slots")
      repo(Harness.Repo)
    end

    relationships do
      belongs_to :current_candidate, Harness.Promotion.Candidate do
        define_attribute?(false)
      end

      belongs_to :shadow_candidate, Harness.Promotion.Candidate do
        define_attribute?(false)
      end

      belongs_to :retired_candidate, Harness.Promotion.Candidate do
        define_attribute?(false)
      end

      belongs_to :shadow_run, Harness.Promotion.ShadowRun do
        define_attribute?(false)
      end

      has_many(:candidates, Harness.Promotion.Candidate)
    end

    policies do
      policy action_type(:read) do
        description("owners read promotion slots; writes are seed-only")
        authorize_if(actor_attribute_equals(:roles, ["owner"]))

        authorize_if({Validations.TrimRead, []})
      end

      # The fragment's trim sweep worker runs with no actor; trimming the seam
      # journal never changes a resident, and the other sweeps stay unscheduled.
      policy action(:sweep_trim) do
        description("the trim sweep worker runs with no actor; it never changes a resident")
        authorize_if({Validations.TrimWorker, []})
      end
    end

    # The slot's acts are the fragment's; only the machinery's read here:
    # `promote`/`rollback` are the person's confirm-gated cutover (I10), the
    # rest run without asking. `build_shadow` enqueues the shadow replay's
    # Oban job, so it declares `needs: [:tasks]` like `delegate` does.
    effects do
      action(:build_shadow, kind: :execute, approval: :none, open_world?: false, needs: [:tasks])
      action(:promote, kind: :execute, approval: :confirm, intent: :approve, open_world?: false)
      action(:rollback, kind: :execute, approval: :confirm, intent: :approve, open_world?: false)
      action(:purge, kind: :execute, approval: :none, open_world?: false)
      action(:demote_by_guard, kind: :execute, approval: :none, open_world?: false)
      action(:record_reading, kind: :execute, approval: :none, open_world?: false)
    end

    actions do
      update :admit_seed_resident do
        description("""
        Boot-seed only: writes the initial current candidate of an empty slot. A
        slot that has ever served a candidate changes only by promotion, so the
        seed validation refuses everything else (`Harness.Promotion.Seed`).
        """)

        accept([])
        argument(:candidate_id, :uuid, allow_nil?: false)
        require_atomic?(false)

        validate(Harness.Promotion.Validations.SeedOnly)

        change(set_attribute(:current_candidate_id, arg(:candidate_id)))
        change(AshPromotion.Changes.TouchSlotPointer)
      end
    end
  end

  defmodule Candidate do
    @moduledoc """
    One versioned implementation proposed to a slot: the host side of the
    `AshPromotion.Candidate` fragment (an `AshStateMachine` on `status`) in
    table `promotion_candidates`.
    """
    use Ash.Resource,
      domain: Harness.Domain,
      data_layer: AshPostgres.DataLayer,
      authorizers: [Ash.Policy.Authorizer],
      extensions: [AshAgent.Effects],
      fragments: [AshPromotion.Candidate]

    attributes do
      create_timestamp(:created_on, public?: true)
      update_timestamp(:modified_on, public?: true)
    end

    postgres do
      table("promotion_candidates")
      repo(Harness.Repo)

      custom_indexes do
        index([:slot_id])
      end
    end

    relationships do
      belongs_to :slot, Harness.Promotion.Slot do
        define_attribute?(false)
      end
    end

    policies do
      policy action_type(:read) do
        description("owners read promotion candidates; writes are seed-only")
        authorize_if(actor_attribute_equals(:roles, ["owner"]))
      end
    end

    # Machinery files and verifies candidates; `propose` is what a governed
    # invocation proposes with (`intent: :propose`).
    effects do
      action(:propose, kind: :execute, approval: :none, open_world?: false, intent: :propose)
      action(:verify, kind: :execute, approval: :none, open_world?: false, intent: :propose)
    end
  end

  defmodule ShadowRun do
    @moduledoc """
    One recorded comparison of a candidate against the seam journal: the host
    side of the `AshPromotion.ShadowRun` fragment in table `promotion_shadow_runs`.
    The fragment carries the AshOban `:run_shadow` trigger; its replay queue is
    deliberately not configured in this recording-only step and no path builds
    or runs a shadow. The table and fragment stay hosted as the package requires.
    """
    use Ash.Resource,
      domain: Harness.Domain,
      data_layer: AshPostgres.DataLayer,
      authorizers: [Ash.Policy.Authorizer],
      fragments: [AshPromotion.ShadowRun]

    # The pinned package's promote-time validations (`GatePassed`,
    # `EvidenceFresh`) sort this fragment's rows by `inserted_at` — the name
    # its own test host gives them — so this host does too, rather than the
    # house `created_on`/`modified_on` the other promotion resources carry.
    attributes do
      create_timestamp(:inserted_at, public?: true)
      update_timestamp(:updated_at, public?: true)
    end

    postgres do
      table("promotion_shadow_runs")
      repo(Harness.Repo)

      custom_indexes do
        index([:slot_id])
        index([:candidate_id])
      end
    end

    relationships do
      belongs_to :slot, Harness.Promotion.Slot do
        define_attribute?(false)
      end

      belongs_to :candidate, Harness.Promotion.Candidate do
        define_attribute?(false)
      end
    end

    policies do
      policy action_type(:read) do
        description("owners read promotion shadow runs; no replay path exists")
        authorize_if(actor_attribute_equals(:roles, ["owner"]))
      end
    end
  end

  defmodule SeamRow do
    @moduledoc """
    The seam journal: every real ask on a slot, with the shadow's answer in its
    `shadow` lane. The host side of the `AshPromotion.SeamRow` fragment in table
    `promotion_seam_rows`; the fragment's `recorded_at` is the row's time, as
    `Harness.Execution.Evidence` keeps none beyond its own.
    """
    use Ash.Resource,
      domain: Harness.Domain,
      data_layer: AshPostgres.DataLayer,
      authorizers: [Ash.Policy.Authorizer],
      fragments: [AshPromotion.SeamRow]

    postgres do
      table("promotion_seam_rows")
      repo(Harness.Repo)
    end

    relationships do
      belongs_to :slot, Harness.Promotion.Slot do
        define_attribute?(false)
      end
    end

    policies do
      policy action_type(:read) do
        description("owners read the seam journal; the seam records only")
        authorize_if(actor_attribute_equals(:roles, ["owner"]))
      end
    end
  end

  defmodule CheckRecord do
    @moduledoc """
    One recorded check of a proposal (`AshPromotion.Proposal.record_check/5`).

    The done-condition's own evidence (`Harness.Execution.Evidence`) is what
    `check/2` reads — a proposal's check record is a different fact and never
    lands in that table: those rows are what the done-condition gathered, and
    writing anything else there would corrupt them. This is the minimal sink
    the harness keeps instead: what was checked, the verdict, the code, and the
    evidence ref that backs it.
    """
    use Ash.Resource,
      domain: Harness.Domain,
      data_layer: AshPostgres.DataLayer,
      authorizers: [Ash.Policy.Authorizer]

    attributes do
      uuid_primary_key(:id)

      attribute :proposal_ref, :map do
        allow_nil?(false)
        public?(true)

        description(
          "The proposal ref the check was recorded for (`%{\"resource\", \"id\", \"digest\"}`)."
        )
      end

      attribute :check, :atom do
        allow_nil?(false)
        public?(true)
        constraints(one_of: [:unchecked, :passed, :failed, :errored, :incomplete])
      end

      attribute(:code, :string, public?: true)
      attribute(:evidence_ref, :string, public?: true)

      create_timestamp(:recorded_at, public?: true)
    end

    actions do
      defaults([:read])

      create :record do
        description("Machinery: one check of one proposal ref.")
        accept([:proposal_ref, :check, :code, :evidence_ref])
      end
    end

    postgres do
      table("promotion_check_records")
      repo(Harness.Repo)
    end

    policies do
      policy do
        description("owners manage proposal check records")
        authorize_if(actor_attribute_equals(:roles, ["owner"]))
      end
    end
  end
end
