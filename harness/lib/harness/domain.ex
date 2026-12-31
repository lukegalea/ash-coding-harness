defmodule Harness.Domain do
  @moduledoc """
  The one domain of the harness: every resource lives in it.

  This version of Ash requires every resource to name a domain (or `nil`
  for domainless), and ash_oban's `oban` section requires a statically
  configured domain — so the run and invocation triggers inherit this one.
  One tenant, one owner: the domain stays small on purpose.
  """
  use Ash.Domain

  resources do
    resource(Harness.Drive.Acceptance)
    resource(Harness.Catalog.Project)
    resource(Harness.Execution.AgentVersion)
    resource(Harness.Execution.Mission)
    resource(Harness.Execution.Run)
    resource(Harness.Execution.Step)
    resource(Harness.Execution.Invocation)
    resource(Harness.Mission.Workspace)
    resource(Harness.Mission.DaemonRegistry)
    resource(Harness.ModelCall)
    resource(Harness.Note)
    resource(Harness.Memory.Record)
    resource(Harness.RepoFile)
    resource(Harness.ToolCall)
    resource(Harness.Checkpoint)
    resource(Harness.Objection)
    resource(Harness.Execution.Evidence)
    resource(Harness.Mesh.Peer)
    resource(Harness.Mesh.Message)
    resource(Harness.Mesh.Memory)
    resource(Harness.Mission.Template)
    resource(Harness.Mission.Routine)
    resource(Harness.Mission.Cycle)
    resource(Harness.Work.Item)
    resource(Harness.Work.Ref)
    resource(Harness.Work.Assertion)
    resource(Harness.Work.Outbound)
    resource(Harness.Drive.Landing)
    resource(Harness.Drive.Closure)
    resource(Harness.ParkRequest)
    resource(Harness.Promotion.Slot)
    resource(Harness.Promotion.Candidate)
    resource(Harness.Promotion.ShadowRun)
    resource(Harness.Promotion.SeamRow)
    resource(Harness.Promotion.CheckRecord)
  end
end
