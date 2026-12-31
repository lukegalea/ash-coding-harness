defmodule Harness.ToolCall.Actions do
  @moduledoc """
  The tool implementations. Every tool action delegates here: resolve
  the workspace, execute the call through the run's executor (the
  `Harness.Execution.Executor` seam — in-VM by default), journal the
  call, return the result JSON.

  A tool *failure* (stale digest, daemon down, a red test run) is not an
  action failure: it is returned as `{:ok, %{"ok" => false, ...}}` so the
  model sees the diagnostic and the run can continue. Only a dispatch
  that cannot resolve its workspace returns an error, and even that is
  encoded as a failure payload.
  """

  require Ash.Query

  alias Harness.Execution.Executor
  alias Harness.Mission.PathScope

  # The error kinds that are a refusal, not a failure: a write outside the mission's scope, and a
  # timeout above a tool's ceiling.
  @refusals [:out_of_scope, :timeout_above_ceiling]

  @doc false
  # The typed stop is a statement about the run, not a workspace effect: it needs no
  # workspace and no executor, validates its payload, and journals the call.
  def dispatch(input, _opts, context, "stop") do
    started = System.monotonic_time(:millisecond)

    args =
      try do
        argmap(input)
      rescue
        _ -> %{}
      end

    outcome =
      case Harness.TypedStop.new_with_request(args) do
        {:ok, park, needed} ->
          payload = %{
            "stopped" => true,
            "kind" => Atom.to_string(park.kind),
            "detail" => park.detail
          }

          payload = if needed == [], do: payload, else: Map.put(payload, "needed", needed)
          {:ok, payload}

        {:error, reason} ->
          {:error, {:stop_refused, reason}}
      end

    duration = System.monotonic_time(:millisecond) - started

    {result, exit} =
      case outcome do
        {:ok, payload} -> {encode(%{"ok" => true, "result" => payload}), 0}
        {:error, reason} -> {encode(%{"ok" => false, "error" => reason_text(reason)}), 1}
      end

    journal_id =
      journal(
        context,
        input,
        "stop",
        input.arguments,
        result,
        status_of(outcome),
        exit,
        duration,
        nil
      )

    model_result = cap_result(result, journal_id)
    complete_invocation(context, input, outcome, model_result)
    {:ok, model_result}
  end

  @doc false
  def dispatch(input, _opts, context, tool) do
    started = System.monotonic_time(:millisecond)

    # The model's input and the tool bodies are both vendor-shaped or
    # model-shaped; a raise anywhere in here must become a *structured
    # error* the model can read, not an `outcome_unknown` invocation —
    # the vendor parks the run on `waiting:tools` for those. An earlier
    # `argmap` sat *outside* this try, a nil `arguments`
    # raised there, and the tour run parked with nothing to fail it.
    outcome =
      try do
        args = argmap(input)

        if tool in Harness.Loop.Handles.tools() do
          Harness.Loop.Handles.run(tool, args, run_id_of(input))
        else
          # A timeout above the tool's ceiling is refused with a teaching error, before the
          # tool starts (the invocation's lease follows the ceiling, never the request).
          with :ok <- Harness.Execution.InvocationLease.check(tool, args) do
            case workspace(input) do
              {:error, reason} ->
                {:error, {:workspace_unavailable, reason}}

              {:ok, path} ->
                with {:ok, args} <- in_scope(tool, args, path, input) do
                  args =
                    tool
                    |> run_args(args, input)
                    |> put_closed_view(input)

                  resolve_executor().execute(path, tool, args)
                end
            end
          end
        end
      rescue
        e -> {:error, {:dispatch_raised, Exception.message(e)}}
      catch
        kind, reason -> {:error, {:dispatch_raised, "#{kind}: #{inspect(reason)}"}}
      end

    duration = System.monotonic_time(:millisecond) - started

    # What an edit applied, from the kit (`:__applied`, see `Harness.Tools.Kit`): journaled with
    # the call, never shown to the model.
    {outcome, applied} = split_applied(outcome)

    {result, exit} =
      case outcome do
        {:ok, payload} ->
          {encode(%{"ok" => true, "result" => payload}), 0}

        {:error, reason} ->
          {encode(%{"ok" => false, "error" => reason_text(reason)}), 1}

        # Total by construction (the try above), but never trust a new
        # caller's shape over a parked run.
        other ->
          {encode(%{"ok" => false, "error" => "internal: " <> inspect(other)}), 1}
      end

    status = status_of(outcome)

    # R2 (2026-12-02): the journal keeps the FULL result; only the model's
    # view (the return value, and the invocation row the vendor may replay)
    # is capped. Before this, the cap ran first and the dropped tail was
    # lost for good, so attribution and result handles (orchestration
    # contract Slice A) had nothing to read. The model-visible bytes are
    # unchanged: `cap_result/1` is deterministic over the journaled text.
    # The normalized `args` is a local of the try above — it is unbound
    # when `argmap` raised (an earlier incident), so the journal takes the
    # raw vendor arguments (Jason encodes nil, maps and lists all).
    journal_id =
      journal(context, input, tool, input.arguments, result, status, exit, duration, applied)

    object_to(status, outcome, context, input, tool, journal_id)

    # The intent record at the mechanism-tag point — one row
    # per apply_edit call, routed or fallen back (a route rejection is the
    # one place a decision falls to the model explicitly today).
    record_intent(input, tool, input.arguments, result)

    # Slice 3.2: a capped result names its journal row as a handle
    # (`tc:<id>`), which `handle_peek` / `handle_grep` read back in pieces.
    model_result = cap_result(result, journal_id)
    complete_invocation(context, input, outcome, model_result)
    {:ok, model_result}
  end

  # A late completion, for a race the acceptance tours recorded (
  # both hosts): the invocation's lease expired while this call was still in
  # flight (a heavy tool against a cold daemon), so the reconcile sweep marked
  # it `outcome_unknown` and asked a *person* to settle it — and the unattended
  # tour has none. The run then parks on `waiting:tools` — and nothing
  # re-steps it: `needs_step` is derived from "no open invocations", and
  # `outcome_unknown` is not final. Note the vendor fails a run at its
  # deadline only *at claim time*, and a parked run is never claimed — the
  # deadline on a parked run is enforced by
  # `Harness.Execution.DeadlineReaper`, not by the vendor.
  #
  # The result that just arrived *is* the settlement: the effect happened and
  # it came back with this payload, so close the row through the vendor's
  # `complete_external` (a callback for a row that is already final only
  # appends evidence, so a double-arrival — this and the sweep, or a person —
  # is harmless: one wins the fence, the other records evidence).
  #
  # Gated on a clean daemon response: a raised dispatch (the daemon may have
  # died mid-effect) stays with the vendor's conservative `outcome_unknown` +
  # resolution path, which exists for exactly that case. Best-effort either
  # way: a refused close (fence, policy) must never fail the tool — the row
  # then reconciles as it does today.
  defp complete_invocation(context, input, {:ok, _payload}, result) do
    case input.context[:ash_agent] || %{} do
      %{invocation_id: id} when is_binary(id) ->
        payload =
          case Jason.decode(result) do
            {:ok, map} when is_map(map) ->
              map

            # A capped result is not valid JSON (the truncation marker);
            # keep it whole under one key instead of dropping it.
            _ ->
              %{"raw" => result}
          end

        with {:ok, [row]} <- read_one(Harness.Execution.Invocation, id),
             # Chaos kill point: the result is in hand, the settlement is not committed.
             # Stopped here the effect ran and the row says unknown (Harness.Faults).
             Harness.Faults.point(:after_tool_result_before_settlement, %{invocation_id: id}),
             {:ok, _} <-
               Ash.update(
                 row,
                 %{outcome: :succeeded, via: "daemon_journal", result: payload},
                 action: :complete_external,
                 actor: context.actor,
                 tenant: context.tenant
               ) do
          :ok
        else
          # Fenced (the epoch moved first), refused by policy, or the row is
          # gone: the row reconciles as it does today.
          _ ->
            :ok
        end

      _ ->
        :ok
    end
  rescue
    _ ->
      :ok
  end

  defp complete_invocation(_context, _input, _other, _result), do: :ok

  # The run's executor. P8.1: every workspace is served in-VM — the
  # status quo, behind the behaviour seam. P8.2 resolves it from the
  # mission registry row (kind: daemon | runner) instead of this default.
  defp resolve_executor, do: Executor.InVm

  # The model's context is a budget: the vendor replays the whole transcript
  # on every turn, so a tool result is bounded at the source. An unbounded
  # result (a whole-tree listing is ~4.3 MB / ~1 M tokens for this repo)
  # overflows the model window and the run stalls to its deadline. The cap
  # keeps the head, where the summary fields sit, and the marker tells the
  # model to re-request with a narrower path or prefix.
  #
  # 32 KB, not 100 KB: the cap is per result, but results accumulate across
  # turns — a 13-call exploration tour carrying 100 KB listings burned the
  # 250k token budget (an early dogfood run: 255k spent, parked before its
  # final answer). At 32 KB the same tour lands at roughly half the spend
  # and the whole-tree listing still shows ~500 paths.
  @result_chars 32_000

  @doc false
  # Public for the R2 test: the model view of a journaled result.
  def cap_result(result, journal_id \\ nil)

  def cap_result(result, journal_id) when is_binary(result) do
    if byte_size(result) <= @result_chars do
      result
    else
      where =
        if is_binary(journal_id),
          do:
            "the full result (#{String.length(result)} chars) is handle tc:#{journal_id}: read more with " <>
              "handle_peek(handle, offset, limit) or search it with handle_grep(handle, pattern)",
          else: "re-request with a narrower path or prefix"

      "#{String.slice(result, 0, @result_chars)}... [result truncated at #{@result_chars} chars; #{where}]"
    end
  end

  # --- resolution ---------------------------------------------------------

  # The workspace worktree path: run -> subject (Harness.Mission.Workspace)
  # -> path. The governed context carries the invocation's id (the
  # in-loop context would carry run_id directly); the invocation row
  # bridges to the run.
  #
  # Must never raise: a raised dispatch is recorded as invocation
  # `outcome_unknown` (the vendor: the effect may have happened), and an
  # outcome_unknown invocation is not a final status — the run would park
  # on `waiting:tools` until its deadline. Every lookup failure degrades
  # to the workspace-unavailable error the dispatch encodes as a tool
  # failure instead.
  defp workspace(input) do
    ash = input.context[:ash_agent] || %{}

    # The vendor's governed context (`Executor.context/1`) is an atom-keyed
    # map: invocation_id, invocation_key, lease_epoch[, lease_token] — no
    # run_id. The in-loop context carries run_id directly. Accept both
    # key spellings, atoms first.
    run_id =
      ash[:run_id] ||
        ash[:run_id] ||
        invocation_run_id(ash[:invocation_id] || ash[:invocation_id])

    case run_id do
      nil ->
        {:error, :no_run}

      run_id ->
        with {:ok, [run]} <- read_one(Harness.Execution.Run, run_id),
             {:ok, subject} <- subject_module(run.subject_type),
             {:ok, [ws]} <- read_one(subject, run.subject_id) do
          {:ok, ws.path}
        else
          _ ->
            {:error, :no_workspace}
        end
    end
  rescue
    _ ->
      {:error, :no_workspace}
  end

  # The vendor's governed context (`context.ash_agent`) carries the
  # invocation id, not the run id; bridge through the invocation row.
  defp invocation_run_id(nil), do: nil

  defp invocation_run_id(id) do
    case read_one(Harness.Execution.Invocation, id) do
      {:ok, [inv]} -> inv.run_id
      _ -> nil
    end
  end

  # All callers look up a record by its primary key. Ash 3's filter macro
  # expands at compile time, so the condition is an interpolated expression
  # (the vendor's own idiom); a keyword list passed as a variable is not a
  # valid condition ("Invalid reference conditions").
  defp read_one(resource, id) do
    resource
    |> Ash.Query.new()
    |> Ash.Query.filter(id == ^id)
    |> Ash.read(authorize?: false)
  end

  # Strict allowlist: the subject type comes from a DB column, so we must
  # never turn arbitrary strings into atoms (atom-table growth). Referencing
  # the modules here also guarantees they are loaded — `to_existing_atom`
  # would crash on a module the BEAM has not yet referenced.
  @subject_modules %{
    "Harness.Mission.Workspace" => Harness.Mission.Workspace
  }

  defp subject_module(name) do
    case Map.get(@subject_modules, name) do
      nil -> {:error, :no_subject}
      mod -> {:ok, mod}
    end
  end

  defp argmap(input) do
    input.arguments
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  # --- the journal --------------------------------------------------------

  defp split_applied({:ok, %{__applied: applied} = payload}),
    do: {{:ok, Map.delete(payload, :__applied)}, applied}

  defp split_applied(outcome), do: {outcome, nil}

  # The files the call read or wrote: the file an applied edit changed, else the one the call
  # names. (A rewrite's files are in its result, which the journal keeps whole.)
  defp paths_of(_tool, _args, %{path: path}), do: [path]

  defp paths_of(_tool, args, nil) do
    case args do
      %{"path" => path} when is_binary(path) and path != "" -> [path]
      %{"input" => %{"path" => path}} when is_binary(path) and path != "" -> [path]
      _ -> []
    end
  end

  # The workspace a run works in, when its subject is one.
  defp workspace_id_of(nil), do: nil

  defp workspace_id_of(run_id) do
    case Ash.get(Harness.Execution.Run, run_id, authorize?: false) do
      {:ok, %{subject_type: "Harness.Mission.Workspace", subject_id: id}} when is_binary(id) -> id
      _ -> nil
    end
  rescue
    _ -> nil
  end

  # A call a gate or a scope turned away is `:refused`: it changed nothing and says why. Any other
  # failure is `:error`.
  defp status_of({:ok, _payload}), do: :ok
  defp status_of({:error, {kind, _message}}) when kind in @refusals, do: :refused
  defp status_of(_other), do: :error

  # A refusal is also an objection: a `:block` row naming the gate, keyed to the call it was
  # about, so a person reads what was turned away and what became of it.
  defp object_to(:refused, {:error, {gate, message}}, context, input, tool, journal_id) do
    case run_id_of(input) do
      nil ->
        :ok

      run_id ->
        Harness.Loop.Objections.record(
          %Harness.Loop.ObjectionDecision{
            action: :block,
            reason: message,
            markers: [tool]
          },
          %{run_id: run_id, tool_call_id: journal_id, gate: Atom.to_string(gate)},
          actor: context.actor,
          tenant: context.tenant
        )
    end
  end

  defp object_to(_status, _outcome, _context, _input, _tool, _journal_id), do: :ok

  # Best-effort: a journal failure must never fail the tool.
  defp journal(context, input, tool, args, result, status, exit, duration, applied) do
    run_id =
      case input.context[:ash_agent] || %{} do
        %{run_id: run_id} when is_binary(run_id) ->
          run_id

        %{invocation_id: invocation_id} when is_binary(invocation_id) ->
          invocation_run_id(invocation_id)

        _ ->
          nil
      end

    Harness.ToolCall.Journal.record(
      %{
        run_id: run_id,
        workspace_id: workspace_id_of(run_id),
        tool: tool,
        args: args,
        result: result,
        status: status,
        exit_code: exit,
        duration_ms: duration,
        paths: paths_of(tool, args, applied),
        digest_before: applied && applied.before,
        digest_after: applied && applied.after,
        symbols: applied && applied[:symbols]
      },
      actor: context.actor,
      tenant: context.tenant
    )
  rescue
    _ ->
      nil
  end

  # The intent record at the mechanism-tag point — one row
  # per apply_edit call, routed or fallen back (a route rejection is the
  # one place a decision falls to the model explicitly today). 
  # one row per `run` call at `action.catalog` — decided or refused.
  defp record_intent(input, "apply_edit", args, result) do
    case run_id_of(input) do
      nil ->
        :ok

      run_id ->
        Harness.Intent.Record.from_tool_call(%{
          "tool" => "apply_edit",
          "run_id" => run_id,
          "args" => encode(args),
          "result" => result,
          "seq" => nil
        })
        |> case do
          nil -> :ok
          record -> Harness.Intent.Record.emit(record)
        end
    end
  end

  defp record_intent(input, "run", args, result) do
    Harness.Action.Run.record(run_id_of(input), args, result)
  end

  defp record_intent(_input, _tool, _args, _result), do: :ok

  # The tools that write the one file their `path` names.
  @writes_path ~w(write edit apply_edit edit_symbol edit_section edit_json)
  # The tools that know which files they change only once they have read their arguments.
  @writes_many ~w(run rewrite ash_edit shell)

  # Every tool that writes is held to the files the run's mission was approved for
  # (`Harness.Mission.PathScope`), here, where all of them pass. A tool in `@writes_many` is
  # given the scope and asks it itself. It is always set, over anything the model sent under
  # that name, and never reaches the journal, which takes the raw vendor arguments.
  defp in_scope(tool, args, root, input) when tool in @writes_path do
    with {:ok, scope} <- PathScope.for_run(run_id_of(input)),
         {:ok, _absolute, path} <- AshAgentTools.Kit.resolve(root, args["path"]),
         :ok <- PathScope.check(scope, [path]) do
      {:ok, args}
    else
      {:error, {:out_of_scope, _message}} = refused -> refused
      # No path, or one outside the workspace: the tool refuses it with its own message.
      {:error, _reason} -> {:ok, args}
    end
  end

  defp in_scope(tool, args, _root, input) when tool in @writes_many do
    with {:ok, scope} <- PathScope.for_run(run_id_of(input)),
         do: {:ok, Map.put(args, "__write_scope", scope)}
  end

  defp in_scope(_tool, args, _root, _input), do: {:ok, args}

  # (DIGEST-CHAIN): an `apply_edit` call carries the governed
  # invocation's key, `run:<run>:<step>:<tool call>`, so the kit knows which
  # model turn made it and can tell a sibling of an edit it already applied
  # (`Harness.Edit.Rebase`). Like `__write_scope` it never reaches the journal:
  # the journal takes the raw vendor arguments, and the kit pops the key
  # before the router sees the call.
  defp run_args("apply_edit", args, input) do
    case input.context[:ash_agent] do
      %{invocation_key: key} when is_binary(key) -> Map.put(args, "__call", key)
      _ -> args
    end
  end

  # The `test` tool runs the test check the run's task declared, when it did
  # (an Ash-free repository has no `mix test`): a command, or an ExUnit check
  # with the same spec and base the done-condition uses. Set here, from the
  # mission, over anything the model sent under either name.
  defp run_args("test", args, input) do
    args = args |> Map.delete("__task_test") |> Map.delete("__task_exunit")

    case Harness.Mission.TaskTest.for_run(run_id_of(input)) do
      command when is_binary(command) ->
        Map.put(args, "__task_test", command)

      nil ->
        case Harness.Mission.TaskTest.exunit_for_run(run_id_of(input)) do
          nil -> args
          spec -> Map.put(args, "__task_exunit", spec)
        end
    end
  end

  defp run_args(_tool, args, _input), do: args

  # The closed child view is a setting recorded on the run; every tool that
  # launches child code reads this hidden flag and passes it to ChildEnv.
  defp put_closed_view(args, input) do
    if Harness.Execution.ClosedChildView.view_for_run_id(run_id_of(input)) == "closed",
      do: Map.put(args, "__closed_view", "closed"),
      else: args
  end

  # The run a tool call belongs to (in-loop context, or via its invocation).
  defp run_id_of(input) do
    case input.context[:ash_agent] || %{} do
      %{run_id: run_id} when is_binary(run_id) -> run_id
      %{invocation_id: id} when is_binary(id) -> invocation_run_id(id)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp encode(payload) do
    {:ok, text} = Jason.encode(payload)
    text
  end

  # A structured edit error reaches the model as the task's own JSON report
  # (what was wrong, the diagnostics, whether the file was reverted), not as
  # an inspected Elixir term.
  defp reason_text({:edit_rejected, %{} = report}), do: Map.put(report, "kind", "edit_rejected")

  defp reason_text({:nonzero_exit, code, %{} = report}),
    do: Map.merge(report, %{"kind" => "edit_failed", "exit_status" => code})

  # `{kind, message}` errors (the kit's, unknown_tool, dispatch_raised)
  # read as "kind: message", not as an inspected tuple.
  defp reason_text({kind, detail}) when is_atom(kind) and is_binary(detail),
    do: "#{kind}: #{detail}"

  defp reason_text(reason) when is_atom(reason), do: to_string(reason)
  defp reason_text(reason), do: inspect(reason)
