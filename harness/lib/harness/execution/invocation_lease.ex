defmodule Harness.Execution.InvocationLease do
  @moduledoc """
  How long a tool call's invocation lease lasts: derived per call, from the call's own timeout.

  The vendor's `claim` takes a lease of `lease_for` milliseconds (default 300 000) and does not
  renew it while the tool runs. The `:reconcile` sweep reads an `executing` row whose lease has
  passed as a worker that died: a tool that may be repeated (reads, searches) is queued again, and
  any other is marked `outcome_unknown` and handed to a person, whether or not its process is
  still working. `shell` and `run` may run for 1810 s and `test` for 960 s, so a live call outlived
  the lease and was declared unknown while it was still running (the run then waited on a
  resolution nobody was there to give, and the live call's own result was refused by the fence
  when it arrived).

  There is no universal lease. This module is a resource-level change on
  `Harness.Execution.Invocation`, scoped to `:claim`, that sets the lease the claim takes from the
  row it is claiming (`for_row/1`, `lease_ms/3`):

    * a tool whose duration is a `timeout` argument (`shell`, `run`): the requested seconds, clamped
      to the tool's own ceiling, plus the grace of the `timeout -k` it runs under, plus the margin;
    * a tool with a fixed cap (`test`, `diagnostics`, `ash_edit`): that cap and its grace, plus
      the margin;
    * every other tool: a default for its declared kind (`read` and `search` 120 s, the longest
      the daemon, memory and ledger waits take; `edit` 300 s: the path ledger's 120 s wait and a
      format check), plus the margin.

  A request above the tool's ceiling is refused (`check/2`, called by the dispatch before the tool
  starts) with an error that says what the ceiling is and how to lower the request. The tool used to
  clamp it silently, so the model never learned that it had not got the time it asked for. The
  claim comes before the dispatch, so the lease of a row that is refused follows the ceiling.

  `Harness.Lint.ToolCeilingTest` derives every number here from the tools themselves and holds
  `Oban.Lifeline`'s `rescue_after` above the largest lease (`max_lease_ms/0`) with margin.
  The margin is `config :harness, #{inspect(__MODULE__)}, margin_ms:` (default 60 000): the claim,
  the workspace lookup before the tool starts and the journal commit after it.
  """

  use Ash.Resource.Change

  alias AshAgent.Invocation.Target

  @default_margin_ms 60_000

  # Tools whose duration is the model's `timeout` argument, in seconds, and clamped by the tool:
  # {default, ceiling} from the tool itself. The grace is the `-k` of `Kit.sh`'s `timeout`.
  @argument_grace_s 10
  @argument_tools %{"kit_shell" => "shell", "kit_run" => "run"}

  # Tools with a cap of their own, {seconds, grace}. `diagnostics` is the kit's (`@timeout_s 900`,
  # `Kit.sh`'s grace); the others publish theirs.
  @diagnostics_budget {900, 10}

  # What a tool with no timeout of its own gets, by declared kind (seconds).
  @kind_default_s %{read: 120, search: 120, edit: 300}
  @fallback_default_s 300

  @doc "The margin, in milliseconds, added to every call's own bound."
  @spec margin_ms() :: pos_integer()
  def margin_ms,
    do:
      :harness
      |> Application.get_env(__MODULE__, [])
      |> Keyword.get(:margin_ms, @default_margin_ms)

  @doc """
  The lease, in milliseconds, for a call of the tool action `action` (`"kit_shell"`, or its atom)
  with the arguments `args` as requested, whose declared effect kind is `kind`. A timeout above the
  tool's ceiling counts as the ceiling.
  """
  @spec lease_ms(String.t() | atom(), map() | nil, atom() | nil) :: pos_integer()
  def lease_ms(action, args, kind), do: bound_ms(to_string(action), args, kind) + margin_ms()

  @doc """
  `:ok` when the request is within the tool's ceiling, else `{:error, {:timeout_above_ceiling,
  message}}` whose message names the ceiling and how to lower the request. `tool` is the name the
  dispatch knows the tool by (`"shell"`, `"run"`); only the tools that take a `timeout` argument can
  be refused.
  """
  @spec check(String.t(), map() | nil) :: :ok | {:error, {:timeout_above_ceiling, String.t()}}
  def check(tool, args) do
    with true <- tool in Map.values(@argument_tools),
         requested when is_integer(requested) <- requested_s(args),
         {default, ceiling} = Harness.Action.Run.timeout_bounds(),
         true <- requested > ceiling do
      {:error,
       {:timeout_above_ceiling,
        "the #{tool} tool's timeout is at most #{ceiling} s and you asked for #{requested} s, so " <>
          "nothing was run. Ask for #{ceiling} s or less, or leave `timeout` out for the default " <>
          "of #{default} s. If the work needs longer than #{ceiling} s, split it into steps that " <>
          "each fit (one test file, one directory) and run them one after another."}}
    else
      _ -> :ok
    end
  end

  @doc """
  The longest lease any call can take, in milliseconds: the largest bound of any tool plus the margin.
  """
  @spec max_lease_ms() :: pos_integer()
  def max_lease_ms do
    {_default, ceiling} = Harness.Action.Run.timeout_bounds()

    budgets = [
      Harness.Mission.WorkspaceOps.test_budget(),
      Harness.Edit.Facade.budget(),
      @diagnostics_budget
    ]

    seconds =
      [ceiling + @argument_grace_s, @fallback_default_s | Map.values(@kind_default_s)] ++
        Enum.map(budgets, fn {run_s, grace_s} -> run_s + grace_s end)

    Enum.max(seconds) * 1000 + margin_ms()
  end

  @doc """
  The lease, in milliseconds, for claiming `row` (an invocation): derived from its target and the
  arguments it was requested with. `nil` when its target no longer resolves (the claim makes such
  a row stale, so its lease is moot).
  """
  @spec for_row(struct()) :: pos_integer() | nil
  def for_row(row) do
    case Target.resolve(row.target) do
      {:ok, %{action: %{name: name}, effect: %{kind: kind}}} -> lease_ms(name, row.args, kind)
      {:error, _message} -> nil
    end
  end

  # --- the claim ---------------------------------------------------------------------------

  # The vendor's `:execute` claims without a claim option (`Executor.execute/3`), and its
  # verifier requires the `:execute` trigger to run `:execute`, so the host cannot claim for it
  # with `lease_for:`. The claim's own change writes `lease_expires_at` from the `lease_for`
  # argument as soon as it runs, and a resource-level change runs after it: the host's change
  # therefore replaces the lease the claim just took, in a `before_action` (after every change), only
  # when the claim is taking one (a row made stale or left `outcome_unknown` carries none).
  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      lease = for_row(changeset.data)

      if lease && taking_lease?(changeset) do
        expires_at = DateTime.add(DateTime.utc_now(), lease, :millisecond)
        Ash.Changeset.force_change_attribute(changeset, :lease_expires_at, expires_at)
      else
        changeset
      end
    end)
  end

  defp taking_lease?(changeset) do
    Ash.Changeset.changing_attribute?(changeset, :lease_expires_at) and
      not is_nil(Ash.Changeset.get_attribute(changeset, :lease_expires_at))
  end

  # The change sits on the resource for every update action (the `where` picks `:claim`); being
  # atomic-capable keeps the others' atomic upgrade intact.
  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  # --- the bounds --------------------------------------------------------------------------

  defp bound_ms(action, args, kind) do
    cond do
      Map.has_key?(@argument_tools, action) ->
        {default, ceiling} = Harness.Action.Run.timeout_bounds()
        seconds = (requested_s(args) || default) |> min(ceiling) |> max(1)
        (seconds + @argument_grace_s) * 1000

      budget = fixed_budget(action) ->
        {seconds, grace} = budget
        (seconds + grace) * 1000

      true ->
        Map.get(@kind_default_s, kind, @fallback_default_s) * 1000
    end
  end

  defp fixed_budget(action) when action in ["kit_test", "run_tests"],
    do: Harness.Mission.WorkspaceOps.test_budget()

  defp fixed_budget("kit_diagnostics"), do: @diagnostics_budget
  defp fixed_budget("ash_edit"), do: Harness.Edit.Facade.budget()
  defp fixed_budget(_action), do: nil

  # The model's `timeout` as it was requested (JSON: a number, or a numeric string), or nil.
  defp requested_s(args) when is_map(args) do
    case Map.get(args, "timeout", Map.get(args, :timeout)) do
      n when is_integer(n) ->
        n

      n when is_float(n) ->
        ceil(n)

      text when is_binary(text) ->
        case Integer.parse(String.trim(text)) do
          {n, ""} -> n
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp requested_s(_args), do: nil
end
