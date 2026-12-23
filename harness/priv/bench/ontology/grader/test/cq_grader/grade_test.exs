defmodule CqGrader.GradeTest do
  @moduledoc """
  One draw graded end to end. A draw is `in` only when the answer matches and its
  citations, addresses that resolve in the slice, meet the template's over-cite cap or
  the thresholds; whatever was not measured is `unknown`, never `in`.
  """
  use ExUnit.Case, async: false

  import CqGrader.TestData

  @members Enum.map(1..3, &addr("member", "M#{&1}"))
  @loans Enum.map(1..2, &addr("loan", "L#{&1}"))
  @qualifying @members ++ @loans

  # Records of the template's types that are in the slice but not in the support.
  @extra Enum.map(4..9, &addr("member", "M#{&1}")) ++
           Enum.map(3..9, &addr("loan", "L#{&1}")) ++ Enum.map(1..9, &addr("notice", "N#{&1}"))

  defp template, do: template("members-with-overdue-notices")

  defp capped(factor, floor),
    do: put_in(template(), ["min_evidence", "over_cite"], %{"factor" => factor, "floor" => floor})

  defp count_key(fields \\ %{}) do
    key(
      Map.merge(
        %{
          "cq" => "members-with-overdue-notices",
          "answer_type" => "count",
          "answer" => 3,
          "evidence" => %{"basis" => "rows", "addresses" => @qualifying},
          "population" => 40
        },
        fields
      )
    )
  end

  defp answer(n, refs), do: %{"answer" => n, "refs" => refs, "gap" => nil}

  defp grade(key, run, opts \\ []), do: grade_as(template(), key, run, opts)

  defp grade_as(template, key, run, opts \\ []) do
    {:ok, row} = CqGrader.grade(template, key, run, Keyword.put_new(opts, :slice, slice()))
    row
  end

  test "the right count, citing every qualifying record the reads returned, is in" do
    row = grade(count_key(), run(answer(3, @qualifying), @qualifying ++ [addr("member", "M9")]))

    assert row["verdict"] == "in"
    assert row["answer"]["verdict"] == "in"

    assert %{"verdict" => "in", "recall" => 1.0, "precision" => 1.0, "unresolved" => 0} =
             row["evidence"]

    refute Map.has_key?(row["evidence"], "cap")
    assert row["reasons"] == []
  end

  test "a record cited at an instant or for an attribute is the record it names" do
    cited = [hd(@members) <> "?as_of=2026-03-01T00:00:00Z#name" | @qualifying]
    row = grade(count_key(), run(answer(3, cited), @qualifying))

    assert row["verdict"] == "in"
    assert row["evidence"]["cited"] == 5
  end

  test "a wrong count is out whatever it cites" do
    row = grade(count_key(), run(answer(4, @qualifying), @qualifying))
    assert row["verdict"] == "out"
    assert row["answer"]["verdict"] == "out"
  end

  test "evidence is the answer's own citations, not every record the reads returned" do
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

  describe "every cited address resolves in the slice" do
    test "an address with a surrogate id is out, whatever the thresholds" do
      surrogate = addr("member", "0b9d8c2e-5f1a-4c3b-9e7d-2a6f4b8c1d3e")
      run = run(answer(3, @qualifying ++ [surrogate]), @qualifying ++ [surrogate])

      for opts <- [[], [min_recall: 0.0, min_precision: 0.0]] do
        row = grade(count_key(), run, opts)

        assert row["verdict"] == "out"
        assert %{"verdict" => "out", "unresolved" => 1, "why" => why} = row["evidence"]
        assert why =~ "looks like a surrogate"
      end
    end

    test "an address naming no record of the slice, or outside it, is out" do
      for stray <- [addr("member", "M99"), "https://other.example/smoke-1/member/M1"] do
        run = run(answer(3, @qualifying ++ [stray]), @qualifying ++ [stray])
        row = grade(count_key(), run, min_precision: 0.0)

        assert row["verdict"] == "out"
        assert %{"unresolved" => 1, "why" => why} = row["evidence"]
        assert why =~ "do not resolve in the slice"
      end
    end

    test "a citation in the old source-key form is not an address, and is out" do
      old = "source=lib;stream=members;external_id=M1;region=main"

      row =
        grade(count_key(), run(answer(3, @qualifying ++ [old]), @qualifying), min_precision: 0.0)

      assert row["verdict"] == "out"
      assert row["evidence"]["why"] =~ "is not an address"
    end

    test "with no slice given, or not the slice the key pinned, the evidence is unknown" do
      run = run(answer(3, @qualifying), @qualifying)

      assert %{"verdict" => "unknown", "evidence" => %{"why" => why}} =
               grade(count_key(), run, slice: nil)

      assert why =~ "were not given"

      assert %{"verdict" => "unknown", "evidence" => %{"why" => why}} =
               grade(count_key(), run, slice: tl(slice()))

      assert why =~ "do not hash to the digest the key pinned"
    end
  end

  describe "over_cite" do
    test "evidence over the cap is out; at the cap it is in, the precision threshold aside" do
      # The minimal support is 5 records, so max(6, 1 x 5) = 6.
      template = capped(1, 6)
      one_more = @qualifying ++ Enum.take(@extra, 1)
      two_more = @qualifying ++ Enum.take(@extra, 2)

      at_cap = grade_as(template, count_key(), run(answer(3, one_more), one_more))
      assert at_cap["verdict"] == "in"
      assert %{"cap" => 6, "cited" => 6} = at_cap["evidence"]

      over = grade_as(template, count_key(), run(answer(3, two_more), two_more))
      assert over["verdict"] == "out"
      assert %{"cap" => 6, "cited" => 7, "why" => why} = over["evidence"]
      assert why =~ "over the cap of 6"
    end

    test "the cap grows with the support: max(floor, factor x |minimal support|)" do
      cited = @qualifying ++ Enum.take(@extra, 10)
      row = grade_as(capped(3, 2), count_key(), run(answer(3, cited), cited))

      assert row["verdict"] == "in"
      assert %{"cap" => 15, "cited" => 15} = row["evidence"]
    end

    test "evidence short of the minimal support is out, whatever min_recall says" do
      short = tl(@qualifying)
      row = grade_as(capped(3, 3), count_key(), run(answer(3, short), short), min_recall: 0.5)

      assert row["verdict"] == "out"
      assert row["evidence"]["why"] =~ "does not contain the minimal support"
    end

    test "a template's cap below the minimal support grades nothing" do
      row = grade_as(capped(0, 2), count_key(), run(answer(3, @qualifying), @qualifying))

      # The schema refuses a factor of 0, so the template grades nothing before the key
      # is read; `CqGrader.Key.misfit/2` refuses such a cap as well.
      assert %{"verdict" => "unknown", "template" => %{"reasons" => [why | _]}} = row
      assert why =~ "/min_evidence/over_cite/factor"
    end

    test "with no over_cite there is no cap: only the thresholds hold" do
      flood = @qualifying ++ @extra
      run = run(answer(3, flood), flood)

      row = grade(count_key(), run, min_precision: 0.0)
      assert row["verdict"] == "in"
      refute Map.has_key?(row["evidence"], "cap")
      assert row["evidence"]["cited"] == length(flood)

      assert grade_as(capped(1, 1), count_key(), run, min_precision: 0.0)["verdict"] == "out"
    end
  end

  describe "with over_cite, every citation is read and of a template type" do
    test "a citation the run's reads did not return is out, under the cap" do
      cited = @qualifying ++ [addr("member", "M8"), addr("member", "M9")]
      row = grade_as(capped(3, 3), count_key(), run(answer(3, cited), @qualifying))

      assert row["verdict"] == "out"
      assert %{"verdict" => "out", "unbacked" => 2, "cap" => 15, "why" => why} = row["evidence"]
      assert why =~ "the run's reads did not return"
    end

    test "a citation of a type the template does not name is out, under the cap" do
      off_type = [addr("branch", "B1"), addr("item", "I1"), addr("item", "I2")]
      cited = @qualifying ++ off_type
      row = grade_as(capped(3, 3), count_key(), run(answer(3, cited), cited))

      assert row["verdict"] == "out"
      assert %{"verdict" => "out", "why" => why} = row["evidence"]
      assert why =~ "types the template does not name: branch, item"
    end
  end

  describe "with over_cite, an aggregate known only by its digest" do
    defp digest_draw do
      template =
        put_in(template("resolve-hours-by-kind"), ["min_evidence", "over_cite"], %{
          "factor" => 3,
          "floor" => 3
        })

      notices = Enum.map(1..4, &addr("notice", "N#{&1}"))

      key =
        key(%{
          "cq" => "resolve-hours-by-kind",
          "answer_type" => "table",
          "answer" => %{"columns" => ["kind", "hours"], "rows" => [["overdue", 12.5]]},
          "evidence" => %{
            "basis" => "aggregate",
            "sha256" => CqGrader.Address.digest(notices),
            "count" => 4
          }
        })

      table = %{"columns" => ["kind", "hours"], "rows" => [["overdue", 12.5]]}
      {template, key, notices, &answer(table, &1)}
    end

    test "is in when the cited set hashes to the digest" do
      {template, key, notices, answer} = digest_draw()
      assert %{"verdict" => "in"} = grade_as(template, key, run(answer.(notices), notices))
    end

    test "is unknown, not out, when it over-cites inside the cap: containment is not measured" do
      {template, key, notices, answer} = digest_draw()
      cited = notices ++ [addr("notice", "N9")]
      row = grade_as(template, key, run(answer.(cited), cited))

      assert row["verdict"] == "unknown"
      assert %{"verdict" => "unknown", "cap" => 12, "cited" => 5, "why" => why} = row["evidence"]
      assert why =~ "digest"
    end

    test "is out when it cites no more records than the support counts" do
      {template, key, notices, answer} = digest_draw()
      short = tl(notices)
      row = grade_as(template, key, run(answer.(short), notices))

      assert row["verdict"] == "out"
      assert row["evidence"]["why"] =~ "cannot contain the minimal support of 4"
    end
  end

  test "a template that does not validate grades nothing, as the template's unknown" do
    old =
      put_in(template("resolve-hours-by-kind"), ["min_evidence"], %{
        "basis" => "aggregate",
        "streams" => ["notices"]
      })

    notices = Enum.map(1..4, &addr("notice", "N#{&1}"))

    key =
      key(%{
        "cq" => "resolve-hours-by-kind",
        "answer_type" => "table",
        "answer" => %{"columns" => ["kind", "hours"], "rows" => [["overdue", 12.5]]},
        "evidence" => %{
          "basis" => "aggregate",
          "sha256" => CqGrader.Address.digest(notices),
          "count" => 4
        }
      })

    table = %{"columns" => ["kind", "hours"], "rows" => [["overdue", 12.5]]}
    row = grade_as(old, key, run(answer(table, notices), notices))

    assert %{
             "verdict" => "unknown",
             "template" => %{"verdict" => "unknown", "reasons" => [_ | _]}
           } =
             row
  end

  test "a citation of a composite id resolves whatever the order of its pairs" do
    # The slice index, the key and the citation each give the pairs in another order;
    # the digest is of the canonical text, whose pairs are sorted by key.
    stored = "#{base()}/loan/region=main;source=lib;stream=loans;external_id=L1"
    reordered = "#{base()}/loan/source=lib;stream=loans;external_id=L1;region=main"
    canonical = "#{base()}/loan/external_id=L1;region=main;source=lib;stream=loans"
    pinned = [stored]

    key =
      key(%{
        "cq" => "members-with-overdue-notices",
        "answer_type" => "count",
        "answer" => 1,
        "slice" => pin([canonical]),
        "evidence" => %{"basis" => "rows", "addresses" => [reordered]},
        "population" => 40
      })

    row = grade(key, run(answer(1, [reordered]), [stored]), slice: pinned)
    assert row["evidence"]["verdict"] == "in"
    assert row["evidence"]["unresolved"] == 0
  end

  test "a set answer over records lists addresses, compared as the records they name" do
    template = template("loans-with-repeat-notices")
    loans = [addr("loan", "L1"), addr("loan", "L%2F2")]
    notices = [addr("notice", "N1"), addr("notice", "N2"), addr("notice", "N3")]
    support = [addr("loan", "L1"), addr("loan", "L3") | notices]
    pinned = slice() ++ [addr("loan", "L%2F2")]

    key =
      key(%{
        "cq" => "loans-with-repeat-notices",
        "answer_type" => "set",
        "answer" => loans,
        "slice" => pin(pinned),
        "evidence" => %{"basis" => "rows", "addresses" => support},
        "population" => 40
      })

    got = [addr("loan", "L%2f2") <> "?as_of=2026-03-01T00:00:00Z", addr("loan", "L1")]
    row = grade_as(template, key, run(answer(got, support), support), slice: pinned)
    assert row["answer"]["verdict"] == "in"
    assert row["verdict"] == "in"

    wrong = [addr("loan", "L1"), addr("loan", "L3")]

    assert grade_as(template, key, run(answer(wrong, support), support), slice: pinned)["verdict"] ==
             "out"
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

  test "a run that failed because its answer cites nothing is out, not unknown" do
    uncited = %{
      "id" => "evidence",
      "kind" => "probe",
      "exit" => 1,
      "output" => Jason.encode!(%{"uncited" => true, "unconfirmed" => [], "errors" => []})
    }

    row =
      grade(count_key(), run(answer(3, []), @qualifying, status: "failed", checks: [uncited]))

    assert row["verdict"] == "out"
    assert row["answer"]["verdict"] == "in"
    assert %{"verdict" => "out", "cited" => 0, "why" => why} = row["evidence"]
    assert why =~ "cites nothing"

    # Failed for another reason, it did not complete: unknown.
    assert grade(count_key(), run(answer(3, []), @qualifying, status: "failed"))["verdict"] ==
             "unknown"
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

    assert grade(count_key(%{"evidence" => %{"basis" => "rows", "addresses" => []}}), run)[
             "verdict"
           ] == "unknown"

    foreign =
      count_key(%{"evidence" => %{"basis" => "rows", "addresses" => [addr("item", "I1")]}})

    assert %{"verdict" => "unknown", "key" => %{"reasons" => [why]}} = grade(foreign, run)
    assert why =~ "types the template does not name"
  end

  test "a draw that fails a presupposition tests nothing and is unknown" do
    run = run(answer(0, []), [])

    assert %{"verdict" => "unknown", "reasons" => [empty]} =
             grade(
               count_key(%{"answer" => 0, "evidence" => %{"basis" => "rows", "addresses" => []}}),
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
    notices = Enum.map(1..4, &addr("notice", "N#{&1}"))

    key =
      key(%{
        "cq" => "resolve-hours-by-kind",
        "answer_type" => "table",
        "answer" => %{"columns" => ["kind", "hours"], "rows" => [["overdue", 12.5]]},
        "evidence" => %{
          "basis" => "aggregate",
          "sha256" => CqGrader.Address.digest(notices),
          "count" => 4
        }
      })

    table = %{"columns" => ["kind", "hours"], "rows" => [["overdue", 12.504]]}

    assert %{"verdict" => "in"} = grade_as(template, key, run(answer(table, notices), notices))

    short = tl(notices)
    assert %{"verdict" => "out"} = grade_as(template, key, run(answer(table, short), notices))

    assert %{"verdict" => "unknown"} =
             grade_as(template, key, run(answer(table, short), notices), min_recall: 0.5)

    capped = put_in(template, ["min_evidence", "over_cite"], %{"factor" => 2, "floor" => 2})

    assert %{"verdict" => "out"} =
             grade_as(capped, key, run(answer(table, short), notices), min_recall: 0.5)
  end

  test "a run given as an AgentRun struct grades the same as its JSON" do
    json = run(answer(3, @qualifying), @qualifying)
    assert grade(count_key(), AshAcceptance.AgentRun.new!(json)) == grade(count_key(), json)
  end
end
