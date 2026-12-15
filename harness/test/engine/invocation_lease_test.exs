defmodule Harness.Engine.InvocationLeaseTest do
  @moduledoc """
  Engine layer, the invocation lease, on the real engine (docs/design/test-suite/chaos.md, "The invocation lease").

  A tool call holds its invocation under a lease the vendor's `claim` takes and nothing renews. The `:reconcile`
  sweep reads an `executing` row whose lease has passed as a dead worker's: a tool that is not repeatable (`test`,
  `shell`, `run`: open-world and not idempotent) becomes `outcome_unknown` and waits for a person, while its
  process is still working and its own result will be refused by the fence. The vendor's lease is 300 s; the
  tools run for up to 1810 s. `Harness.Execution.InvocationLease` derives the lease from the call itself.

  The tool is the real `test` tool with a stand-in `mix` (first on `PATH`) that starts, writes a marker and waits
  for a gate file the test creates: the test, not a clock, decides when the call ends. The lease is the only
  thing measured in time, on the database's clock, and it is moved the way chaos does (the row's
  `lease_expires_at` is rewritten), so no test waits minutes.

    * the lease the claim took covers the call's own bound (960 s: over three times the vendor's 300 s), and a
      call that has run for 10 minutes (the lease moved 600 s into the past) is not touched by the `:reconcile`
      sweep: still `executing`, claimed once, the tool started once, its result is the one recorded;
    * **control**: the same call with the lease expired (what the vendor's 300 s lease is at minute five) IS
      declared `outcome_unknown` by the sweep while the tool is still running. This is the defect the derivation
      removes; without this test the first one has no teeth.
  """
  use Harness.EngineCase, async: false

  @moduletag :engine

  alias Harness.Execution.Invocation
  alias Harness.Repo

  @call {:tools, [{"call_1", "test", %{"input" => %{}}}]}

  setup do
    dir = Harness.TestTmp.setup_dir("engine-lease")
    bin = Path.join(dir, "bin")
    marker = Path.join(dir, "marker")
    gate = Path.join(dir, "gate")
    File.mkdir_p!(bin)

    File.write!(Path.join(bin, "mix"), """
    #!/bin/sh
    echo started >> #{marker}
    while [ ! -f #{gate} ]; do sleep 0.05; done
    echo "1 test, 0 failures"
    """)

    File.chmod!(Path.join(bin, "mix"), 0o755)

    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)

    on_exit(fn ->
      # a failed test must not leave its tool waiting
      File.write(gate, "")
      System.put_env("PATH", path)
    end)

    %{marker: marker, gate: gate}
  end

  # A run with one `test` call, waited for until the tool is running under its claim. Returns {run, invocation}.
  defp run_with_live_call(marker) do
    fx = fixture!(%{}, ["Harness.ToolCall.kit_test"])
    File.mkdir_p!(Path.join(fx.root, "harness"))
    run = start_run!(fx, [@call, {:text, "SYNTHETIC: done"}])

    wait_until("the test tool is running", fn -> File.exists?(marker) end, run: run)
    assert [%{status: :executing} = invocation] = invocations(run)
    {run, invocation}
  end

  defp starts(marker), do: marker |> File.read!() |> String.split("\n", trim: true) |> length()

  defp set_lease!(%{id: id}, sql_expr) do
    Repo.query!("UPDATE invocations SET lease_expires_at = #{sql_expr} WHERE id = $1", [
      Ecto.UUID.dump!(id)
    ])
  end

  defp reload_invocation(%{id: id}),
    do: Ash.get!(Invocation, id, actor: Harness.Execution.Identity.owner_actor())

  test "a call that has run for ten minutes holds a lease that covers it: the reconcile sweep leaves it alone",
       %{marker: marker, gate: gate} do
    {run, invocation} = run_with_live_call(marker)

    # The lease is the call's own bound (`test`: 900 s and its 60 s grace) and the margin, not the vendor's 300 s.
    held_s = DateTime.diff(invocation.lease_expires_at, DateTime.utc_now(), :second)

    # Ten minutes into the call, on the database's clock.
    set_lease!(invocation, "lease_expires_at - interval '600 seconds'")
    :ok = sweep(:reconcile, Invocation)

    wait_until("no reconcile job is left pending", fn -> pending_reconciles(run) == [] end,
      run: run
    )

    live = reload_invocation(invocation)

    assert live.status == :executing and live.lease_epoch == invocation.lease_epoch and
             live.attempt_count == 1,
           "the sweep declared a live call whose tool was still running " <>
             "(held a #{held_s} s lease, for a tool that may run 960 s): " <>
             "#{inspect(Map.take(live, [:status, :error_code, :attempt_count, :lease_epoch]))}\n" <>
             report(run.id)

    assert held_s > 900,
           "the claim took a #{held_s} s lease for a call that may run for 960 s " <>
             "(the vendor's default is 300 s: InvocationLease did not reach the claim)"

    # The call ends; its result is the one recorded.
    File.write!(gate, "")
    run = await_terminal!(run)

    assert run.status == :completed
    assert [%{status: :succeeded, attempt_count: 1}] = invocations(run)
    assert starts(marker) == 1
    assert_invariants!(run)
  end

  test "control: the lease expired (the vendor's 300 s at minute five) and the sweep declares the running call outcome_unknown",
       %{marker: marker, gate: gate} do
    {run, invocation} = run_with_live_call(marker)

    set_lease!(invocation, "now() - interval '1 second'")
    :ok = sweep(:reconcile, Invocation)

    wait_until(
      "the reconcile job settled the row",
      fn -> reload_invocation(invocation).status != :executing end,
      run: run
    )

    unknown = reload_invocation(invocation)

    # The tool is still running (the gate is not open), and the row says it may or may not have happened.
    assert starts(marker) == 1 and not File.exists?(gate)
    assert unknown.status == :outcome_unknown
    assert unknown.error_code == "lease_expired"

    # Let the call end so the engine goes idle before the fixture is removed.
    File.write!(gate, "")
    :ok = await_idle(run)
  end

  # The reconcile jobs of the run's invocations that have not finished.
  defp pending_reconciles(run) do
    for job <- jobs_of(run.id),
        String.contains?(job.worker, "Reconcile"),
        job.state in ["available", "scheduled", "retryable", "executing"],
        do: job
  end
end
