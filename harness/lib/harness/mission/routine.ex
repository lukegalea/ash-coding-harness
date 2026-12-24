defmodule Harness.Mission.Routine do
  @moduledoc """
  A standing, owner-approved mission definition (#180 stage 2), in table
  `mission_routines`.

  A Routine names a template (`Harness.Mission.Template`), the selection
  parameters fed to that template, a cadence, and the stop rule that keeps
  it from running away. Each tick, the cadence decides whether a cycle is
  due; a due cycle is one parent mission whose catalogue key is the
  template's, started through the same define-and-approve path as any
  hand submission. Cycles park and get repaired like every other mission:
  nothing in this module bypasses a guard, a deadline, or a person-held
  review (the #180 consent amendment: a quiet-but-wrong Routine is a dead
  end too, so a Routine whose last cycle parked on `:stop` is itself
  marked `held` — the owner re-arms it, nobody else).

  The definition is versioned by content hash: `edit` changes the
  definition and bumps `version` only with the owner's `approve`
  (re-approved after every edit), so what runs is always what was
  approved. The stop rule caps cycles per window and stops the Routine
  entirely after `max_consecutive_failures` failed cycles — a misfiring
  Routine burns the envelope once per cycle, not forever.
  """
  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("mission_routines")
    repo(Harness.Repo)

    custom_indexes do
      index([:title], unique: true)
      index([:status])
    end
  end

  attributes do
    uuid_primary_key(:id)

    attribute(:title, :string, allow_nil?: false, public?: true)

    # The template this Routine instantiates. Referenced by title, not id:
    # templates are upserted by title, and a Routine survives a template
    # redeclare (new id, same title).
    attribute(:template_title, :string, allow_nil?: false, public?: true)

    # Selection parameters rendered into the template's slots. Validated at
    # cycle time by render; declared here only as a map.
    attribute(:selector_params, :map, default: %{}, allow_nil?: false, public?: true)

    # Cadence: minimum seconds between cycle starts. The ticker starts a
    # cycle when `now - last_cycle_at >= cadence_seconds` and the stop rule
    # allows it.
    attribute(:cadence_seconds, :integer,
      allow_nil?: false,
      default: 86_400,
      constraints: [min: 60],
      public?: true
    )

    # Stop rule: at most this many cycles in any rolling 24 h window, and
    # the Routine stops itself after this many consecutive failed cycles.
    attribute(:max_cycles_per_day, :integer,
      allow_nil?: false,
      default: 4,
      constraints: [min: 1],
      public?: true
    )

    attribute(:max_consecutive_failures, :integer,
      allow_nil?: false,
      default: 2,
      constraints: [min: 1],
      public?: true
    )

    # active | held | stopped. Only `active` cycles. `held` means the last
    # cycle parked on :stop or a person re-armed pause; only approve moves
    # it back to active. `stopped` means the stop rule tripped; only the
    # owner re-arms.
    attribute(:status, :string, allow_nil?: false, default: "held", public?: true)

    # Content version of the definition: bumped on every approved edit.
    attribute(:version, :integer, allow_nil?: false, default: 1, public?: true)

    # Set when the Routine stops itself; the owner's re-arm clears it.
    attribute(:stopped_reason, :string, allow_nil?: true, public?: true)

    # Set by the engine when a cycle starts; the cadence reads it.
    attribute(:last_cycle_at, :utc_datetime_usec, allow_nil?: true, public?: true)

    create_timestamp(:inserted_at)
    update_timestamp(:updated_at)
  end

  identities do
    identity(:unique_title, [:title])
  end

  actions do
    defaults([:read, :destroy])

    create :declare do
      description("Declare a Routine. It starts held: approval activates it.")

      accept([
        :title,
        :template_title,
        :selector_params,
        :cadence_seconds,
        :max_cycles_per_day,
        :max_consecutive_failures
      ])
    end

    update :edit do
      require_atomic?(false)
      description("Change the definition. Bumps version and holds the Routine.")

      accept([
        :template_title,
        :selector_params,
        :cadence_seconds,
        :max_cycles_per_day,
        :max_consecutive_failures
      ])

      # Any definition change forces re-approval: hold, clear the stop
      # reason, bump the content version.
      change(set_attribute(:status, "held"))
      change(set_attribute(:stopped_reason, nil))
      change({Harness.Mission.Routine.BumpVersion, []})
    end

    update :approve do
      require_atomic?(false)
      description("Owner approval. The only path from held to active.")
      accept([])

      change(set_attribute(:status, "active"))
    end

    update :hold do
      require_atomic?(false)
      description("Park the Routine. The owner or the cycle path may hold it.")
      accept([:stopped_reason])

      change(set_attribute(:status, "held"))
    end

    update :stop do
      require_atomic?(false)
      description("The stop rule tripped. Only the owner re-arms.")
      accept([:stopped_reason])

      change(set_attribute(:status, "stopped"))
    end

    update :stamp_cycle do
      require_atomic?(false)
      description("Engine-internal: stamp last_cycle_at when a cycle starts.")
      accept([])

      change(set_attribute(:last_cycle_at, &DateTime.utc_now/0))
    end
  end

  code_interface do
    define(:declare, action: :declare)
    define(:edit, action: :edit)
    define(:approve, action: :approve)
    define(:hold, action: :hold)
    define(:stop, action: :stop)
  end
end

defmodule Harness.Mission.Routine.BumpVersion do
  @moduledoc """
  Bump the definition's content version on an approved edit. A separate
  module because anonymous-function changes are not invoked by Ash's
  `Ash.Resource.Change.Function` on update actions in this runtime.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    current = Ash.Changeset.get_attribute(changeset, :version) || 1
    Ash.Changeset.change_attribute(changeset, :version, current + 1)
  end
end
