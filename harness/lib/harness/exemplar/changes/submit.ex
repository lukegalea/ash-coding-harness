defmodule Harness.Exemplar.Changes.Submit do
  @moduledoc """
  The body of `Proposal.submit`: the proposal's `check_status` read from the
  mission verdict (`AshAgent.Mission.Verdict.normal/1`: `met` and `attested` pass,
  `not_met` fails, everything else needs a person; unknown never passes), the run
  and mission bound, and the state moved to `proposed`. Refuses when the lines
  moved since the proposal was assembled: the verdict was reached on other lines.
  """
  use Ash.Resource.Change

  alias AshAgent.Mission.Verdict
  alias Harness.Exemplar.Fence

  @doc "The check a verdict reads as."
  @spec check_status(term()) :: :passing | :failing | :needs_review
  def check_status(verdict) do
    case Verdict.normal(verdict) do
      "met" -> :passing
      "not_met" -> :failing
      _other -> :needs_review
    end
  end

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> AshStateMachine.transition_state(:proposed)
    |> Ash.Changeset.before_action(fn changeset ->
      verdict = Ash.Changeset.get_argument(changeset, :verdict)

      if Fence.digest(changeset.data.invoice_id) == changeset.data.digest do
        Ash.Changeset.force_change_attributes(changeset, %{
          verdict: verdict,
          check_status: check_status(verdict["verdict"]),
          run_id: Ash.Changeset.get_argument(changeset, :run_id),
          mission_id: Ash.Changeset.get_argument(changeset, :mission_id)
        })
      else
        Ash.Changeset.add_error(changeset,
          message: "the lines changed since the proposal was assembled: assemble it again"
        )
      end
    end)
  end
end
