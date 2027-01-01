defmodule Harness.Execution.Executor.InVm do
  @moduledoc """
  The in-VM executor: today's routing, unchanged (P8.1).

  Every workspace effect the harness can have runs in the harness VM: the
  local worktree tools (`read_file`, `list_files`, `run_tests`) through
  `Harness.Tools.Local`, the `ash_edit` facade, the in-process memory
  search, and the 13 `ash_*` cards through the per-worktree daemon over
  loopback. This is the default executor for every run; the runner node
  (P8.2) is the second implementation of the same behaviour.
  """

  @behaviour Harness.Execution.Executor

  alias Harness.Edit.Facade
  alias Harness.Tools.Daemon
  alias Harness.Tools.Kit
  alias Harness.Tools.Local

  # The coding kit (engine 3.1): Harness.Tools.Kit over AshAgentTools.Kit.
  @kit_tools Kit.tools()

  @daemon_tools [
    "ash_describe",
    "ash_search",
    "ash_context",
    "ash_validate",
    "ash_can",
    "ash_forbidden",
    "ash_rules",
    "ash_transitions",
    "ash_processes",
    "ash_process_instance",
    "ash_decisions",
    "ash_reload",
    "ash_daemon_status"
  ]

  @impl true
  def execute(path, tool, args) do
    case tool do
      "read_file" ->
        Local.read_file(path, args)

      "list_files" ->
        Local.list_files(path, args)

      "run_tests" ->
        Local.run_tests(path, args)

      "ash_edit" ->
        Facade.edit(path, args)

      tool when tool in @kit_tools ->
        Kit.execute(path, tool, args)

      "memory_search" ->
        # Harness.Memory.Search is P4 work-in-progress and not
        # always compiled (the module file comes and goes with the
        # P4 rework); a missing module must degrade to a clean tool
        # error, never a crash inside dispatch. apply/3 with the
        # module atom also keeps the compiler from warning about a
        # statically-unresolvable call.
        if Code.ensure_loaded?(Harness.Memory.Search) do
          apply(Harness.Memory.Search, :run, [args])
        else
          {:error, {:memory_unavailable, "memory search not built (P4 in progress)"}}
        end

      tool when tool in @daemon_tools ->
        if is_map(args) and args["__closed_view"] in [true, "closed", :closed] do
          {:error,
           {:closed_child_view, "the workspace daemon tools cannot run in a closed child view"}}
        else
          if Application.get_env(:harness, :introspection_tools, true),
            do: Daemon.call(path, tool, args),
            else:
              {:error,
               {:tool_withheld,
                "the Ash introspection tools are withheld for this run (legibility arm)"}}
        end

      other ->
        {:error, {:unknown_tool, other}}
    end
  end
end
