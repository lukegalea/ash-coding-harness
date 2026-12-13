Code.require_file("../support/properties.exs", __DIR__)
Code.require_file("../support/run_machine.exs", __DIR__)

defmodule Harness.Properties.RunMachineTest do
  @moduledoc """
  The stateful half of layer (c) (docs/design/test-suite/properties.md): a model of a run's life next to the real run, driven by generated command sequences.

  **Nightly, not in the gate**: `@moduletag :nightly`, excluded by `test_helper.exs`.
  `mix test --only nightly test/properties/run_machine_test.exs` (or `scripts/properties-nightly.sh`, which runs
  the whole layer deep); 500 sequences, the seed printed first ("[properties] Run machine: seed=N"), a failure
  replays with `--seed N` and shrinks to the shortest command list that diverges.

  The real run is the real resources: `Harness.Execution.Run` through `AshAgent.Run.Stepper` and its Ash actions,
  real `Invocation` rows executed by `AshAgent.Invocation.Executor` against a real workspace, the real
  `Harness.Execution.DeadlineReaper`, Postgres. Only the model is scripted. Oban is in the suite's manual mode (no
  worker consumes a job), so this layer finds state-machine and journal bugs (a step recorded twice, a status that
  disagrees with the invocations, a transition that leaves work behind), not lost wake-ups: those need layer (b)'s
  engine. The commands:

    * `:step` - what the `:step` job does (`Stepper.step/3`): a model call when the run is `queued`, or `waiting` with
      every invocation final; nothing otherwise
    * `{:execute, n}` - run the n-th (modulo) open invocation, so a turn's calls finish in every order
    * `:claim_die` - a worker claims the step and dies: the run is `running` under a lease nobody renews
    * `:expire_lease`, `:recover` - the lease runs out (a clock, by rewriting `lease_expires_at`), the sweep queues it again
    * `:cancel` - a person cancels the run; `:extend` - the token budget is raised
    * `:deadline` - the deadline passes (`deadline_at` rewritten) and the reaper ticks

  After **every** command, the real run must (1) hold every invariant of `Harness.RunInvariants`, (2) have the
  status the model predicts, (3) have exactly the invocations the model predicts, each in the model's status
  (a run that ends without finishing cancels its tool calls that have not started: vendor `CancelInvocations`),
  (4) have recorded as many model calls as the model made, and the scripted model must have been asked exactly
  that many times: no hidden or repeated call.

  The model is written from the vendor's own description of the machine (`AshAgent.Run`, `Calculations.NeedsStep`,
  `Changes.ClaimStep`, `Changes.CancelInvocations`), not from reading what the code does today.
  """

  use ExUnit.Case, async: false
  use ExUnitProperties

  @moduletag :nightly
  @moduletag timeout: 3_600_000

  require Ash.Query

  alias AshAgent.Invocation.Executor
  alias AshAgent.Run.Stepper
  alias Harness.Execution.{DeadlineReaper, Identity, Invocation, Run}
  alias Harness.Repo
  alias Harness.RunInvariants
  alias Harness.TestSupport.RunMachine
  alias Harness.TestSupport.ScriptedModel

  @owner Identity.owner_actor()

  # --- the model of a run ---------------------------------------------------------------------------------

  defmodule Machine do
    @moduledoc false
    # Pure. `script` is the sizes of the model's tool turns still to come; after them it answers with text.
    defstruct status: :queued,
              deadline_passed: false,
              lease: nil,
              calls: 0,
              turn: 0,
              script: [],
              inv: %{}

    @terminal [:completed, :failed, :cancelled]

    def new(script), do: %__MODULE__{script: script}

    def ready(m), do: for({id, :ready} <- m.inv, do: id) |> Enum.sort()

    # `needs_step`: queued, or waiting on tools with no invocation open.
    def due?(m), do: m.status == :queued or (m.status == :waiting and ready(m) == [])

    def step(m) do
      cond do
        not due?(m) -> m
        m.deadline_passed -> fail(m)
        true -> model_call(m)
      end
    end

    def claim(m) do
      cond do
        not due?(m) -> m
        m.deadline_passed -> fail(m)
        true -> %{m | status: :running, lease: :live}
      end
    end

    def execute(m, pick) do
      case ready(m) do
        [] ->
          {m, nil}

        ids ->
          id = Enum.at(ids, rem(pick, length(ids)))
          {%{m | inv: Map.put(m.inv, id, :succeeded)}, id}
      end
    end

    def expire_lease(%{status: :running} = m), do: %{m | lease: :expired}
    def expire_lease(m), do: m

    def recover(%{status: :running, lease: :expired} = m), do: %{m | status: :queued, lease: nil}
    def recover(m), do: m

    def cancel(%{status: status} = m) when status in [:queued, :running, :waiting],
      do: %{m | status: :cancelled, lease: nil, inv: cancel_open(m.inv)}

    def cancel(m), do: m

    # The deadline passes and the reaper ticks: it fails a run that is `waiting`.
    def deadline(m) do
      m = %{m | deadline_passed: true}
      if m.status == :waiting, do: fail(m), else: m
    end

    def terminal?(m), do: m.status in @terminal

    defp fail(m), do: %{m | status: :failed, lease: nil, inv: cancel_open(m.inv)}

    defp cancel_open(inv),
      do: Map.new(inv, fn {id, s} -> {id, if(s == :ready, do: :cancelled, else: s)} end)

    defp model_call(%{script: [n | rest]} = m) do
      turn = m.turn + 1
      calls = for i <- 1..n, do: {call_id(turn, i), :ready}

      %{
        m
        | calls: m.calls + 1,
          turn: turn,
          script: rest,
          status: :waiting,
          lease: nil,
          inv: Map.merge(m.inv, Map.new(calls))
      }
    end

    defp model_call(%{script: []} = m),
      do: %{m | calls: m.calls + 1, status: :completed, lease: nil}

    def call_id(turn, i), do: RunMachine.call_id(turn, i)
  end

  # --- fixtures ---------------------------------------------------------------------------------------------

  setup_all do
    RunMachine.fixture!()
  end

  # --- generators ---------------------------------------------------------------------------------------------

  defp command do
    StreamData.frequency([
      {5, StreamData.constant(:step)},
      {7, StreamData.map(StreamData.integer(0..9), &{:execute, &1})},
      {2, StreamData.constant(:claim_die)},
      {2, StreamData.constant(:expire_lease)},
      {2, StreamData.constant(:recover)},
      {1, StreamData.constant(:cancel)},
      {1, StreamData.constant(:deadline)},
      {1, StreamData.constant(:extend)}
    ])
  end

  # --- the real run -----------------------------------------------------------------------------------------------

  defp fresh(run_id), do: Ash.get!(Run, run_id, actor: @owner)

  defp invocation(run_id, call_id) do
    Invocation
    |> Ash.Query.filter(run_id == ^run_id and tool_call_id == ^call_id)
    |> Ash.read_one!(actor: @owner)
  end

  # Do the command to the real run. Failures of a command that was not allowed to succeed (recovering a run whose
  # lease has not expired, cancelling a finished run) are part of the machine: the model says nothing happens.
  defp perform(:step, run_id, _m), do: Stepper.step(Run, run_id, actor: @owner)

  defp perform(:claim_die, run_id, _m) do
    case Stepper.due(Run, run_id, actor: @owner) do
      {:ok, nil} -> :not_due
      {:ok, run} -> Stepper.claim(run, actor: @owner)
    end
  end

  defp perform(:expire_lease, run_id, _m) do
    Ecto.Adapters.SQL.query!(
      Repo,
      "UPDATE runs SET lease_expires_at = now() - interval '1 second' WHERE id = $1 AND status = 'running'",
      [Ecto.UUID.dump!(run_id)]
    )
  end

  defp perform(:recover, run_id, _m),
    do:
      run_id |> fresh() |> Ash.Changeset.for_update(:recover, %{}, actor: @owner) |> Ash.update()

  defp perform(:cancel, run_id, _m),
    do:
      run_id
      |> fresh()
      |> Ash.Changeset.for_update(:request_cancel, %{}, actor: @owner)
      |> Ash.update()

  defp perform(:extend, run_id, _m),
    do:
      run_id
      |> fresh()
      |> Ash.Changeset.for_update(:extend, %{tokens: 1_000}, actor: @owner)
      |> Ash.update()

  defp perform(:deadline, run_id, _m) do
    Ecto.Adapters.SQL.query!(
      Repo,
      "UPDATE runs SET deadline_at = now() - interval '1 minute' WHERE id = $1",
      [
        Ecto.UUID.dump!(run_id)
      ]
    )

    DeadlineReaper.reap()
  end

  defp perform({:execute, pick}, run_id, m) do
    {_after, chosen} = Machine.execute(m, pick)

    if chosen,
      do: Executor.execute(Invocation, invocation(run_id, chosen).id, actor: @owner),
      else: :nothing_open
  end

  defp model_apply(m, :step), do: Machine.step(m)
  defp model_apply(m, :claim_die), do: Machine.claim(m)
  defp model_apply(m, :expire_lease), do: Machine.expire_lease(m)
  defp model_apply(m, :recover), do: Machine.recover(m)
  defp model_apply(m, :cancel), do: Machine.cancel(m)
  defp model_apply(m, :deadline), do: Machine.deadline(m)
  defp model_apply(m, :extend), do: m
  defp model_apply(m, {:execute, pick}), do: elem(Machine.execute(m, pick), 0)

  defp observed(run_id) do
    run = fresh(run_id)

    invocations =
      Invocation |> Ash.Query.filter(run_id == ^run_id) |> Ash.read!(actor: @owner)

    %{
      status: run.status,
      calls: run.step_count,
      inv: Map.new(invocations, &{&1.tool_call_id, &1.status})
    }
  end

  defp check!(run_id, m, history, script) do
    expected = %{status: m.status, calls: m.calls, inv: m.inv}
    actual = observed(run_id)

    problems =
      Enum.concat([
        if(actual.status != expected.status,
          do: ["status #{inspect(actual.status)}, model says #{inspect(expected.status)}"],
          else: []
        ),
        if(actual.calls != expected.calls,
          do: ["#{actual.calls} model call(s) journaled, model says #{expected.calls}"],
          else: []
        ),
        if(actual.inv != expected.inv,
          do: ["invocations #{inspect(actual.inv)}, model says #{inspect(expected.inv)}"],
          else: []
        ),
        if(length(ScriptedModel.calls()) != m.calls,
          do: [
            "the scripted model was asked #{length(ScriptedModel.calls())} time(s), the model made #{m.calls} call(s)"
          ],
          else: []
        ),
        for(
          {code, message} <- RunInvariants.violations(run_id),
          do: "invariant #{code}: #{message}"
        )
      ])

    if problems != [] do
      flunk("""
      the run diverged from its model after #{inspect(List.last(history))}
      commands so far: #{inspect(history)}
      model script (tool turns, then text): #{inspect(script)}
      #{Enum.map_join(problems, "\n", &"  - #{&1}")}
      """)
    end
  end

  # --- the property ---------------------------------------------------------------------------------------------

  property "a run holds its invariants and agrees with its model after every command", ctx do
    {seed, runs} = Harness.Properties.plan("Run machine", 25, 500)

    check all script <- StreamData.list_of(StreamData.integer(1..4), max_length: 3),
              commands <- StreamData.list_of(command(), min_length: 1, max_length: 14),
              initial_seed: seed,
              max_runs: runs do
      replies =
        for({n, turn} <- Enum.with_index(script, 1), do: RunMachine.tool_turn(turn, n)) ++
          [{:text, "SYNTHETIC: done"}]

      ScriptedModel.script!(replies)
      run = RunMachine.start!(ctx)

      try do
        check!(run.id, Machine.new(script), [:start], script)

        Enum.reduce(commands, {Machine.new(script), [:start]}, fn command, {m, history} ->
          history = history ++ [command]
          # what the model expects of this command is decided from the state before it
          _ = perform(command, run.id, m)
          m = model_apply(m, command)
          check!(run.id, m, history, script)
          {m, history}
        end)
      after
        RunMachine.cleanup(run.id)
      end
    end
  end
end
