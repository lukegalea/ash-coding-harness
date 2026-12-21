defmodule Harness.Execution.Evidence do
  @moduledoc """
  What a run's done-condition read, as a row: the `AshAgent.Evidence` fragment in table `evidence`.

  One row each time the done-condition gathered a run's evidence (`Harness.Mission.Evidence.record/4`):
  the run and its mission, the checks (stamped with where they ran) and the code tree they ran on, nil
  when the worktree had an uncommitted change. Append-only: a run decided again writes another row, and
  the newest is the one it was decided on.

  A surface that shows a verdict points at a row of this table, by its id.
  """
  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [AshAgent.Evidence]

  postgres do
    table("evidence")
    repo(Harness.Repo)

    custom_indexes do
      index([:run_id])
      index([:mission_id])
    end
  end

  policies do
    policy do
      description("owners read and write evidence")
      authorize_if(actor_attribute_equals(:roles, ["owner"]))
    end
  end
end
