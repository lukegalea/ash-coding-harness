defmodule Harness.Execution.Roles.Planner do
  @moduledoc """
  The `planner` role as an agent declared in code (`AshAgent.Roles.Agent`): its instructions and
  bound are the package's for the role, with their `{{variable}}` placeholders, which a run
  or a delegated child supplies.

  It reads the repository and says; it changes nothing. Its tools are the kit's reads and
  `stop`; it holds no editing, test or delegation tool. A child is narrowed to the tools
  its parent holds (`AshAgent.Delegation`), so a planner cannot start a working child.
  Delegation belongs to `Harness.Execution.Roles.Lead`, whose tools cover the coder,
  reviewer and verifier and which holds `delegate`.
  """

  use AshAgent.Roles.Agent,
    role: :planner,
    key: "harness.role.planner",
    model_profile: "default",
    tools: [
      {Harness.ToolCall, :kit_read},
      {Harness.ToolCall, :kit_grep},
      {Harness.ToolCall, :kit_glob},
      {Harness.ToolCall, :stop}
    ]
end
