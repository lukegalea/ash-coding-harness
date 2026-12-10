defmodule Harness.Tools.Daemon do
  @moduledoc """
  The daemon-backed tools, one entry per exposed card.

  The daemon advertises 16 cards (verified 2026-11-14); the programme
  exposes all of them EXCEPT `ash_decision_evaluate` and
  `ash_process_graph` (P3 slice contract) — `ash_edit` is NOT a daemon
  card (the `Harness.Edit.Facade` runs it via a mix task) and
  `run_tests`/`read_file`/`list_files` are local workspace operations.

  Every card call resolves the workspace's daemon port through
  `Harness.Daemons.Pool` and forwards through `Harness.Mcp.Client`.
  """

  alias Harness.Mcp.Client
  alias Harness.Daemons.Pool

  @doc """
  The exposed daemon cards and the argument each requires (the model
  provides them; a missing required argument is refused before any
  daemon round-trip).
  """
  def cards do
    %{
      "ash_describe" => [required: ["resource"], optional: ["action"]],
      "ash_search" => [required: ["query"], optional: []],
      "ash_context" => [required: ["name_path"], optional: []],
      "ash_validate" => [required: ["name_path"], optional: []],
      "ash_can" => [required: ["action"], optional: ["actor"]],
      "ash_forbidden" => [required: ["action"], optional: ["actor"]],
      "ash_rules" => [required: [], optional: ["resource"]],
      "ash_transitions" => [required: [], optional: ["resource"]],
      "ash_processes" => [required: [], optional: ["resource"]],
      "ash_process_instance" => [required: ["id"], optional: []],
      "ash_decisions" => [required: [], optional: ["domain"]],
      "ash_reload" => [required: [], optional: []],
      "ash_daemon_status" => [required: [], optional: []]
    }
  end

  @doc """
  Calls a daemon card against the workspace's daemon.

  `workspace_path` is the worktree path; `args` is the model's argument
  map (string keys). Returns `{:ok, payload_map}` or
  `{:error, reason}`.
  """
  def call(workspace_path, tool, args) do
    spec = cards()[tool]

    with :ok <- check_args(spec, args),
         {:ok, port} <- Pool.ensure_running(workspace_path) do
      Client.call(port, tool, args)
    end
  end

  defp check_args([required: required, optional: optional], args) do
    provided = Map.keys(args)

    missing = required -- provided
    unexpected = provided -- (required -- optional)

    cond do
      missing != [] -> {:error, {:missing_arguments, missing}}
      unexpected != [] -> {:error, {:unexpected_arguments, unexpected}}
      true -> :ok
    end
  end
end
