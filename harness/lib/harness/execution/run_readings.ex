defmodule Harness.Execution.RunReadings do
  @moduledoc """
  How runs are doing, for the person asking: the harness's resources handed to the package's
  gatherer (`AshAgent.Run.Readings`), which reads them as `:actor` and gives each run's reading
  (`AshAgent.Run.Reading`).

      {:ok, readings} = RunReadings.read([run.id])
      %{reading: :stalled, reasons: [%{code: :lease_expired} | _]} = readings[run.id]

  The actor is the owner unless one is given. Nothing is written, and nothing is asked of a model.

  The harness's runs do not carry `AshAgent.Delegation`, so each run is read alone: a run's children
  are linked by its mission's goal item, which a reading does not follow. The limits are the
  package's, the sweeps being every minute.
  """

  alias Harness.Execution.{Identity, Invocation, Run, Step}

  @doc "The reading of each run in `ids` that `opts[:actor]` may read, by id."
  @spec read([Ash.UUID.t()], keyword()) ::
          {:ok, %{optional(Ash.UUID.t()) => AshAgent.Run.Reading.t()}} | {:error, term()}
  def read(ids, opts \\ []) do
    AshAgent.Run.Readings.read(ids,
      run: Run,
      step: Step,
      invocation: Invocation,
      actor: Keyword.get(opts, :actor, Identity.owner_actor()),
      limits: Keyword.get(opts, :limits, [])
    )
  end
end
