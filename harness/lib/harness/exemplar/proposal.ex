defmodule Harness.Exemplar.Proposal do
  @moduledoc """
  The result of an invoice-reconciliation mission: a proposal, awaiting a person.

  Lifecycle (`AshStateMachine`):

      draft --submit--> proposed --approve--> approved --apply--> applied
                           \\--reject--> rejected

    * `assemble` (the agent's tool): create or refresh the invoice's one draft
      proposal over its lines' proposed decisions. Idempotent: it upserts on the
      invoice and stores the digest of the lines (`Harness.Exemplar.Fence`), so a
      second call over unchanged lines changes nothing. Refused while a line has no
      proposed decision.
    * `submit` (the host, after the done-condition): stamps `check_status` from the
      mission verdict (`met` is `passing`, `not_met` is `failing`, anything else is
      `needs_review`; unknown never passes), binds the run and mission, and refuses
      if the lines moved since the proposal was assembled.
    * `approve`, `reject`, `apply`: a person's acts (`AshAgent.Mission.Person`): an
      automation principal, or a call made from inside an agent's work, is refused.
      `approve` also refuses a `failing` proposal and a stale fence; `apply` makes the
      decisions effective and closes the invoice, again behind the fence. Nothing in
      the runner calls `apply`: the engine stops at a proposal.
  """
  use Ash.Resource,
    domain: Harness.Exemplar.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAgent.Effects, AshStateMachine]

  postgres do
    table("exemplar_proposals")
    repo(Harness.Repo)
  end

  state_machine do
    state_attribute(:state)
    initial_states([:draft])
    default_initial_state(:draft)

    transitions do
      transition(:submit, from: :draft, to: :proposed)
      transition(:approve, from: :proposed, to: :approved)
      transition(:reject, from: :proposed, to: :rejected)
      transition(:apply, from: :approved, to: :applied)
    end
  end

  attributes do
    uuid_primary_key(:id)

    attribute :summary, :string do
      public?(true)
      constraints(max_length: 1000)
    end

    attribute(:digest, :string, public?: true)
    attribute(:approve_count, :integer, public?: true)
    attribute(:reject_count, :integer, public?: true)

    attribute :check_status, :atom do
      public?(true)
      constraints(one_of: [:passing, :failing, :needs_review])
    end

    attribute(:verdict, :map, public?: true)
    attribute(:run_id, :string, public?: true)
    attribute(:mission_id, :string, public?: true)
    attribute(:decided_by, :map, public?: true)

    create_timestamp(:inserted_at)
    update_timestamp(:updated_at)
  end

  identities do
    identity(:one_per_invoice, [:invoice_id])
  end

  relationships do
    belongs_to :invoice, Harness.Exemplar.Invoice do
      allow_nil?(false)
      public?(true)
    end
  end

  actions do
    defaults([:read])

    create :assemble do
      description(
        "Assemble (or refresh) this invoice's proposal over its lines' proposed decisions, for a person to approve. Every line needs a proposed decision first. Calling it again over unchanged lines changes nothing."
      )

      accept([:invoice_id, :summary])
      upsert?(true)
      upsert_identity(:one_per_invoice)
      upsert_fields([:summary, :digest, :approve_count, :reject_count, :run_id])
      upsert_condition(expr(state == :draft))

      change(Harness.Exemplar.Changes.Assemble)
      change(Harness.Exemplar.Changes.StampRun)
    end

    update :submit do
      description(
        "Host act: submit the proposal with the mission verdict its check is read from."
      )

      accept([])
      require_atomic?(false)

      argument(:verdict, :map, allow_nil?: false)
      argument(:run_id, :string)
      argument(:mission_id, :string)

      change(Harness.Exemplar.Changes.Submit)
    end

    update :approve do
      description("A person approves the proposal, over the lines as they now stand.")
      accept([])
      require_atomic?(false)
      change(Harness.Exemplar.Changes.Decide)
    end

    update :reject do
      description("A person rejects the proposal.")
      accept([])
      require_atomic?(false)
      change(Harness.Exemplar.Changes.Decide)
    end

    update :apply do
      description("A person applies an approved proposal: the decisions take effect.")
      accept([])
      require_atomic?(false)
      change(Harness.Exemplar.Changes.Apply)
    end
  end

  effects do
    action(:read, kind: :read, read_only?: true, open_world?: false, intent: :inspect)

    action(:assemble,
      kind: :edit,
      destructive?: false,
      idempotent?: true,
      open_world?: false,
      intent: :propose
    )

    action(:submit, kind: :edit, destructive?: false, open_world?: false, intent: :propose)
    action(:approve, kind: :edit, destructive?: false, open_world?: false, intent: :approve)
    action(:reject, kind: :edit, destructive?: false, open_world?: false, intent: :approve)
    action(:apply, kind: :edit, destructive?: true, open_world?: false, intent: :execute)
  end

  policies do
    policy action_type(:read) do
      description("owners read proposals")
      authorize_if(actor_attribute_equals(:roles, ["owner"]))
    end

    policy action(:assemble) do
      description("an owner assembles a proposal for an open invoice")
      forbid_unless(actor_attribute_equals(:roles, ["owner"]))
      authorize_if(always())
    end

    policy action(:submit) do
      description("only the host's system actor submits: an agent never stamps its own check")
      authorize_if(actor_attribute_equals(:roles, ["system"]))
    end

    policy action([:approve, :reject, :apply]) do
      description(
        "an owner who is a person (the change refuses an agent's call and an automation)"
      )

      forbid_unless(actor_attribute_equals(:roles, ["owner"]))
      authorize_if(actor_attribute_equals(:type, :person))
    end
  end
end
