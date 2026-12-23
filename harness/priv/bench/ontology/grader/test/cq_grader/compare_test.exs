defmodule CqGrader.CompareTest do
  @moduledoc "An answer against its key, per answer type, normalisation and tolerance."
  use ExUnit.Case, async: true

  alias CqGrader.Compare

  defp t(type, normalise \\ %{}, tolerance \\ nil),
    do: %{"answer_type" => type, "normalise" => normalise, "tolerance" => tolerance}

  defp k(type, answer, gap \\ nil), do: %{"answer_type" => type, "answer" => answer, "gap" => gap}

  defp a(answer, gap \\ nil), do: %{"answer" => answer, "refs" => [], "gap" => gap}

  defp v(template, answer, key), do: template |> Compare.verdict(answer, key) |> elem(0)

  test "count is exact and an integer" do
    assert v(t("count"), a(12), k("count", 12)) == :in
    assert v(t("count"), a(11), k("count", 12)) == :out
    assert v(t("count"), a("12"), k("count", 12)) == :out
    assert v(t("count"), a(12.0), k("count", 12)) == :out
  end

  test "a set is unordered, each identifier once, normalised as the template says" do
    assert v(t("set"), a(["b", "a"]), k("set", ["a", "b"])) == :in
    assert v(t("set"), a(["a"]), k("set", ["a", "b"])) == :out
    assert v(t("set"), a(["a", "b", "c"]), k("set", ["a", "b"])) == :out
    assert v(t("set"), a(["a", "a", "b"]), k("set", ["a", "b"])) == :out
    assert v(t("set"), a([" A ", "b"]), k("set", ["a", "b"])) == :out

    assert v(t("set", %{"identifier" => "case_fold"}), a([" A ", "b"]), k("set", ["a", "b"])) ==
             :in

    assert v(t("set"), a([1, 2]), k("set", ["1", "2"])) == :in
  end

  test "ranked keeps order, and a tie group matches in any order" do
    assert v(t("ranked"), a(["x", ["z", "y"]]), k("ranked", ["x", ["y", "z"]])) == :in
    assert v(t("ranked"), a([["z", "y"], "x"]), k("ranked", ["x", ["y", "z"]])) == :out
    assert v(t("ranked"), a(["x", "y", "z"]), k("ranked", ["x", ["y", "z"]])) == :out
  end

  test "a table compares rows as a multiset, columns in any order, numbers within tolerance" do
    template = t("table", %{"decimal_scale" => 2, "order" => "ignored"}, %{"abs" => 0.01})

    key =
      k("table", %{"columns" => ["kind", "hours"], "rows" => [["overdue", 12.5], ["lost", 30.0]]})

    assert v(
             template,
             a(%{
               "columns" => ["hours", "kind"],
               "rows" => [[30.004, "lost"], [12.5, "overdue"]]
             }),
             key
           ) == :in

    assert v(
             template,
             a(%{"columns" => ["kind", "hours"], "rows" => [["overdue", 12.6], ["lost", 30.0]]}),
             key
           ) == :out

    assert v(template, a(%{"columns" => ["kind", "hours"], "rows" => [["overdue", 12.5]]}), key) ==
             :out

    assert v(template, a(%{"columns" => ["kind"], "rows" => [["overdue"], ["lost"]]}), key) ==
             :out

    assert v(template, a([["overdue", 12.5]]), key) == :out
  end

  test "a ratio or duration holds every bound its tolerance gives" do
    assert v(t("ratio", %{}, %{"abs" => 0.1}), a(0.55), k("ratio", 0.5)) == :in
    assert v(t("ratio", %{}, %{"abs" => 0.01}), a(0.55), k("ratio", 0.5)) == :out
    assert v(t("duration", %{}, %{"rel" => 0.1}), a(105), k("duration", 100)) == :in
    assert v(t("duration", %{}, %{"rel" => 0.1, "abs" => 1}), a(105), k("duration", 100)) == :out
    assert v(t("ratio"), a(0.5), k("ratio", 0.5)) == :in
  end

  test "a label is one identifier" do
    assert v(t("label", %{"identifier" => "exact"}), a("NORTH"), k("label", "NORTH")) == :in
    assert v(t("label", %{"identifier" => "exact"}), a("north"), k("label", "NORTH")) == :out
  end

  test "a gap is right only where the key is a gap of the same kind" do
    assert v(t("gap"), a(nil, "not_recorded"), k("gap", nil, "not_recorded")) == :in
    assert v(t("gap"), a(nil, "unreadable"), k("gap", nil, "not_recorded")) == :out
    assert v(t("gap"), a("shelf 3"), k("gap", nil, "not_recorded")) == :out
    assert v(t("count"), a(nil, "not_recorded"), k("count", 12)) == :out
    assert v(t("count"), a(nil, "failed"), k("count", 12)) == :out
  end
end
