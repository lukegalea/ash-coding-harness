defmodule Harness.Intent.RecordTest do
  @moduledoc """
  The intent surface: the record's line shape round-trips,
  the digest excludes the volatile fields, the journal projection reads
  the apply_edit rows (routed and fallen back), and the ratio's numbers
  are computed by hand from a fixture journal.
  """

  use ExUnit.Case, async: true

  alias Harness.Intent.{Ratio, Record}

  # -- line shape and the digest ---------------------------------------------

  test "the line round-trips through from_line" do
    record =
      Record.build(%{
        run_id: "0f0e0d0c-0000-0000-0000-000000000001",
        seq: 3,
        decision_point: "apply_edit.route",
        mechanism: "symbol",
        kind: "effect",
        subject: "harness/lib/harness/note.ex",
        outcome: "ok"
      })

    assert %Record{} = parsed = record |> Record.line() |> Record.from_line()
    assert parsed.decision_point == "apply_edit.route"
    assert parsed.mechanism == "symbol"
    assert parsed.kind == :effect
    assert parsed.subject == "harness/lib/harness/note.ex"
    assert parsed.outcome == :ok
    assert parsed.seq == 3
    assert parsed.digest == record.digest
  end

  test "the digest excludes the volatile fields (run_id, seq, outcome)" do
    base = %{
      decision_point: "apply_edit.route",
      mechanism: "text",
      kind: "effect",
      subject: "a.ex"
    }

    a = Record.build(Map.merge(base, %{run_id: "run-a", seq: 1, outcome: "ok"}))
    b = Record.build(Map.merge(base, %{run_id: "run-b", seq: 7, outcome: "error"}))

    assert a.digest == b.digest

    different =
      Record.build(
        Map.merge(base, %{mechanism: "symbol", run_id: "run-a", seq: 1, outcome: "ok"})
      )

    refute different.digest == a.digest
  end

  test "build rejects an unknown decision point and kind" do
    assert_raise ArgumentError, ~r/decision_point/, fn ->
      Record.build(%{run_id: "r", decision_point: "notes.brainstorm"})
    end

    assert_raise ArgumentError, ~r/kind/, fn ->
      Record.build(%{run_id: "r", decision_point: "apply_edit.route", kind: "rumour"})
    end
  end

  # -- the journal projection -------------------------------------------------

  test "a routed apply_edit row projects to apply_edit.route with its mechanism" do
    row = %{
      "run_id" => "run-a",
      "tool" => "apply_edit",
      "args" =>
        Jason.encode!(%{
          "path" => "harness/lib/harness/note.ex",
          "old_text" => "a",
          "new_text" => "b"
        }),
      "result" =>
        Jason.encode!(%{
          "ok" => true,
          "result" => %{"path" => "harness/lib/harness/note.ex", "mechanism" => "text"}
        }),
      "exit_code" => 0
    }

    record = Record.from_tool_call(row)
    assert record.decision_point == "apply_edit.route"
    assert record.mechanism == "text"
    assert record.kind == :effect
    assert record.subject == "harness/lib/harness/note.ex"
    assert record.outcome == :ok
  end

  test "a route rejection projects to the discretion fallback" do
    row = %{
      "run_id" => "run-a",
      "tool" => "apply_edit",
      "args" => Jason.encode!(%{"input" => %{"path" => "a.md", "heading" => "A > B"}}),
      "result" =>
        Jason.encode!(%{"ok" => false, "error" => "apply_edit_route: exactly one selector"}),
      "exit_code" => 1
    }

    record = Record.from_tool_call(row)
    assert record.decision_point == "discretion.fallback"
    assert record.mechanism == nil
    assert record.outcome == :error
    assert record.subject == "a.md"
  end

  test "non-apply_edit rows project to nothing" do
    assert Record.from_tool_call(%{"tool" => "read", "args" => "{}", "result" => "{}"}) == nil
  end

  test "seq counts per run and decision point" do
    row = fn run_id ->
      %{
        "run_id" => run_id,
        "tool" => "apply_edit",
        "args" => "{}",
        "result" => Jason.encode!(%{"ok" => true, "result" => %{"mechanism" => "text"}}),
        "exit_code" => 0
      }
    end

    a1 = Record.from_tool_call(row.("seq-run"))
    a2 = Record.from_tool_call(row.("seq-run"))
    b1 = Record.from_tool_call(row.("seq-run-b"))
    assert a2.seq == a1.seq + 1
    assert b1.seq == 1
  end

  # -- the standing query, computed by hand ------------------------------------

  # The fixture journal, hand-counted:
  #   run r1: read, apply_edit(text), shell, apply_edit(route error),
  #           apply_edit(symbol), read, apply_edit(text),
  #           apply_edit(stale_file, routed but failed)  → 8 calls,
  #           4 routed (one of them failed) + 1 fallback
  #   run r2: apply_edit(text), grep                      → 2 calls
  #   total tool calls 10; resolved at the deterministic point 4.
  #   Other points: 2 self_check.clause rows, 1 edit_policy.note row
  #   (they decide no tool call, so they stay out of the overall sum).
  #   Expected overall: 4/10 = 0.4; apply_edit.route 4/4 = 1.0.
  @fixture_tool_rows [
    %{"tool" => "read", "args" => "{}", "result" => "{}"},
    %{
      "tool" => "apply_edit",
      "args" => "{}",
      "result" => Jason.encode!(%{"ok" => true, "result" => %{"mechanism" => "text"}})
    },
    %{"tool" => "shell", "args" => "{}", "result" => "{}"},
    %{
      "tool" => "apply_edit",
      "args" => "{}",
      "result" => Jason.encode!(%{"ok" => false, "error" => "apply_edit_route: no selector"})
    },
    %{
      "tool" => "apply_edit",
      "args" => "{}",
      "result" => Jason.encode!(%{"ok" => true, "result" => %{"mechanism" => "symbol"}})
    },
    %{"tool" => "read", "args" => "{}", "result" => "{}"},
    %{
      "tool" => "apply_edit",
      "args" => "{}",
      "result" => Jason.encode!(%{"ok" => true, "result" => %{"mechanism" => "text"}})
    },
    %{
      "tool" => "apply_edit",
      "args" => "{}",
      "result" => Jason.encode!(%{"ok" => false, "error" => "stale_file: digest mismatch"})
    }
  ]

  test "the ratio over a fixture journal matches the hand computation" do
    records = Enum.flat_map(@fixture_tool_rows, &List.wrap(Record.from_tool_call(&1)))

    other =
      [
        %{
          run_id: "r1",
          decision_point: "self_check.clause",
          mechanism: "self_check_prompt",
          kind: "observation",
          outcome: "ok"
        },
        %{
          run_id: "r1",
          decision_point: "self_check.clause",
          mechanism: "self_check_prompt",
          kind: "observation",
          outcome: "ok"
        },
        %{
          run_id: "r1",
          decision_point: "edit_policy.note",
          mechanism: "edit_policy",
          kind: "effect",
          outcome: "ok"
        }
      ]
      |> Enum.map(&Record.build/1)

    result = Ratio.query(records ++ other, 10)

    # Per point, the total is that point's own rows: the fallback is its
    # own point, so apply_edit.route reads 4/4 and the fallback 0/1. The
    # pinned denominator lives only in `overall`.
    assert result.overall == %{deterministic: 4, total: 10, ratio: 4 / 10}
    assert result.decision_points["apply_edit.route"] == %{deterministic: 4, total: 4, ratio: 1.0}

    assert result.decision_points["discretion.fallback"] == %{
             deterministic: 0,
             total: 1,
             ratio: 0.0
           }

    assert result.decision_points["self_check.clause"] == %{
             deterministic: 2,
             total: 2,
             ratio: 1.0
           }

    assert result.decision_points["edit_policy.note"] == %{deterministic: 1, total: 1, ratio: 1.0}
  end

  test "a routed call that fails after the route is resolved, not discretion" do
    row = %{
      "run_id" => "run-a",
      "tool" => "apply_edit",
      "args" => Jason.encode!(%{"path" => "a.ex"}),
      "result" =>
        Jason.encode!(%{
          "ok" => false,
          "error" => "stale_file: the file changed since it was read"
        }),
      "exit_code" => 1
    }

    record = Record.from_tool_call(row)
    assert record.decision_point == "apply_edit.route"
    assert record.mechanism == nil
    assert record.outcome == :error
  end

  test "an empty surface against a pinned denominator reads as zero, not an error" do
    result = Ratio.query([], 9)
    assert result.overall == %{deterministic: 0, total: 9, ratio: 0.0}
    assert result.decision_points == %{}
  end
end
