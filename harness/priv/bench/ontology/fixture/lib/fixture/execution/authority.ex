defmodule Fixture.Execution.Authority do
  @moduledoc """
  The answers about people an invocation's approval asks for
  (`AshAgent.Approval.Authority`). An asker run requests nothing that waits for an
  approval (it is offered reads only, and runs as an evaluation), so the standard
  posture holds, no role has holders and nobody is an operator.
  """
  @behaviour AshAgent.Approval.Authority

  @impl true
  def posture(_tenant), do: {:standard, nil}

  @impl true
  def holders(_tenant, _role), do: []

  @impl true
  def administrator_role, do: :administrator

  @impl true
  def operator?(_actor), do: false
end
