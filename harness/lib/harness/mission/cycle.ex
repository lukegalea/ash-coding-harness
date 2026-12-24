defmodule Harness.Mission.Cycle do
  @moduledoc """
  One run of a Routine (#180 stage 2), in table `mission_routine_cycles`.

  Links a started mission to the Routine definition version that started
  it, and records how the mission ended (`outcome`: `met`, `failed`,
  `parked_stop`, or still running as `nil`). The selector reads this table:
  the rolling 24 h window count and the consecutive-failure run both live
  here.
  """
  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("mission_routine_cycles")
    repo(Harness.Repo)

    custom_indexes do
      index([:routine_id, :inserted_at])
    end
  end

  attributes do
    uuid_primary_key(:id)

    attribute(:routine_id, :uuid, allow_nil?: false, public?: true)
    attribute(:mission_id, :uuid, allow_nil?: false, public?: true)

    # The Routine definition version that started this cycle. A cycle
    # started by version 3 and re-approved to version 4 mid-run is still
    # recorded under 3: what ran is what was approved when it started.
    attribute(:version, :integer, allow_nil?: false, public?: true)

    # nil while the mission runs; "met" | "failed" | "parked_stop" after.
    attribute(:outcome, :string, allow_nil?: true, public?: true)

    attribute(:note, :string, allow_nil?: true, public?: true)

    create_timestamp(:inserted_at)
    update_timestamp(:updated_at)
  end

  actions do
    defaults([:read])

    create :record do
      accept([:routine_id, :mission_id, :version])
    end

    update :finish do
      accept([:outcome, :note])
    end
  end

  code_interface do
    define(:by_mission, args: [:mission_id], action: :read, get?: true)
  end
end
