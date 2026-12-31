defmodule Harness.Execution.Roles.Reviewer do
  @moduledoc """
  The `reviewer` role as an agent declared in code (`AshAgent.Roles.Agent`): its instructions and
  bound are the package's for the role, with their `{{variable}}` placeholders, which a run
  or a delegated child supplies.

  It reads a change and says what is wrong with it; it changes nothing. Its tools are a subset of the coding kit's: a child started
  with `delegate` is narrowed to tools its parent also holds
  (`AshAgent.Delegation`), so a parent that delegates to it must hold these.

  This is the role's agent for delegation. The open-ended `coder` version the seeds
  publish (`Harness.Dev.Seeds`) is a different, unbounded agent with the whole kit.
  """

  use AshAgent.Roles.Agent,
    role: :reviewer,
    key: "harness.role.reviewer",
    model_profile: "default",
    tools: [
      {Harness.ToolCall, :kit_read},
      {Harness.ToolCall, :kit_grep},
      {Harness.ToolCall, :kit_glob},
      {Harness.ToolCall, :stop}
    ]
end
