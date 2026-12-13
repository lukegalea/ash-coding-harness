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
  """

  import Ecto.Query, only: [from: 2]

  require Ash.Query

  alias AshAgent.Run.Stepper
  alias Harness.Execution.{Identity, Invocation, Run, Step}
  alias Harness.Repo

  @owner Identity.owner_actor()
  @step_worker Harness.Execution.Run.AshOban.Worker.Step
  @pending_states ["available", "scheduled", "retryable", "executing"]

  @doc """
  Registers an `on_exit` assertion for `run` (a struct with an `id`, or an id) and returns it.
  Call from the test process (a `start!` helper), so it runs before the test's cleanup.
  """
  def track(%{id: run_id} = run) do
    ExUnit.Callbacks.on_exit({__MODULE__, run_id}, fn -> assert!(run_id) end)
    run
  end

  @doc "Raises `ExUnit.AssertionError` naming every violated invariant of the run."
  def assert!(%{id: run_id}), do: assert!(run_id)

  def assert!(run_id) when is_binary(run_id) do
    case violations(run_id) do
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

  @doc "The violated invariants of a run, `[{code, message}]`; `[]` when it holds them all."
  def violations(%{id: run_id}), do: violations(run_id)

  def violations(run_id) when is_binary(run_id) do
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
      terminal_open(run, open)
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

# A step's `req_llm:` stand-in that answers from a script: `{:tools, [{id, name, arguments}]}` or
# `{:text, text}`. Synthetic only; nothing reaches a network. One shared copy for new tests (the six
# older full-run tests each carry their own).
defmodule Harness.TestSupport.ScriptedModel do
  use Agent

  def script!(replies) do
    case Process.whereis(__MODULE__) do
      nil -> {:ok, _} = Agent.start(fn -> replies end, name: __MODULE__)
      _pid -> Agent.update(__MODULE__, fn _ -> replies end)
    end

    :ok
  end

  def stream_text(model, messages, _opts) do
    reply =
      Agent.get_and_update(__MODULE__, fn
        [reply | rest] -> {reply, rest}
        [] -> {{:text, "SYNTHETIC: the script ran out"}, []}
      end)

    {chunks, finish} =
      case reply do
        {:tools, calls} ->
          chunks =
            calls
            |> Enum.with_index()
            |> Enum.map(fn {{id, name, arguments}, i} ->
              ReqLLM.StreamChunk.tool_call(name, arguments, %{id: id, index: i})
            end)

          {chunks, :tool_calls}

        {:text, text} ->
          {[ReqLLM.StreamChunk.text(text)], :stop}
      end

    {:ok, handle} =
      ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
        %{usage: %{input_tokens: 40, output_tokens: 8}, finish_reason: finish}
      end)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: chunks,
       metadata_handle: handle,
       cancel: fn -> :ok end,
       model: model,
       context: ReqLLM.Context.new(messages)
     }}
  end
end
