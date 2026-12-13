defmodule Harness.Lint.ToolCeilingTest do
  @moduledoc """
  The margin under `Oban.Lifeline` (docs/design/test-suite/chaos.md).

  Lifeline puts a job back to `available` once it has been `executing` for `rescue_after`, judging by
  time alone: it does not ask whether the job's process is alive. A job rescued while its tool call is
  still running starts the tool a second time (the vendor's claim takes over a row whose lease has
  expired, and the first call's completion is then refused: `superseded`). So the setting is safe only
  while no legitimate job runs as long as `rescue_after`, and "legitimate" is whatever the harness's own
  timeouts allow.

  This test derives that ceiling from the tools, not from a constant written next to the setting: it puts
  a fake `timeout` first on `PATH`, calls each tool that can start a long process with a timeout of
  1e9 s (so the tool's own clamp decides), and reads the `-k <grace> <seconds>` the tool actually passed.
  The step lease (the other long job, `Worker.Step`) comes from `Harness.Model.Stall` for the local
  model and for every cloud registry entry. `rescue_after` of the production configuration must exceed
  both with a factor of 1.5, after `@overhead_s` for what runs outside the timeout (the path ledger's
  120 s wait, the claim and the commit).

  Synchronous: it swaps `PATH` for the length of a test.
  """
  use ExUnit.Case, async: false

  @moduletag :lint

  alias AshAgentTools.Kit
  alias Harness.Action.Run
  alias Harness.Mission.WorkspaceOps
  alias Harness.Model.Stall

  @root Path.expand("../..", __DIR__)
  @huge 1_000_000_000
  @factor 1.5
  # The path ledger's wait (120 s) plus claim, artifact write and journal commit.
  @overhead_s 300

  setup do
    dir = Harness.TestTmp.setup_dir("tool-ceiling")
    bin = Path.join(dir, "bin")
    log = Path.join(dir, "timeout.log")
    File.mkdir_p!(bin)
    File.mkdir_p!(Path.join(dir, "ws/harness"))
    File.write!(Path.join(bin, "timeout"), "#!/bin/sh\necho \"$2 $3\" >> #{log}\nexit 0\n")
    File.chmod!(Path.join(bin, "timeout"), 0o755)

    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)

    %{ws: Path.join(dir, "ws"), log: log}
  end

  # {grace_s, seconds} of every `timeout` the call started.
  defp timeouts(log, fun) do
    File.rm(log)
    fun.()

    case File.read(log) do
      {:ok, text} ->
        for line <- String.split(text, "\n", trim: true) do
          [grace, secs] = String.split(line, " ")
          {String.to_integer(grace), String.to_integer(secs)}
        end

      {:error, :enoent} ->
        []
    end
  end

  defp rescue_after_s do
    config = Config.Reader.read!(Path.join(@root, "config/config.exs"), env: :prod, target: :host)

    plugins =
      config |> Keyword.fetch!(:harness) |> Keyword.fetch!(:oban) |> Keyword.fetch!(:plugins)

    {Oban.Lifeline, opts} = List.keyfind(plugins, Oban.Lifeline, 0)
    div(Oban.Period.to_milliseconds(Keyword.fetch!(opts, :rescue_after)), 1000)
  end

  test "the tools' own timeouts put the longest tool call at 1810 s, and Lifeline's window is above it with margin",
       %{ws: ws, log: log} do
    calls = %{
      "shell tool" => fn -> Kit.Shell.run(ws, "ls", timeout: @huge) end,
      "run tool" => fn -> Run.run(ws, %{"verb" => "git.status", "timeout" => @huge}) end,
      "test tool" => fn -> WorkspaceOps.run_tests(ws, []) end
    }

    ceilings =
      for {name, fun} <- calls, into: %{} do
        started = timeouts(log, fun)

        assert length(started) == 1,
               "#{name} did not start exactly one `timeout`: #{inspect(started)}"

        [{grace, secs}] = started
        {name, secs + grace}
      end

    longest_tool_s = ceilings |> Map.values() |> Enum.max()
    window_s = rescue_after_s()

    assert longest_tool_s == 1810,
           "the longest tool call the harness allows changed (#{inspect(ceilings)}): re-derive Lifeline's " <>
             "rescue_after (config/config.exs, docs/design/test-suite/chaos.md) and update this number"

    assert window_s >= @factor * (longest_tool_s + @overhead_s),
           "Lifeline's rescue_after (#{window_s} s) is not #{@factor}x the longest tool job " <>
             "(#{longest_tool_s} s + #{@overhead_s} s outside the timeout): a live tool call would be rescued and run twice"
  end

  test "Lifeline's window is above the longest step lease with margin (the other long job)" do
    entries = @root |> Path.join("config/models.exs") |> Code.eval_file() |> elem(0)

    leases =
      [Stall.step_lease_ms(Stall.policy(nil, true, entries, %{}), true, %{})] ++
        for {_name, %{stall_limit_ms: ms}} <- entries do
          selection = %{stall_limit_ms: ms}
          Stall.step_lease_ms(Stall.policy(selection, false, entries, %{}), false, %{})
        end

    longest_lease_s = div(Enum.max(leases), 1000)

    assert rescue_after_s() >= @factor * longest_lease_s,
           "a step may run for its whole lease (#{longest_lease_s} s); Lifeline's rescue_after " <>
             "(#{rescue_after_s()} s) is not #{@factor}x it"
  end
end
