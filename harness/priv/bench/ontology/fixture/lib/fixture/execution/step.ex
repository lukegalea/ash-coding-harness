defmodule Fixture.Execution.Step do
  @moduledoc """
  A run's journal (`AshAgent.Step`): one row per message, the model's turns with the
  tool calls they made, and each tool's result.
  """
  use Ash.Resource,
    domain: Fixture.Execution,
    data_layer: AshPostgres.DataLayer,
    fragments: [AshAgent.Step]

  postgres do
    table("agent_steps")
    repo(Fixture.Repo)
  end
end
