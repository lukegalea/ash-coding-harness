defmodule Harness.Execution.Roles.Planner do
  @moduledoc """
  The `planner` role as an agent declared in code (`AshAgent.Roles.Agent`): its instructions and
  bound are the package's for the role, with their `{{variable}}` placeholders, which a run
  or a delegated child supplies.

  It reads the repository and says; it changes nothing. Its tools are the kit's reads plus
  `delegate` (`Harness.Execution.Run.delegate`), the one tool a run offers a model: the
  journey's planner splits the work across the role agents and folds their results. A child
  started with `delegate` is narrowed to tools its parent also holds (`AshAgent.Delegation`),
  so a parent that delegates to it must hold those; a mission bounds which agents its runs
  may delegate to with `admitted_agents` (`Harness.Mission.Missions`'s `:delegate_to`).

  This is the role's agent for delegation. The open-ended `coder` version the seeds
  publish (`Harness.Dev.Seeds`) is a different, unbounded agent with the whole kit.
  """

  use AshAgent.Roles.Agent,
    role: :planner,
    key: "harness.role.planner",
    model_profile: "default",
    tools: [
      {Harness.ToolCall, :kit_read},
      {Harness.ToolCall, :kit_grep},
      {Harness.ToolCall, :kit_glob},
      {Harness.Execution.Run, :delegate},
      {Harness.ToolCall, :stop}
    ]
end
