defmodule Harness.Bench.CallLevel.JournalTest do
  @moduledoc """
  The dump reader: the order calls are replayed in (recorded_at has one-second resolution, so the
  step each call was issued in, from its invocation, decides), and the TSV cell join.
  """

  use ExUnit.Case, async: true

  alias Harness.Bench.CallLevel.Journal
  alias Harness.Bench.Pool

  defp call(tool, args, extra \\ %{}) do
    Map.merge(
      %{
        "t" => "call",
        "run_key" => "bench-x-1",
        "tool" => tool,
        "args" => Jason.encode!(args),
        "result" => ~s({"ok":true}),
        "duration_ms" => 1,
        "ts" => 100.0
      },
      extra
    )
  end

  defp inv(tool, args, step),
    do: %{
      "t" => "inv",
      "run_key" => "bench-x-1",
      "tool" => tool,
      "args" => Jason.encode!(args),
      "step_seq" => step
    }

  test "calls recorded in one second are ordered by the step they were issued in" do
    rows = [call("read", %{"path" => "b"}), call("read", %{"path" => "a"})]
    invs = [inv("read", %{"path" => "a"}, 1), inv("read", %{"path" => "b"}, 3)]

    assert [%{args: a, step: 1}, %{args: b, step: 3}] = Journal.order_calls(rows, invs)
    assert Jason.decode!(a) == %{"path" => "a"}
    assert Jason.decode!(b) == %{"path" => "b"}
  end

  test "identical calls pair first-come with the invocations' steps in order" do
    rows = [
      call("shell", %{"command" => "git status"}),
      call("shell", %{"command" => "git status"})
    ]

    invs = [
      inv("shell", %{"command" => "git status"}, 7),
      inv("shell", %{"command" => "git status"}, 3)
    ]

    assert [3, 7] = rows |> Journal.order_calls(invs) |> Enum.map(& &1.step)
  end

  test "argument key order does not matter to the pairing, the decoded map does" do
    rows = [call("run", %{"verb" => "fs.ls", "params" => %{"path" => "."}})]

    invs = [
      %{
        "t" => "inv",
        "tool" => "run",
        "step_seq" => 4,
        "args" => ~s({"params": {"path": "."}, "verb": "fs.ls"})
      }
    ]

    assert [%{step: 4}] = Journal.order_calls(rows, invs)
  end

  test "the cast's trimming of string arguments does not break the pairing" do
    # tool_calls.args is post-cast (trimmed); invocations.args is what the model sent
    rows = [call("apply_edit", %{"path" => "a", "new_text" => "defp x do\n  1\nend"})]
    invs = [inv("apply_edit", %{"path" => "a", "new_text" => "  defp x do\n  1\nend\n"}, 9)]

    assert [%{step: 9}] = Journal.order_calls(rows, invs)
  end

  test "a call with no invocation partner keeps its step nil and the run keeps the recorded order" do
    rows = [
      call("read", %{"path" => "z"}),
      call("read", %{"path" => "a"}),
      call("edit", %{"path" => "q"})
    ]

    invs = [inv("read", %{"path" => "a"}, 1), inv("read", %{"path" => "z"}, 5)]

    ordered = Journal.order_calls(rows, invs)
    assert Enum.map(ordered, & &1.step) == [5, 1, nil]
    assert Enum.map(ordered, & &1.tool) == ["read", "read", "edit"]
  end

  test "build groups calls, model calls and invocations by run" do
    runs =
      Journal.build([
        %{
          "t" => "run",
          "run_key" => "bench-x-1",
          "agent_key" => "coder-bench-wall",
          "status" => "completed"
        },
        %{
          "t" => "run",
          "run_key" => "bench-y-2",
          "agent_key" => "coder-bench-wall",
          "status" => "failed"
        },
        call("read", %{"path" => "a"}),
        %{
          "t" => "model",
          "run_key" => "bench-x-1",
          "step" => "2",
          "status" => "completed",
          "started_at" => 20.0,
          "duration_us" => 1_000_000,
          "stalled" => false,
          "attempt" => 1
        },
        %{
          "t" => "model",
          "run_key" => "bench-x-1",
          "step" => "1",
          "status" => "streaming",
          "started_at" => 10.0,
          "duration_us" => nil,
          "stalled" => false,
          "attempt" => 1
        }
      ])

    assert %{"bench-x-1" => x, "bench-y-2" => y} = runs
    assert length(x.calls) == 1 and y.calls == []
    assert Enum.map(x.model, & &1.started_at) == [10.0, 20.0]
  end

  test "attach_cells joins a TSV cell to its run by the run= key in check_detail" do
    tsv =
      "date\tarm\tmodel\thost\trep\tticket\tstatus\tresolved\twall_ms\tsteps\ttool_calls\ttokens\tsuite\tcheck_detail\tmission_verdict\trepairs\n" <>
        "2026-12-12\tharness\tm\t201\tdraw-1\tf6\tcompleted\ttrue\t342667\t54\t85\t2862584\tpass\tCHECK ok | run=bench-x-1 contamination=CLEAN\tna\tna\n"

    runs = %{
      "bench-x-1" => %{run_key: "bench-x-1", resolved: nil, wall_ms: nil},
      "bench-y-2" => %{run_key: "bench-y-2", resolved: nil, wall_ms: nil}
    }

    assert %{
             "bench-x-1" => %{resolved: true, wall_ms: 342_667},
             "bench-y-2" => %{resolved: nil, wall_ms: nil}
           } =
             Journal.attach_cells(runs, Pool.parse(tsv))
  end
end
