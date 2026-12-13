defmodule Harness.Engine.RunawayLengthTest do
  @moduledoc """
  Engine layer, the runaway reply, through the production model path on the real engine.

  A reply that stopped at the output cap (`finish_reason: :length`) is not an answer. The step lease no longer
  re-asks it (the lease is 30 minutes on the local model, 300 s on a cloud one), so `Harness.AI.GuardedReqLLM`
  re-asks within the step: the attempt is journaled `failed` (`truncated`), the same call is made again, and the
  step records ONE answer under ONE claim. The last attempt's truncated reply goes to the stepper as it always
  did. The script sits behind the guarded transport (`guarded!/1`), so the model-call rows are the production
  rows; no lease expiry and no sweep is involved.
  """
  use Harness.EngineCase, async: false

  @moduletag :engine

  test "a runaway reply is asked again inside the step: one claim, one journaled answer, two model-call rows" do
    guarded!(stall_ms: 120_000)
    fx = fixture!()
    run = start_run!(fx, [{:length, "SYNTHETIC: rambling"}, {:text, "SYNTHETIC: the answer"}])

    run = await_terminal!(run)
    assert run.status == :completed

    assert run.lease_epoch == 1,
           "the step was claimed #{run.lease_epoch} times; the re-ask belongs inside one claim"

    assert run.step_count == 1
    assert inspect(run.output) =~ "SYNTHETIC: the answer"
    refute inspect(run.output) =~ "rambling"

    assert [{1, "failed", false, error}, {2, "completed", false, nil}] = model_call_rows(run)
    assert error =~ "truncated"
    assert [%{reply: :length}, %{reply: :text}] = ScriptedModel.calls(run.id)
    assert_invariants!(run)
  end

  test "three runaway replies: the attempts are bounded and the last one is kept as it is" do
    guarded!(stall_ms: 120_000)
    fx = fixture!()

    run =
      start_run!(fx, [
        {:length, "SYNTHETIC: a"},
        {:length, "SYNTHETIC: b"},
        {:length, "SYNTHETIC: the cut answer"}
      ])

    run = await_terminal!(run)
    assert run.status == :completed and run.lease_epoch == 1 and run.step_count == 1
    assert inspect(run.output) =~ "SYNTHETIC: the cut answer"

    assert [{1, "failed", false, _}, {2, "failed", false, _}, {3, "completed", false, nil}] =
             model_call_rows(run)

    assert length(ScriptedModel.calls(run.id)) == 3
    assert_invariants!(run)
  end

  test "without a stall limit a runaway reply is not asked again" do
    guarded!([])
    fx = fixture!()
    run = start_run!(fx, [{:length, "SYNTHETIC: cut"}, {:text, "SYNTHETIC: never asked"}])

    run = await_terminal!(run)
    assert run.status == :completed and run.lease_epoch == 1
    assert inspect(run.output) =~ "SYNTHETIC: cut"
    assert [%{reply: :length}] = ScriptedModel.calls(run.id)
    assert [{1, "completed", false, nil}] = model_call_rows(run)
    assert_invariants!(run)
  end

  # [{attempt, status, stalled, error}] of the run's model calls, in attempt order.
  defp model_call_rows(run) do
    %{rows: rows} =
      Harness.Repo.query!(
        "SELECT attempt, status, stalled, error FROM model_calls WHERE caller LIKE $1 ORDER BY attempt",
        ["run:#{run.id}:%"]
      )

    for [attempt, status, stalled, error] <- rows, do: {attempt, status, stalled, error}
  end
end
