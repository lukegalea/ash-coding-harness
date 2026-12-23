defmodule CqGrader.KeyTest do
  @moduledoc """
  A key grades nothing unless it is whole: its bytes are the ones pinned, it is closed
  and well formed, it names the slice its addresses resolve in, a rows basis lists the
  evidence of a non-empty answer, and it fits its template's types and over-cite cap.
  """
  use ExUnit.Case, async: true

  import CqGrader.TestData

  alias CqGrader.{Address, Key}

  defp count_key(answer, addresses) do
    %{
      "format" => 1,
      "cq" => "c",
      "answer_type" => "count",
      "answer" => answer,
      "gap" => nil,
      "slice" => pin(),
      "evidence" => %{"basis" => "rows", "addresses" => addresses}
    }
  end

  defp cq(min_evidence) do
    %{
      "id" => "c",
      "answer_type" => "count",
      "expected_gap" => nil,
      "min_evidence" => min_evidence
    }
  end

  test "a rows basis with no addresses is refused for a non-empty answer" do
    assert {:error, [problem]} = Key.validate(count_key(12, []))
    assert problem =~ "rows basis lists the qualifying addresses"

    set = %{count_key(nil, []) | "answer_type" => "set", "answer" => [addr("loan", "L1")]}
    assert {:error, [_]} = Key.validate(set)
  end

  test "a rows basis with no addresses is kept for an empty answer" do
    assert {:ok, _} = Key.validate(count_key(0, []))
    assert {:ok, _} = Key.validate(%{count_key(nil, []) | "answer_type" => "set", "answer" => []})
  end

  test "evidence addresses are put in the canonical form of the record they name" do
    assert {:ok, key} =
             Key.validate(
               count_key(1, [
                 addr("loan", "L%2f1") <> "?as_of=2026-03-01T00:00:00Z#due_at",
                 addr("loan", "L%2F1")
               ])
             )

    assert key["evidence"]["addresses"] == [addr("loan", "L%2F1")]
  end

  test "evidence in the old source-key form, or as a trace reference, is refused" do
    for old <- [
          "source=lib;stream=loans;external_id=L1;region=main",
          "loan:L1",
          "http://library.example/smoke-1/loan/L1",
          "https://library.example/loan/L1"
        ] do
      assert {:error, [problem | _]} = Key.validate(count_key(1, [old])), old
      assert problem =~ ~r/is not (an address|https)/
    end
  end

  test "a key whose evidence is cited names its slice, and its addresses are in it" do
    no_slice = Map.delete(count_key(1, [addr("loan", "L1")]), "slice")
    assert {:error, [problem]} = Key.validate(no_slice)
    assert problem =~ "gives the slice"

    elsewhere = count_key(1, ["https://other.example/smoke-1/loan/L1"])
    assert {:error, [problem]} = Key.validate(elsewhere)
    assert problem =~ "outside the slice"

    assert {:error, _} =
             Key.validate(%{count_key(1, [addr("loan", "L1")]) | "slice" => %{"base" => base()}})

    gap = %{
      "format" => 1,
      "cq" => "g",
      "answer_type" => "gap",
      "answer" => nil,
      "gap" => "not_recorded",
      "evidence" => %{"basis" => "none"}
    }

    assert {:ok, _} = Key.validate(gap)
  end

  test "an aggregate's listed addresses must hash to its digest and be its count" do
    addresses = [addr("notice", "N1"), addr("notice", "N2")]

    good = %{
      count_key(nil, nil)
      | "answer_type" => "ratio",
        "answer" => 0.5,
        "evidence" => %{
          "basis" => "aggregate",
          "sha256" => Address.digest(addresses),
          "count" => 2,
          "addresses" => addresses
        }
    }

    assert {:ok, _} = Key.validate(good)
    assert {:error, _} = Key.validate(put_in(good, ["evidence", "count"], 3))

    assert {:error, _} =
             Key.validate(put_in(good, ["evidence", "sha256"], String.duplicate("0", 64)))
  end

  test "a key citing a type the template does not count as support does not fit it" do
    {:ok, key} = Key.validate(count_key(1, [addr("loan", "L1"), addr("shelf", "S1")]))
    assert [why] = Key.misfit(key, cq(%{"basis" => "rows", "types" => ["loan"]}))
    assert why =~ "types the template does not name: shelf"

    assert [] = Key.misfit(key, cq(%{"basis" => "rows", "types" => ["loan", "shelf"]}))
  end

  test "an over_cite cap below the minimal support does not fit, whatever the schema let in" do
    {:ok, key} = Key.validate(count_key(3, Enum.map(1..3, &addr("loan", "L#{&1}"))))
    min = %{"basis" => "rows", "types" => ["loan"]}
    with_cap = &cq(Map.put(min, "over_cite", &1))

    assert [] = Key.misfit(key, with_cap.(%{"factor" => 1, "floor" => 1}))

    assert [why] = Key.misfit(key, with_cap.(%{"factor" => 0, "floor" => 2}))
    assert why =~ "the over_cite cap 2 is below the minimal support (3 addresses)"

    assert [_] = Key.misfit(key, with_cap.(%{"factor" => 2, "floor" => 0}))
    assert [_] = Key.misfit(key, with_cap.(%{"factor" => 2}))
  end

  test "the cap is max(floor, factor x the minimal support), and none without over_cite" do
    assert Key.cap(%{"factor" => 3, "floor" => 5}, 1) == 5
    assert Key.cap(%{"factor" => 3, "floor" => 5}, 4) == 12
    assert Key.cap(nil, 4) == nil
  end

  test "bytes that moved since the draw are refused" do
    {bytes, sha} = key(count_key(1, [addr("loan", "L1")]))
    assert {:ok, _} = Key.read(bytes, sha)
    assert {:error, [moved]} = Key.read(bytes <> " ", sha)
    assert moved =~ "changed since admission"
  end

  test "an unknown field is refused" do
    assert {:error, ["unknown field extra"]} =
             Key.validate(Map.put(count_key(1, [addr("loan", "L1")]), "extra", 1))
  end
end
