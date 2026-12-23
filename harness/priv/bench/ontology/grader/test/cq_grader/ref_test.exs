defmodule CqGrader.RefTest do
  @moduledoc """
  A reference reduced to its source key: the bare key is raw, an address id is
  decoded once, and two different landed rows never meet at one key.
  """
  use ExUnit.Case, async: true

  alias CqGrader.Ref

  @bare "source=s;stream=t;external_id=a/b;region=r"

  test "the bare key is read raw, so an encoded value is a different row" do
    assert Ref.source_key(@bare) == {:ok, @bare}

    encoded = "source=s;stream=t;external_id=a%2Fb;region=r"
    assert Ref.source_key(encoded) == {:ok, encoded}
    assert Ref.source_key(encoded) != Ref.source_key(@bare)
  end

  test "an address or trace ref with a binary id (the whole key encoded) gives the raw key" do
    id = "source%3Ds%3Bstream%3Dt%3Bexternal_id%3Da%2Fb%3Bregion%3Dr"

    assert Ref.source_key("https://example.test/prov/source_record/#{id}") == {:ok, @bare}

    assert Ref.source_key("https://example.test/prov/source_record/#{id}?as_of=x#attr") ==
             {:ok, @bare}

    assert Ref.source_key("source_record:#{id}") == {:ok, @bare}
  end

  test "an address with a composite id decodes each pair" do
    id = "source=s;stream=t;external_id=a%2Fb;region=r"
    assert Ref.source_key("https://example.test/prov/source_record/#{id}") == {:ok, @bare}
    assert Ref.source_key("source_record:#{id}") == {:ok, @bare}
  end

  test "an address id's pairs in another order give the one canonical key" do
    assert Ref.source_key("source_record:region=r;external_id=a%2Fb;stream=t;source=s") ==
             {:ok, @bare}
  end

  test "a reference that is not exactly the four keys is refused" do
    assert {:error, _} = Ref.source_key("source=s;stream=t;region=r")
    assert {:error, _} = Ref.source_key("source=s;stream=t;external_id=;region=r")
    assert {:error, _} = Ref.source_key("source=s;stream=t;external_id=e;region=r;extra=1")
    assert {:error, _} = Ref.source_key("just text")
    assert {:error, _} = Ref.source_key(7)
  end

  test "the digest is of the unique keys, sorted" do
    assert Ref.digest(["b", "a", "b"]) == Ref.digest(["a", "b"])
  end
end