end

defmodule Harness.ToolCall.Actions.AshDescribe do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "ash_describe")
end

defmodule Harness.ToolCall.Actions.AshSearch do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "ash_search")
end

defmodule Harness.ToolCall.Actions.AshContext do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "ash_context")
end

defmodule Harness.ToolCall.Actions.AshValidate do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "ash_validate")
end

defmodule Harness.ToolCall.Actions.AshCan do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "ash_can")
end

defmodule Harness.ToolCall.Actions.AshForbidden do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "ash_forbidden")
end

defmodule Harness.ToolCall.Actions.AshRules do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "ash_rules")
end

defmodule Harness.ToolCall.Actions.AshTransitions do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "ash_transitions")
end

defmodule Harness.ToolCall.Actions.AshProcesses do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "ash_processes")
end

defmodule Harness.ToolCall.Actions.AshProcessInstance do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "ash_process_instance")
end

defmodule Harness.ToolCall.Actions.AshDecisions do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "ash_decisions")
end

defmodule Harness.ToolCall.Actions.AshReload do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "ash_reload")
end

defmodule Harness.ToolCall.Actions.AshDaemonStatus do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "ash_daemon_status")
end

defmodule Harness.ToolCall.Actions.ReadFile do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "read_file")
end

defmodule Harness.ToolCall.Actions.ListFiles do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "list_files")
end

