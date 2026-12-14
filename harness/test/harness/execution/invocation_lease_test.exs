defmodule Harness.Execution.InvocationLeaseTest do
  @moduledoc """
  The per-call invocation lease (`Harness.Execution.InvocationLease`, docs/design/test-suite/chaos.md):
  what a claim's `lease_for` is derived from, and the refusal of a request above a tool's ceiling.
  Pure: no database. The engine test
  (`Harness.Engine.InvocationLeaseTest`) shows the real claim and the real `:reconcile` sweep.
  """
  use ExUnit.Case, async: false

  alias AshAgent.Invocation.Target
  alias Harness.Execution.{Invocation, InvocationLease}

  @margin_ms 60_000

  setup do
    previous = Application.get_env(:harness, InvocationLease)
    Application.put_env(:harness, InvocationLease, margin_ms: @margin_ms)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:harness, InvocationLease, previous),
        else: Application.delete_env(:harness, InvocationLease)
    end)
  end

  defp lease_s(action, args, kind \\ :execute),
    do: div(InvocationLease.lease_ms(action, args, kind) - @margin_ms, 1000)

  describe "a tool whose duration is its timeout argument" do
    test "the lease is the call's own timeout, the `timeout -k` grace and the margin" do
      assert InvocationLease.lease_ms("kit_shell", %{"timeout" => 30}, :execute) ==
               (30 + 10) * 1000 + @margin_ms

      assert InvocationLease.lease_ms("kit_run", %{"timeout" => 1200}, :execute) ==
               (1200 + 10) * 1000 + @margin_ms
    end

    test "a call that asks for nothing gets the tool's default (600 s), not the vendor's 300 s" do
      assert lease_s("kit_shell", %{}) == 610
      assert lease_s("kit_shell", nil) == 610
      assert lease_s("kit_run", %{"command" => "ls"}) == 610
    end

    test "the model may ask for the tool's whole ceiling: 1800 s is leased as 1810 s" do
      assert lease_s("kit_shell", %{"timeout" => 1800}) == 1810
      assert InvocationLease.check("shell", %{"timeout" => 1800}) == :ok
    end

    test "a request is read as the tool reads it: numeric strings and floats count, nonsense is the default" do
      assert lease_s("kit_shell", %{"timeout" => "90"}) == 100
      assert lease_s("kit_shell", %{"timeout" => 89.5}) == 100
      assert lease_s("kit_shell", %{"timeout" => "soon"}) == 610
      assert lease_s("kit_shell", %{timeout: 20}) == 30
    end

    test "a timeout below the tool's floor is leased as the floor (the tool runs at least 1 s)" do
      assert lease_s("kit_shell", %{"timeout" => 0}) == 11
      assert lease_s("kit_shell", %{"timeout" => -5}) == 11
    end

    test "above the ceiling the lease is the ceiling's, and the request is refused with a teaching error" do
      assert lease_s("kit_shell", %{"timeout" => 5000}) == 1810

      for tool <- ~w(shell run) do
        assert {:error, {:timeout_above_ceiling, message}} =
                 InvocationLease.check(tool, %{"timeout" => 5000})

        assert message =~ "#{tool} tool"
        assert message =~ "at most 1800 s"
        assert message =~ "asked for 5000 s"
        assert message =~ "nothing was run"
        assert message =~ "leave `timeout` out for the default of 600 s"
        assert message =~ "split it into steps"
      end
    end

    test "one second over the ceiling is refused, the ceiling itself is not" do
      assert {:error, {:timeout_above_ceiling, _}} =
               InvocationLease.check("shell", %{"timeout" => 1801})

      assert InvocationLease.check("shell", %{"timeout" => 1800}) == :ok
      assert InvocationLease.check("shell", %{"timeout" => "1801"}) |> elem(0) == :error
    end

    test "no timeout, or one that is not a number, is not refused" do
      assert InvocationLease.check("shell", %{}) == :ok
      assert InvocationLease.check("shell", nil) == :ok
      assert InvocationLease.check("run", %{"timeout" => "soon"}) == :ok
    end

    test "a tool with no timeout argument is never refused for one" do
      assert InvocationLease.check("read_file", %{"timeout" => 999_999}) == :ok
      assert InvocationLease.check("test", %{"timeout" => 999_999}) == :ok
    end
  end

  describe "a tool with a cap of its own" do
    test "test and diagnostics lease their cap and grace whatever the call says" do
      assert lease_s("kit_test", %{}) == 960
      assert lease_s("kit_test", %{"timeout" => 5}) == 960
      assert lease_s("run_tests", %{}) == 960
      assert lease_s("kit_diagnostics", %{}) == 910
      assert lease_s("ash_edit", %{}) == 930
    end
  end

  describe "every other tool" do
    test "the default follows its declared kind" do
      assert lease_s("kit_glob", %{}, :search) == 120
      assert lease_s("kit_read", %{}, :read) == 120
      assert lease_s("kit_edit", %{}, :edit) == 300
      assert lease_s("something_new", %{}, :execute) == 300
      assert lease_s("something_new", %{}, nil) == 300
    end

    test "every tool the harness declares has a lease that covers what it can do" do
      {_default, ceiling} = Harness.Action.Run.timeout_bounds()

      targets =
        for %{type: :action, name: name} <- Ash.Resource.Info.actions(Harness.ToolCall),
            {:ok, %{effect: effect}} <- [Target.resolve("Harness.ToolCall.#{name}")],
            do: {name, effect.kind}

      assert length(targets) > 20

      for {name, kind} <- targets do
        lease = InvocationLease.lease_ms(name, %{}, kind)

        assert lease >= 120_000 + @margin_ms,
               "#{name} would be leased #{lease} ms, under the 120 s the daemon and ledger waits can take"

        assert lease <= (ceiling + 10) * 1000 + @margin_ms
      end
    end

    test "the largest lease is the shell ceiling's, and it moves with the margin" do
      assert InvocationLease.max_lease_ms() == 1810 * 1000 + @margin_ms

      Application.put_env(:harness, InvocationLease, margin_ms: 5_000)
      assert InvocationLease.max_lease_ms() == 1810 * 1000 + 5_000
      assert InvocationLease.lease_ms("kit_shell", %{"timeout" => 30}, :execute) == 45_000
    end
  end

  describe "the lease of a row about to be claimed" do
    defp row(target, args) do
      struct(Invocation, mode: :live, status: :ready, target: target, args: args)
    end

    test "is derived from the row's own target and arguments, not the vendor's 300 000" do
      assert InvocationLease.for_row(row("Harness.ToolCall.kit_shell", %{"timeout" => 1500})) ==
               1510 * 1000 + @margin_ms

      assert InvocationLease.for_row(row("Harness.ToolCall.kit_shell", %{})) ==
               610 * 1000 + @margin_ms

      assert InvocationLease.for_row(row("Harness.ToolCall.kit_test", %{})) ==
               960 * 1000 + @margin_ms

      assert InvocationLease.for_row(row("Harness.ToolCall.kit_glob", %{})) ==
               120 * 1000 + @margin_ms
    end

    test "a request above the ceiling is leased as the ceiling" do
      assert InvocationLease.for_row(row("Harness.ToolCall.kit_shell", %{"timeout" => 99_999})) ==
               1810 * 1000 + @margin_ms
    end

    test "a target that no longer resolves has none: the claim makes the row stale" do
      assert InvocationLease.for_row(row("Harness.ToolCall.no_such_tool", %{})) == nil
    end
  end
end
