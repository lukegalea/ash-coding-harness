defmodule Fixture.Execution do
  @moduledoc """
  The machinery an asker run needs (`AshAgent`'s fragments): agent versions, runs, their
  journal of steps, and invocations. It belongs to the grading step, not to the model:
  no question is about these types, the overlay does not list them, and no person is
  given a grant on them. Every action here is called by `Fixture.Ask` with
  `authorize?: false`, as the grading step's machinery.
  """
  use Ash.Domain

  resources do
    resource(Fixture.Execution.AgentVersion)

    resource Fixture.Execution.Run do
      define(:start_run, action: :start, args: [:agent])
    end

    resource(Fixture.Execution.Step)
    resource(Fixture.Execution.Invocation)
  end
end
