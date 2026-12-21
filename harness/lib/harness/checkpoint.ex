defmodule Harness.Checkpoint do
  @moduledoc """
  A run's checkpoint as a row: the `AshAgent.Checkpoint` fragment in table `checkpoints`.

  One row for each checkpoint, numbered in order within its run and never changed. The seven
  fields (goal, acceptance, changes, tests run, failed hypotheses, open uncertainties, next
  action) are columns, and `kind` says why it was written. A restart is a new row of kind
  `:restart`, so the number of restarts of a run is a count.

  `Harness.Memory.Checkpoint` writes one next to the memory record whose claim retrieval searches.
  """
  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Harness.Events.Notifier],
    fragments: [AshAgent.Checkpoint]

  postgres do
    table("checkpoints")
    repo(Harness.Repo)

    custom_indexes do
      index([:run_id])
    end
  end

  policies do
    policy do
      description("owners read and write checkpoints")
      authorize_if(actor_attribute_equals(:roles, ["owner"]))
    end
  end
end
