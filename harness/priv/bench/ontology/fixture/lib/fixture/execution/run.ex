defmodule Fixture.Execution.Run do
  @moduledoc """
  One asker run (`AshAgent.Run`): one question, asked of the pinned asker version, in one
  tenant. The run carries its tenant (`organization_id`), so the actor it executes as is
  rebuilt in that tenant from the grant rows (`Fixture.Execution.Identity`).

  There is no job runner: `Fixture.Ask` takes each step itself
  (`AshAgent.Run.Stepper.step/3`), so the resource has no `:step` trigger.
  """
  use Ash.Resource,
    domain: Fixture.Execution,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshAgent.Run]

  postgres do
    table("agent_runs")
    repo(Fixture.Repo)
  end

  multitenancy do
    strategy(:attribute)
    attribute(:organization_id)
  end

  attributes do
    attribute(:organization_id, :uuid, allow_nil?: false, public?: true)
  end

  run do
    agent_version(Fixture.Execution.AgentVersion)
    step(Fixture.Execution.Step)
    invocation(Fixture.Execution.Invocation)
    runtime(Fixture.Execution.Runtime)
  end
end
