defmodule CqGrader.AddressTest do
  @moduledoc """
  A citation read as an `AshProvenance.Address`: one text per address, the record it
  names with its instant and attribute dropped, and nothing else taken for one. The
  slice an address resolves in is the one the key pinned.
  """
  use ExUnit.Case, async: true

  import CqGrader.TestData

  alias CqGrader.{Address, Slice}

  test "an address reads into its base, type and id, and one canonical text" do
    assert {:ok, parsed} = Address.parse("https://lib.example/dev-1/loan/L%2f1#due_at")

    assert parsed.base == "https://lib.example/dev-1"
    assert parsed.type == "loan"
    assert parsed.id == "L/1"
    assert parsed.address == "https://lib.example/dev-1/loan/L%2F1#due_at"
    assert parsed.record == "https://lib.example/dev-1/loan/L%2F1"
  end

  test "a composite id built from source keys keeps its pairs" do
    text = "https://lib.example/dev-1/item/document=D1;item=7"
    assert {:ok, %{id: [{"document", "D1"}, {"item", "7"}], record: ^text}} = Address.parse(text)
  end

  test "a composite id has one text: its pairs sorted by key, whatever order it is cited in" do
    sorted = "https://lib.example/dev-1/loan/external_id=L2;region=main;source=lib;stream=loans"

    for text <- [
          "https://lib.example/dev-1/loan/source=lib;stream=loans;external_id=L2;region=main",
          "https://lib.example/dev-1/loan/region=main;source=lib;stream=loans;external_id=L2",
          sorted
        ] do
      assert {:ok, %{record: ^sorted, address: ^sorted}} = Address.parse(text), text
    end

    assert Address.digest([sorted]) ==
             Address.digest([
               elem(
                 Address.record(
                   "https://lib.example/dev-1/loan/source=lib;stream=loans;external_id=L2;region=main"
                 ),
                 1
               )
             ])
  end

  test "the record drops the instant and the attribute" do
    plain = "https://lib.example/dev-1/notice/N1"

    for text <- [plain, plain <> "?as_of=2026-03-01T00:00:00Z", plain <> "#sent_at"] do
      assert Address.record(text) == {:ok, plain}
    end
  end

  test "nothing else is an address" do
    for text <- [
          "source=lib;stream=loans;external_id=L1;region=main",
          "loan:L1",
          "http://lib.example/dev-1/loan/L1",
          "https://lib.example/loan/L1",
          "https://lib.example/dev-1/x/loan/L1",
          "https://lib.example/dev-1/loan/",
          "https://lib.example/dev-1/Loan/L1",
          "https://lib.example/dev-1/source/L1",
          "https://lib.example/dev-1/loan/L1?as_of=yesterday",
          "https://lib.example/dev-1/loan/L%ZZ1"
        ] do
      assert {:error, _} = Address.parse(text), text
    end

    assert {:error, _} = Address.parse(7)
  end

  test "a UUID-shaped id is a hint of a surrogate, never a refusal by itself" do
    assert Address.surrogate_shaped?(
             "https://lib.example/dev-1/loan/0b9d8c2e-5f1a-4c3b-9e7d-2a6f4b8c1d3e"
           )

    refute Address.surrogate_shaped?("https://lib.example/dev-1/loan/L0001")
  end

  test "the digest is of the unique addresses, sorted" do
    assert Address.digest(["b", "a", "b"]) == Address.digest(["a", "b"])
  end

  describe "the slice" do
    test "is built only from the addresses the key pinned, under its base" do
      assert {:ok, slice} = Slice.new(slice(), pin())
      assert Slice.resolves?(slice, addr("loan", "L1") <> "?as_of=2026-03-01T00:00:00Z")
      refute Slice.resolves?(slice, addr("loan", "L99"))
      refute Slice.resolves?(slice, "loan:L1")

      assert {:error, why} = Slice.new(tl(slice()), pin())
      assert why =~ "do not hash"

      outside = ["https://other.example/smoke-1/loan/L1"]
      assert {:error, why} = Slice.new(outside, pin(outside))
      assert why =~ "outside its base"

      assert {:error, _} = Slice.new(["loan:L1"], pin())
      assert {:error, _} = Slice.new(nil, pin())
    end
  end
end
