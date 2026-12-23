defmodule CqGrader.KeyTest do
  @moduledoc """
  A key grades nothing unless it is whole: its bytes are the ones pinned, it is closed
  and well formed, and a rows basis lists the evidence of a non-empty answer.
  """
  use ExUnit.Case, async: true

  import CqGrader.TestData

  alias CqGrader.{Key, Ref}

  defp count_key(answer, keys) do
    %{
      "format" => 1,
      "cq" => "c",
      "answer_type" => "count",
      "answer" => answer,
      "gap" => nil,
      "evidence" => %{"basis" => "rows", "keys" => keys}
    }
  end

  test "a rows basis with no keys is refused for a non-empty answer" do
    assert {:error, [problem]} = Key.validate(count_key(12, []))
    assert problem =~ "rows basis lists the qualifying keys"

    set = %{count_key(nil, []) | "answer_type" => "set", "answer" => ["a", "b"]}
    assert {:error, [_]} = Key.validate(set)
  end

  test "a rows basis with no keys is kept for an empty answer" do
    assert {:ok, _} = Key.validate(count_key(0, []))
    assert {:ok, _} = Key.validate(%{count_key(nil, []) | "answer_type" => "set", "answer" => []})
  end

  test "evidence keys are put in their canonical form" do
    assert {:ok, key} =
             Key.validate(
               count_key(1, ["source_record:" <> URI.encode_www_form(sk("loans", "L1"))])
             )

    assert key["evidence"]["keys"] == [sk("loans", "L1")]
  end

  test "an aggregate's listed keys must hash to its digest and be its count" do
    keys = [sk("notices", "N1"), sk("notices", "N2")]

    good = %{
      count_key(nil, nil)
      | "answer_type" => "ratio",
        "answer" => 0.5,
        "evidence" => %{
          "basis" => "aggregate",
          "sha256" => Ref.digest(keys),
          "count" => 2,
          "keys" => keys
        }
    }

    assert {:ok, _} = Key.validate(good)
    assert {:error, _} = Key.validate(put_in(good, ["evidence", "count"], 3))

    assert {:error, _} =
             Key.validate(put_in(good, ["evidence", "sha256"], String.duplicate("0", 64)))
  end

  test "bytes that moved since the draw are refused" do
    {bytes, sha} = key(count_key(1, [sk("loans", "L1")]))
    assert {:ok, _} = Key.read(bytes, sha)
    assert {:error, [moved]} = Key.read(bytes <> " ", sha)
    assert moved =~ "changed since admission"
  end

  test "an unknown field is refused" do
    assert {:error, ["unknown field extra"]} =
             Key.validate(Map.put(count_key(1, [sk("loans", "L1")]), "extra", 1))
  end
end
