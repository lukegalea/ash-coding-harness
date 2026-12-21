defmodule Harness.Objection do
  @moduledoc """
  What a gate objected to in a run's work, and what became of it: the `AshAgent.Objection`
  fragment in table `objections`.

  A `:nudge` lets the run go on, a `:block` does not. The row holds the gate's name, a path, a
  reason and the markers the gate saw. `heed` closes it when the run changed course; `override`
  sets it aside with a written reason. `Harness.Loop.Objections.record/3` writes a gate's
  decision as a row.

  The harness has one owner and every policy is that owner's, so the owner is who may override a
  block.
  """
  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Harness.Events.Notifier],
    fragments: [AshAgent.Objection]

  postgres do
    table("objections")
    repo(Harness.Repo)

    custom_indexes do
      index([:run_id])
    end
  end

  policies do
    policy do
      description("owners read and resolve objections")
      authorize_if(actor_attribute_equals(:roles, ["owner"]))
    end
  end
end
