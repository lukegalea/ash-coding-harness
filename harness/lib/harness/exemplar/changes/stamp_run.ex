defmodule Harness.Exemplar.Changes.StampRun do
  @moduledoc """
  Records the run that wrote a row: the governed invocation puts `ash_agent.run_id`
  in the changeset context (`AshAgent.Mission.Person` reads the same key), and a
  write by anything else (a seed, a person) leaves the row's run as it was.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    case changeset.context do
      %{ash_agent: %{run_id: run_id}} when is_binary(run_id) ->
        field = if :last_run_id in attribute_names(changeset), do: :last_run_id, else: :run_id
        Ash.Changeset.force_change_attribute(changeset, field, run_id)

      _other ->
        changeset
    end
  end

  defp attribute_names(changeset),
    do: changeset.resource |> Ash.Resource.Info.attributes() |> Enum.map(& &1.name)
end
