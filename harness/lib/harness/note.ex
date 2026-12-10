defmodule Harness.Note do
  @moduledoc """
  A note an agent recorded: its output of a run, or an observation from
  mid-loop. The `record` action is the harness's governed write effect
  (no approval declaration: a write to its own data is not approval-worthy
  under `:small_team`); one row per run satisfies the first-run acceptance.
  """
  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAgent.Effects]

  postgres do
    table("notes")
    repo(Harness.Repo)
  end

  attributes do
    uuid_primary_key(:id)

    attribute :text, :string do
      public?(true)
      writable?(true)
      allow_nil?(false)
      sensitive?(true)
    end

    attribute :run_id, :uuid do
      public?(true)
      writable?(true)
      allow_nil?(true)
    end

    attribute :recorded_at, :utc_datetime do
      public?(true)
      writable?(false)
      default(&DateTime.utc_now/0)
    end
  end

  actions do
    defaults([:read])

    create :record do
      description("Record a note.")
      # Params, not arguments: Ash 3.37 arguments have no attribute mapping,
      # so the caller's %{text:, run_id:} map must hit accept.
      accept([:text, :run_id])
    end
  end

  effects do
    action(:record, kind: :edit, destructive?: false, open_world?: false)
  end

  policies do
    policy do
      description("owners manage notes")
      authorize_if(actor_attribute_equals(:roles, ["owner"]))
    end
  end
end
