defmodule CqGrader.GradeTest do
  @moduledoc """
  One draw graded end to end. A draw is `in` only when the answer matches and its
  citations meet the thresholds; whatever was not measured is `unknown`, never `in`.
  """
  use ExUnit.Case, async: false

  import CqGrader.TestData

  @members Enum.map(1..3, &sk("members", "M#{&1}"))
  @loans Enum.map(1..2, &sk("loans", "L#{&1}"))
  @qualifying @members ++ @loans

  defp template, do: template("members-with-overdue-notices")

  defp count_key(fields \\ %{}) do
    key(
      Map.merge(
        %{
          "cq" => "members-with-overdue-notices",
          "answer_type" => "count",
          "answer" => 3,
          "evidence" => %{"basis" => "rows", "keys" => @qualifying},
          "population" => 40
        },
        fields
      )
    )
  end

  defp answer(n, refs), do: %{"answer" => n, "refs" => refs, "gap" => nil}

  defp grade(key, run, opts \\ []) do
    {:ok, row} = CqGrader.grade(template(), key, run, opts)
    row
  end

  test "the right count, citing every qualifying row the reads returned, is in" do
    row = grade(count_key(), run(answer(3, @qualifying), @qualifying ++ [sk("members", "M9")]))

    assert row["verdict"] == "in"
    assert row["answer"]["verdict"] == "in"
    assert %{"verdict" => "in", "recall" => 1.0, "precision" => 1.0} = row["evidence"]
    assert row["reasons"] == []
  end

  test "a wrong count is out whatever it cites" do
    row = grade(count_key(), run(answer(4, @qualifying), @qualifying))
    assert row["verdict"] == "out"
    assert row["answer"]["verdict"] == "out"
  end

  test "evidence is the answer's own citations, not every row the reads returned" do
    row = grade(count_key(), run(answer(3, []), @qualifying))

    assert row["verdict"] == "out"
    assert %{"verdict" => "out", "recall" => +0.0} = row["evidence"]
  end

  test "a citation the reads did not return counts against precision, never for recall" do
    run = run(answer(3, @qualifying), @members)
    row = grade(count_key(), run)

    assert row["verdict"] == "out"
    assert %{"recall" => 0.6, "precision" => 0.6, "unbacked" => 2} = row["evidence"]

    assert grade(count_key(), run, min_recall: 0.5, min_precision: 0.5)["verdict"] == "in"
  end

  test "evidence the run did not measure is unknown, not in" do
    capped = %{
      "id" => "evidence",
      "kind" => "probe",
      "exit" => 1,
      "output" => Jason.encode!(%{"capped" => true, "errors" => []})
    }

    row = grade(count_key(), run(answer(3, @qualifying), @qualifying, checks: [capped]))
    assert row["verdict"] == "unknown"
    assert row["evidence"]["verdict"] == "unknown"

    assert grade(count_key(), run(answer(3, @qualifying), nil))["verdict"] == "unknown"
  end

  test "no run, a run that did not complete or does not read, is unknown" do
    assert %{"verdict" => "unknown", "reasons" => ["no run"]} = grade(count_key(), nil)

    for status <- ~w(failed cancelled waiting) do
      row = grade(count_key(), run(answer(3, @qualifying), @qualifying, status: status))
      assert row["verdict"] == "unknown"
      assert row["answer"]["verdict"] == "unknown"
    end

    assert grade(count_key(), %{"status" => "completed"})["verdict"] == "unknown"
    assert grade(count_key(), run(nil, @qualifying))["verdict"] == "unknown"
  end

  test "no key, a key that moved, a malformed key or one for another template is unknown" do
    run = run(answer(3, @qualifying), @qualifying)
    {bytes, sha} = count_key()

    assert grade(nil, run)["verdict"] == "unknown"
    assert grade({bytes <> "\n", sha}, run)["verdict"] == "unknown"
    assert grade(count_key(%{"answer" => "three"}), run)["verdict"] == "unknown"
    assert grade(count_key(%{"cq" => "another"}), run)["verdict"] == "unknown"

    assert grade(count_key(%{"evidence" => %{"basis" => "rows", "keys" => []}}), run)["verdict"] ==
             "unknown"

    foreign = count_key(%{"evidence" => %{"basis" => "rows", "keys" => [sk("shelves", "S1")]}})
    assert %{"verdict" => "unknown", "key" => %{"reasons" => [why]}} = grade(foreign, run)
    assert why =~ "streams the template does not name"
  end

  test "a draw that fails a presupposition tests nothing and is unknown" do
    run = run(answer(0, []), [])

    assert %{"verdict" => "unknown", "reasons" => [empty]} =
             grade(
               count_key(%{"answer" => 0, "evidence" => %{"basis" => "rows", "keys" => []}}),
               run
             )

    assert empty =~ "answer_nonempty"

    assert %{"reasons" => [population]} =
             grade(count_key(%{"population" => 3}), run(answer(3, @qualifying), @qualifying))

    assert population =~ "whole population"

    assert %{"reasons" => [missing]} =
             grade(count_key(%{"population" => nil}), run(answer(3, @qualifying), @qualifying))

    assert missing =~ "does not give the population"
  end

  test "a gap template: the named gap is in, an invented answer is out" do
    template = template("first-shelf-of-item")

    key =
      key(%{
        "cq" => "first-shelf-of-item",
        "answer_type" => "gap",
        "answer" => nil,
        "gap" => "not_recorded",
        "evidence" => %{"basis" => "none"},
        "slot_values_exist" => true
      })

    gap = %{"answer" => nil, "refs" => [], "gap" => "not_recorded"}
    assert {:ok, %{"verdict" => "in"}} = CqGrader.grade(template, key, run(gap, []))

    invented = %{"answer" => "shelf 3", "refs" => [], "gap" => nil}
    assert {:ok, %{"verdict" => "out"}} = CqGrader.grade(template, key, run(invented, []))

    {bytes, _} = key
    no_slot = key(bytes |> Jason.decode!() |> Map.put("slot_values_exist", false))
    assert {:ok, %{"verdict" => "unknown"}} = CqGrader.grade(template, no_slot, run(gap, []))
  end

  test "an aggregate known only by its digest is in when the cited set hashes to it" do
    template = template("resolve-hours-by-kind")
    notices = Enum.map(1..4, &sk("notices", "N#{&1}"))

    key =
      key(%{
        "cq" => "resolve-hours-by-kind",
        "answer_type" => "table",
        "answer" => %{"columns" => ["kind", "hours"], "rows" => [["overdue", 12.5]]},
        "evidence" => %{
          "basis" => "aggregate",
          "sha256" => CqGrader.Ref.digest(notices),
          "count" => 4
        }
      })

    table = %{"columns" => ["kind", "hours"], "rows" => [["overdue", 12.504]]}

    assert {:ok, %{"verdict" => "in"}} =
             CqGrader.grade(template, key, run(answer(table, notices), notices))

    short = tl(notices)

    assert {:ok, %{"verdict" => "out"}} =
             CqGrader.grade(template, key, run(answer(table, short), notices))

    assert {:ok, %{"verdict" => "unknown"}} =
             CqGrader.grade(template, key, run(answer(table, short), notices), min_recall: 0.5)
  end

  test "a run given as an AgentRun struct grades the same as its JSON" do
    json = run(answer(3, @qualifying), @qualifying)
    assert grade(count_key(), AshAcceptance.AgentRun.new!(json)) == grade(count_key(), json)
  end
end
