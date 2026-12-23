defmodule Fixture.Resource do
  @moduledoc """
  The fixture's platform base. Every resource uses it, so every resource carries the
  tenant boundary and the grant union (`AshPlatform.Security.Policies`).

  The fixture keeps no event log, so every resource passes `audit?: false`, and nothing
  is soft-deleted, so every resource passes `archival?: false`.

  Every resource also carries `AshAgent.Effects`, and every action of every resource
  declares what it does: a tool whose action has no declaration is dropped from an agent
  run's toolset without an error (`AshAgent.Run.Toolset.build/3`), so a missing one would
  read as a type nobody can ask about. `AshAsker.Toolset.lint/2` catches that drop.
  """
  use AshPlatform.Resource, extensions: [AshAgent.Effects]
end
