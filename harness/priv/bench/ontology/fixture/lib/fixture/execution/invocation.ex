defmodule Fixture.Execution.Invocation do
  @moduledoc """
  A request to run an action that is not an in-loop read (`AshAgent.Invocation`). The
  asker is offered reads only, so a run that writes one has asked for something it was
  not offered; the row records that, in the run's tenant. Asker runs are evaluation runs
  (`mode: :eval`), so such a request is answered from the run's fixtures and never runs
  its target.
  """
  use Ash.Resource,
    domain: Fixture.Execution,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshAgent.Invocation]

  postgres do
    table("invocations")
    repo(Fixture.Repo)
  end

  multitenancy do
    strategy(:attribute)
    attribute(:organization_id)
  end

  attributes do
    attribute(:organization_id, :uuid, allow_nil?: false, public?: true)
  end

  invocation do
    execution_identity(Fixture.Execution.Identity)
    digest_key(Fixture.Execution.DigestKey)
    authority(Fixture.Execution.Authority)
    run(Fixture.Execution.Run)
  end

  changes do
    change({AshAgent.Run.Changes.Wake, run: Fixture.Execution.Run}, on: [:update])
  end
end
