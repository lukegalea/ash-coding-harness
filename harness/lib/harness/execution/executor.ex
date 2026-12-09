defmodule Harness.Execution.Executor do
  @moduledoc """
  The run's execution seam: where a tool call's workspace effect happens.

  `Harness.ToolCall.Actions.dispatch` resolves the run's workspace worktree,
  then routes the call through an executor implementing this behaviour
  (the runner-node separation):

    * `Harness.Execution.Executor.InVm` — the status quo: the local
      worktree tools, the edit facade, the memory search and the
      per-worktree daemon all run in the harness VM. The default for every
      run; P8.1 is a pure refactor of the existing routing, so runs are
      byte-identical.
    * `Harness.Execution.Executor.RunnerNode` (P8.2) — the same tool
      surface, executed on a paired runner node behind one MCP endpoint.

  The behaviour is deliberately narrow: one routed call in, one result
  out. The dispatch pipeline around it — argument normalization, workspace
  resolution, result encoding, the 32 KB cap and the journal — is the
  harness's record-keeping and stays in `Actions`. Results and *tool*
  failures cross this seam as data, never as side effects: an
  `{:error, reason}` is a failure the model can read (daemon down, stale
  digest, a red test run), not an action failure.
  """

  @type t :: module()

  @doc """
  Execute one tool call against the workspace.

  `workspace_path` is the run's worktree path; `tool` the model-facing
  tool name; `args` the normalized argument map (string keys). Returns
  `{:ok, payload}` or `{:error, reason}`.
  """
  @callback execute(workspace_path :: String.t(), tool :: String.t(), args :: map()) ::
              {:ok, term()} | {:error, term()}
end
