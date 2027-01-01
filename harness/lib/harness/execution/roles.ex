defmodule Harness.Execution.Roles do
  @moduledoc """
  The four roles of work split across runs (`AshAgent.Roles`) as agents declared in code:
  `planner`, `coder`, `reviewer` and `verifier`, plus the `lead` agent declared directly
  with `AshAgent.Agent` (`Harness.Execution.Roles.Lead`) so it can coordinate them. This
  module lists all five and says which role an agent key plays; the seeds publish them
  (`Harness.Dev.Seeds`).

  A run's role (`Harness.Execution.Run`'s `agent_role` calculation) is the role of its agent's
  key: one of the four role keys, or a `coder` version the seeds publish (`coder`, `coder-p3`,
  `coder-bench`, `coder-bench-wall`). The lead is not a package role and has no role value.
  An agent that plays none has no role.
  """

  alias Harness.Execution.Roles.{Coder, Lead, Planner, Reviewer, Verifier}

  @agents %{planner: Planner, coder: Coder, reviewer: Reviewer, verifier: Verifier, lead: Lead}
  @coder_keys ["coder", "coder-p3", "coder-bench", "coder-bench-wall"]

  @doc "The agent module of `role`, including the harness lead agent."
  @spec agent(AshAgent.Roles.role() | :lead) :: module()
  def agent(role) when is_map_key(@agents, role), do: Map.fetch!(@agents, role)

  @doc "The agent modules, in the order work passes through the roles, then the lead."
  @spec agents() :: [module()]
  def agents, do: Enum.map(AshAgent.Roles.roles(), &agent/1) ++ [agent(:lead)]

  @doc "The role whose agent has `key`, or the coder for the open-ended coder keys, or `nil`."
  @spec role(String.t() | nil) :: AshAgent.Roles.role() | nil
  def role(key) when key in @coder_keys, do: :coder

  def role(key) when is_binary(key),
    do: Enum.find(AshAgent.Roles.roles(), fn role -> agent(role).key() == key end)

  def role(_none), do: nil
end