defmodule Harness.ToolCall.Actions.RunTests do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "run_tests")
end

defmodule Harness.ToolCall.Actions.AshEdit do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "ash_edit")
end

defmodule Harness.ToolCall.Actions.MemorySearch do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "memory_search")
end

defmodule Harness.ToolCall.Actions.HandlePeek do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "handle_peek")
end

defmodule Harness.ToolCall.Actions.HandleGrep do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "handle_grep")
end

defmodule Harness.ToolCall.Actions.KitRead do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "read")
end

defmodule Harness.ToolCall.Actions.KitGrep do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "grep")
end

defmodule Harness.ToolCall.Actions.KitGlob do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "glob")
end

defmodule Harness.ToolCall.Actions.KitEdit do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "edit")
end

defmodule Harness.ToolCall.Actions.KitApplyEdit do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "apply_edit")
end

defmodule Harness.ToolCall.Actions.KitWrite do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "write")
end

defmodule Harness.ToolCall.Actions.KitShell do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "shell")
end

defmodule Harness.ToolCall.Actions.KitRun do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "run")
end

defmodule Harness.ToolCall.Actions.KitTest do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "test")
end

defmodule Harness.ToolCall.Actions.KitDiagnostics do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "diagnostics")
end

defmodule Harness.ToolCall.Actions.KitEditSymbol do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "edit_symbol")
end

defmodule Harness.ToolCall.Actions.KitEditSection do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "edit_section")
end

defmodule Harness.ToolCall.Actions.KitEditJson do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "edit_json")
end

defmodule Harness.ToolCall.Actions.KitRewrite do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "rewrite")
end

defmodule Harness.ToolCall.Actions.Stop do
  use Ash.Resource.Actions.Implementation

  @impl true
  def run(input, opts, context),
    do: Harness.ToolCall.Actions.dispatch(input, opts, context, "stop")
end
