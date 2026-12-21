defmodule Harness.Execution.Roles.RoleOf do
  @moduledoc "The `agent_role` calculation of a run: the role its agent key plays (`Harness.Execution.Roles.role/1`)."
  use Ash.Resource.Calculation

  @impl true
  def load(_query, _opts, _context), do: [:agent_key]

  @impl true
  def calculate(runs, _opts, _context),
    do: Enum.map(runs, &Harness.Execution.Roles.role(&1.agent_key))
end
