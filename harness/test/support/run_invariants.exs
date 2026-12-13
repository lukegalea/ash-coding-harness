# Run-liveness and journal invariants, asserted after every full-run test (docs/design/
# run-invariants.md). Loaded by test_helper.exs.
#
# A full-run test drives a run with a scripted model and real commits; it asserts what ITS scenario
# is about. These are the properties EVERY run must hold whatever the scenario, read from the
# database the way the production census scripts read it (scripts/wake-census.sh). A defect of the
# parked-run kind (docs/design/parked-runs.md: all invocations final, nothing enqueued to wake the run) is a state
# the scenario's own asserts do not look at, because the scenario ended at its own conclusion.
defmodule Harness.RunInvariants do
  @moduledoc """
  What must be true of a run's rows at rest, for any run any test drove.

  `track/1` (from a test's `start!`) registers an `on_exit` that calls `assert!/1` after the
  test body, before the test's own cleanup (ExUnit runs `on_exit` callbacks last-in first-out, so
  call it in the test process, after `setup` registered its cleanup). `violations/1` returns
  `[{code, message}]` and is what the helper's own test exercises.

  The checks, by code:

    * `:parked` - the run is `queued`, or `waiting` with every invocation final (`needs_step`:
      the vendor's own derived calculation, `Stepper.due/3`), and no `:step` job for it is
      `available`, `scheduled`, `retryable` or `executing`. Only the minutely sweep would wake it,
      and the sweep is the backstop that hid every lost wake-up for ten days. Oban's manual test
      mode never runs a job, so a job left `available` from before the invocations finished still
      counts here: a test that wants the stricter reading consumes the job (as a worker would)
      before calling this, see `wake_after_commit_test.exs`.
    * `:lease` - a `running` run has a lease (without one nothing recovers it); a run that is not
      `running` holds none (`queued`, `waiting`, `completed`, `failed`).
    * `:lease_epoch` - a step was recorded, so the run was claimed at least once per model call
      (`lease_epoch >= step_count`, and `>= 1` when any step exists).
    * `:step_seq` - `runs.step_seq` is the number of `agent_steps` rows, and their `seq` is
      exactly `1..step_seq`: nothing lost, doubled or left a gap.
    * `:step_count`, `:tool_call_count` - the run's counters equal what its journal holds: assistant
      steps, and tool calls requested by assistant steps (checked once the run is not `running`).
    * `:turn` - every tool call of an assistant step has at most one invocation, at that step's
      `step_seq`, with the key `run:<run>:<step_seq>:<call id>`; and once the run has taken a later
      assistant step, one tool-result step per call of the turn sits between them.
    * `:terminal_open` - a `completed` run has no open invocation.

  And one that only a real engine can satisfy (`violations/2`, `wake_gap: true`, docs/design/parked-runs.md; asserted by `Harness.EngineCase`, never by the manual-mode gate tests):

    * `:wake_gap` - the strict, timestamp form of the parked-run rule: every closed tool turn (all its
      invocations final; an invocation has no timestamp, so the clock is its `:execute` job's) is followed by
      a model call that began within `max_ms` (default 3 000) of the last job's completion with no step job
      inserted by the `:step` sweep in between (the census's definition of a lost wake-up,
      `scripts/wake-census.sh`), or, while the run still waits, by a step job inserted after the turn's last
      call STARTED that is waiting. A job from before the turn (the one `record_step` leaves waiting) does
      not count: in Oban's manual test mode one is always there (a waiting job from before the
      turn), which is why `:parked` is the gate's check and this is the engine's. It is what turns the
      sweep's 0-60 s pause (the backstop that hid every lost wake-up for ten days) into a failure,
      and what names a run the sweep healed (`:parked` only sees one nothing healed).
  """

  import Ecto.Query, only: [from: 2]

  require Ash.Query

  alias AshAgent.Run.Stepper
  alias Harness.Execution.{Identity, Invocation, Run, Step}
  alias Harness.Repo

  @owner Identity.owner_actor()
  @step_worker Harness.Execution.Run.AshOban.Worker.Step
  @pending_states ["available", "scheduled", "retryable", "executing"]
  @final [:succeeded, :failed, :rejected, :stale, :cancelled]

  @doc """
  Registers an `on_exit` assertion for `run` (a struct with an `id`, or an id) and returns it.
  Call from the test process (a `start!` helper), so it runs before the test's cleanup.
  """
  def track(%{id: run_id} = run, opts \\ []) do
    ExUnit.Callbacks.on_exit({__MODULE__, run_id}, fn -> assert!(run_id, opts) end)
    run
  end

  @doc "Raises `ExUnit.AssertionError` naming every violated invariant of the run (`opts`: see `violations/2`)."
  def assert!(run, opts \\ [])
  def assert!(%{id: run_id}, opts), do: assert!(run_id, opts)

  def assert!(run_id, opts) when is_binary(run_id) do
    case violations(run_id, opts) do
      [] ->
        :ok

      violations ->
        listed =
          Enum.map_join(violations, "\n", fn {code, message} -> "  #{code}: #{message}" end)

        ExUnit.Assertions.flunk(
          "run #{run_id} breaks #{length(violations)} invariant(s):\n#{listed}"
        )
    end
  end

  @doc """
  The violated invariants of a run, `[{code, message}]`; `[]` when it holds them all.

  `opts`: `wake_gap: true | [max_ms: n]` adds the strict `:wake_gap` check (a real engine's rows only) and
  needs `model_calls: [DateTime.t()]`, when the run's model calls began (the scripted model logs them).
  """
  def violations(run, opts \\ [])
  def violations(%{id: run_id}, opts), do: violations(run_id, opts)

  def violations(run_id, opts) when is_binary(run_id) do
    run = Ash.get!(Run, run_id, actor: @owner)

    steps =
      Step
      |> Ash.Query.filter(run_id == ^run_id)
      |> Ash.Query.sort(seq: :asc)
      |> Ash.read!(actor: @owner)

    invocations = Invocation |> Ash.Query.filter(run_id == ^run_id) |> Ash.read!(actor: @owner)
    {:ok, due} = Stepper.due(Run, run_id, actor: @owner)

    open = Enum.filter(invocations, &(&1.status in AshAgent.Invocation.open_statuses()))

    Enum.concat([
      parked(run, due, invocations, open),
      lease(run),
      lease_epoch(run),
      journal(run, steps),
      turns(run, steps, invocations),
      terminal_open(run, open),
      wake_gap(run, steps, invocations, opts, opts[:wake_gap])
    ])
  end

  # -- liveness -------------------------------------------------------------------------------

  defp parked(run, due, invocations, open) do
    if run.status in [:queued, :waiting] and due != nil and pending_step_jobs(run.id) == 0 do
      [
        parked:
          "the run is #{run.status}#{blocked(run)} with a step to take (needs_step) and no :step job " <>
            "available, scheduled, retryable or executing: only the minutely sweep would wake it. " <>
            "Invocations: #{inspect(Enum.frequencies_by(invocations, & &1.status))}, #{length(open)} open"
      ]
    else
      []
    end
  end

  defp blocked(%{blocked_on: nil}), do: ""
  defp blocked(%{blocked_on: on}), do: " on #{on}"

  defp pending_step_jobs(run_id) do
    worker = Oban.Worker.to_string(@step_worker)

    Repo.aggregate(
      from(j in Oban.Job,
        where:
          j.worker == ^worker and j.state in ^@pending_states and
            fragment("?->'primary_key'->>'id' = ?", j.args, ^run_id)
      ),
      :count
    )
  end

  # -- the wake-up, strictly ------------------------------------------------------------------

  @scheduler_step Harness.Execution.Run.AshOban.Scheduler.Step
  @execute_worker Harness.Execution.Invocation.AshOban.Worker.Execute
  @default_gap_ms 3_000

  defp wake_gap(_run, _steps, _invocations, _opts, flag) when flag in [nil, false], do: []

  defp wake_gap(run, steps, invocations, opts, flag) do
    max_ms =
      if is_list(flag), do: Keyword.get(flag, :max_ms, @default_gap_ms), else: @default_gap_ms

    model_calls =
      case Keyword.fetch(opts, :model_calls) do
        {:ok, times} ->
          Enum.sort(times, DateTime)

        :error ->
          raise ArgumentError,
                "wake_gap: true needs the run's model-call times (`model_calls: [DateTime]`)"
      end

    jobs = step_jobs(run.id)
    sweeps = sweep_windows()
    executions = execute_jobs(Enum.map(invocations, & &1.id))

    for %{seq: seq, tool_calls: calls} <- Enum.filter(steps, &(&1.role == :assistant)),
        calls not in [nil, []],
        turn = Enum.filter(invocations, &(&1.step_seq == seq)),
        turn != [] and length(turn) == length(calls) and Enum.all?(turn, &(&1.status in @final)),
        timing = turn_timing(turn, executions),
        problem = wake_problem(run, seq, timing, jobs, sweeps, model_calls, max_ms),
        do: {:wake_gap, problem}
  end

  # An invocation carries no timestamp of its own; the `:execute` job that ran it does. `started`: when the
  # turn's first call began executing (the next model call cannot precede it); `last_started`: when the last
  # one did (every wake-up of the turn is inserted after it); `closed`: when the last job completed (after the
  # last commit). nil when a call of the turn has no finished execute job (refused as it was made).
  defp turn_timing(turn, executions) do
    jobs = for inv <- turn, job = executions[inv.id], job.completed_at != nil, do: job

    if length(jobs) == length(turn) do
      %{
        started: jobs |> Enum.map(& &1.attempted_at) |> Enum.min(DateTime),
        last_started: jobs |> Enum.map(& &1.attempted_at) |> Enum.max(DateTime),
        closed: jobs |> Enum.map(& &1.completed_at) |> Enum.max(DateTime)
      }
    end
  end

  defp execute_jobs([]), do: %{}

  defp execute_jobs(invocation_ids) do
    worker = Oban.Worker.to_string(@execute_worker)

    from(j in Oban.Job,
      where:
        j.worker == ^worker and
          fragment("(?->'primary_key'->>'id') = ANY(?)", j.args, ^invocation_ids),
      select:
        {fragment("?->'primary_key'->>'id'", j.args),
         %{attempted_at: j.attempted_at, completed_at: j.completed_at}}
    )
    |> Repo.all()
    |> Map.new()
  end

  # `timing.closed` is when the turn's last call finished; the run's next model call is the first one from the
  # turn's first execution on. The 3 s default is generous for the engine (a wake-up is milliseconds) and far
  # below the sweep's 0-60 s.
  defp wake_problem(run, seq, timing, jobs, sweeps, model_calls, max_ms) do
    %{started: started, last_started: last_started, closed: closed} = timing
    next = Enum.find(model_calls, &(DateTime.compare(&1, started) != :lt))

    swept =
      Enum.find(jobs, fn job ->
        DateTime.compare(job.inserted_at, started) != :lt and
          (next == nil or DateTime.compare(job.inserted_at, next) != :gt) and swept?(job, sweeps)
      end)

    cond do
      swept != nil ->
        "the tool turn of step #{seq} closed at #{closed}; the run's next step job was inserted by the :step " <>
          "sweep at #{swept.inserted_at}#{taken(next, closed)}: the wake-up of the turn was lost and the backstop " <>
          "healed it"

      next != nil and DateTime.diff(next, closed, :millisecond) > max_ms ->
        "the tool turn of step #{seq} closed at #{closed}; the next model call began " <>
          "#{DateTime.diff(next, closed, :millisecond)} ms later (limit #{max_ms} ms)"

      next == nil and run.status in [:queued, :waiting] and
          not Enum.any?(
            jobs,
            &(&1.state in @pending_states and not older?(&1.inserted_at, last_started))
          ) ->
        older =
          jobs
          |> Enum.filter(&(&1.state in @pending_states))
          |> Enum.map(&to_string(&1.inserted_at))

        "the tool turn of step #{seq} closed at #{closed}, no model call has begun since, and " <>
          if(older == [],
            do: "no step job is waiting",
            else:
              "the only waiting step job(s) were inserted before its last call started (#{Enum.join(older, ", ")})"
          )

      true ->
        nil
    end
  end

  defp taken(nil, _closed), do: ""

  defp taken(next, closed),
    do:
      " (the model call then began #{DateTime.diff(next, closed, :millisecond)} ms after the turn closed)"

  defp older?(inserted_at, closed), do: DateTime.compare(to_utc(inserted_at), closed) == :lt

  defp swept?(job, sweeps) do
    Enum.any?(sweeps, fn {from, to} ->
      DateTime.compare(job.inserted_at, from) != :lt and
        DateTime.compare(job.inserted_at, to) != :gt
    end)
  end

  defp step_jobs(run_id) do
    worker = Oban.Worker.to_string(@step_worker)

    from(j in Oban.Job,
      where:
        j.worker == ^worker and j.state != "cancelled" and
          fragment("?->'primary_key'->>'id' = ?", j.args, ^run_id),
      select: %{
        state: j.state,
        inserted_at: j.inserted_at,
        attempted_at: j.attempted_at,
        completed_at: j.completed_at
      }
    )
    |> Repo.all()
  end

  # [{from, to}]: each execution of the :step scheduler job, plus the 20 ms the census allows for the
  # insert that lands as it completes (scripts/wake-census.sh).
  defp sweep_windows do
    worker = Oban.Worker.to_string(@scheduler_step)

    from(j in Oban.Job,
      where: j.worker == ^worker and not is_nil(j.attempted_at),
      select: {j.attempted_at, j.completed_at}
    )
    |> Repo.all()
    |> Enum.map(fn {from, to} ->
      {from, DateTime.add(to || DateTime.utc_now(), 20, :millisecond)}
    end)
  end

  # Ash's timestamps are DateTimes; Oban's are too (utc_datetime_usec); normalise anyway.
  defp to_utc(%DateTime{} = at), do: at
  defp to_utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")

  # -- the lease ------------------------------------------------------------------------------

  defp lease(%{status: :running, lease_expires_at: nil}),
    do: [lease: "the run is running with no lease: nothing would ever recover it"]

  defp lease(%{status: status, lease_expires_at: at})
       when status in [:queued, :waiting, :completed, :failed] and at != nil,
       do: [lease: "the run is #{status} but still holds a lease expiring #{at}"]

  defp lease(_run), do: []

  defp lease_epoch(run) do
    cond do
      run.step_seq > 0 and run.lease_epoch < 1 ->
        [
          lease_epoch:
            "#{run.step_seq} steps are journaled but the run was never claimed (lease_epoch 0)"
        ]

      run.lease_epoch < run.step_count ->
        [
          lease_epoch:
            "the run recorded #{run.step_count} model call(s) with only #{run.lease_epoch} claim(s): " <>
              "a step was recorded without a claim"
        ]

      true ->
        []
    end
  end

  # -- the journal ----------------------------------------------------------------------------

  defp journal(run, steps) do
    seqs = Enum.map(steps, & &1.seq)

    seq_problem =
      if seqs == Enum.to_list(1..run.step_seq//1) do
        []
      else
        [
          step_seq:
            "runs.step_seq is #{run.step_seq} but agent_steps holds seq #{inspect(seqs)} " <>
              "(expected exactly 1..#{run.step_seq})"
        ]
      end

    counts =
      if run.status == :running do
        []
      else
        assistant = Enum.filter(steps, &(&1.role == :assistant))
        requested = assistant |> Enum.map(&length(&1.tool_calls || [])) |> Enum.sum()

        List.flatten([
          if(run.step_count != length(assistant),
            do: [
              step_count:
                "runs.step_count is #{run.step_count} but the journal holds #{length(assistant)} assistant step(s)"
            ],
            else: []
          ),
          if(run.tool_call_count != requested,
            do: [
              tool_call_count:
                "runs.tool_call_count is #{run.tool_call_count} but assistant steps request #{requested} call(s)"
            ],
            else: []
          )
        ])
      end

    seq_problem ++ counts
  end

  defp turns(run, steps, invocations) do
    by_call = Enum.group_by(invocations, & &1.tool_call_id)
    assistants = Enum.filter(steps, &(&1.role == :assistant))

    known =
      for %{seq: seq, tool_calls: calls} <- assistants, call <- calls || [], do: {seq, call["id"]}

    strays =
      for inv <- invocations, {inv.step_seq, inv.tool_call_id} not in known do
        {:turn,
         "invocation #{inv.invocation_key} (#{inv.status}) answers no tool call of assistant step #{inv.step_seq}"}
      end

    per_turn =
      for %{seq: seq, tool_calls: calls} <- assistants, calls not in [nil, []] do
        ids = Enum.map(calls, & &1["id"])

        keys =
          for id <- ids,
              inv <- Map.get(by_call, id, []),
              inv.invocation_key != "run:#{run.id}:#{seq}:#{id}" do
            {:turn, "invocation #{inv.invocation_key} should be keyed run:#{run.id}:#{seq}:#{id}"}
          end

        doubled =
          for id <- ids, length(Map.get(by_call, id, [])) > 1 do
            {:turn, "tool call #{id} of step #{seq} has #{length(by_call[id])} invocations"}
          end

        next = Enum.find(assistants, &(&1.seq > seq))

        answered =
          if next && run.status != :running do
            results =
              Enum.count(steps, &(&1.role == :tool and &1.seq > seq and &1.seq < next.seq))

            if results == length(ids),
              do: [],
              else: [
                {:turn,
                 "assistant step #{seq} made #{length(ids)} tool call(s) but #{results} tool result(s) " <>
                   "sit before the next model turn (step #{next.seq})"}
              ]
          else
            []
          end

        keys ++ doubled ++ answered
      end

    strays ++ List.flatten(per_turn)
  end

  defp terminal_open(%{status: :completed}, [_ | _] = open),
    do: [
      terminal_open:
        "the run is completed with #{length(open)} open invocation(s): #{Enum.map_join(open, ", ", & &1.invocation_key)}"
    ]

  defp terminal_open(_run, _open), do: []
end
