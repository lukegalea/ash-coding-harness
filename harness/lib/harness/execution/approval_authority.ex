defmodule Harness.Execution.ApprovalAuthority do
  @moduledoc """
  `:small_team` posture for the local harness: the owner holds every
  approver role, so a single owner can self-approve a governed effect
  that no approval declaration asks of them.
  """
  @behaviour AshAgent.Approval.Authority

  @impl true
  def posture(_tenant) do
    {:small_team, nil}
  end

  @impl true
  def holders(_tenant, role) when role in [:approver, :administrator] do
    [Harness.Execution.Identity.owner_id()]
  end

  def holders(_tenant, _other_role) do
    []
  end

  @impl true
  def administrator_role do
    :administrator
  end

  @impl true
  def operator?(_actor) do
    false
  end
end
