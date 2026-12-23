defmodule Fixture.AddressTest do
  @moduledoc """
  The form the asker's records cite evidence in: a landed row's key written as an
  `AshProvenance.Address`, and the answer type that makes an answer cite.
  """
  use ExUnit.Case, async: true

  alias Fixture.Ask.{Address, Answer}

  @base "https://toollib.example/seed-1"
  @key "source=toollib;stream=loans;external_id=L000002;region=main"
  # The key's pairs sorted by key: the one canonical text the grader reads (cq README).
  @id "external_id=L000002;region=main;source=toollib;stream=loans"

  describe "an address" do
    test "is the landed row's key as composite id pairs, sorted by key, typed by its stream" do
      assert {:ok, text} = Address.of_key(@key, @base)
      assert text == "#{@base}/loan/#{@id}"

      assert {:ok, parsed} = AshProvenance.Address.parse(text, base: @base)
      assert parsed.type == "loan"

      assert parsed.id == [
               {"external_id", "L000002"},
               {"region", "main"},
               {"source", "toollib"},
               {"stream", "loans"}
             ]
    end

    test "encodes a key part outside the unreserved set, so the text has one reading" do
      key = "source=toollib;stream=tools;external_id=T 1/a;region=main"
      assert {:ok, text} = Address.of_key(key, @base)
      assert text =~ "external_id=T%201%2Fa"

      assert {:ok, %{id: [{"external_id", "T 1/a"}, _, _, _]}} =
               AshProvenance.Address.parse(text, base: @base)
    end

    test "is not made for anything but a source key of a known stream" do
      for not_a_key <- [
            "T0001",
            "7c7bae00-ea79-4a4f-830d-b37ebd88557b",
            "stream=loans;source=toollib;external_id=L1;region=main",
            "source=toollib;stream=loans;external_id=;region=main",
            "#{@base}/loan/#{@id}",
            7
          ] do
        assert {:error, _} = Address.of_key(not_a_key, @base), inspect(not_a_key)
      end

      assert {:error, why} =
               Address.of_key("source=toollib;stream=fines;external_id=F1;region=main", @base)

      assert why =~ "no address type"
    end

    test "rewrite turns every source key in a value into its address, and leaves the rest" do
      tool = "source=toollib;stream=tools;external_id=T0001;region=main"
      tool_id = "external_id=T0001;region=main;source=toollib;stream=tools"

      assert Address.rewrite([tool, "T0002", 3], @base) ==
               ["#{@base}/tool/#{tool_id}", "T0002", 3]

      assert Address.rewrite(%{"answer" => [%{"tool" => tool}], "refs" => [@key]}, @base) ==
               %{
                 "answer" => [%{"tool" => "#{@base}/tool/#{tool_id}"}],
                 "refs" => ["#{@base}/loan/#{@id}"]
               }
    end

    test "the slice base is one path segment under the configured authority" do
      assert Address.base("seed-1") == {:ok, @base}
      assert {:error, _} = Address.base("seed 1")
      assert {:error, _} = Address.base("a/b")
      assert {:error, _} = Address.base(nil)
    end
  end

  describe "an answer" do
    test "that is not a gap and not empty must cite" do
      assert {:error, why} = Answer.check(%{"answer" => 40, "refs" => [], "gap" => nil})
      assert why =~ ~s("refs" is empty: cite the source_record_id)

      assert {:ok, _} = Answer.check(%{"answer" => 40, "refs" => [@key], "gap" => nil})
      assert {:ok, _} = Answer.check(%{"answer" => 0, "refs" => [], "gap" => nil})
      assert {:ok, _} = Answer.check(%{"answer" => [], "refs" => [], "gap" => nil})
      assert {:ok, _} = Answer.check(%{"answer" => nil, "refs" => [], "gap" => "not_recorded"})
    end

    test "cites source keys as the rows show them, nothing else" do
      for ref <- ["T0001", "7c7bae00-ea79-4a4f-830d-b37ebd88557b", "#{@base}/loan/#{@key}"] do
        assert {:error, why} = Answer.check(%{"answer" => 1, "refs" => [ref], "gap" => nil})
        assert why =~ "source_record_id as the rows show it"
      end
    end

    test "read without the citing rule, for what a refused run said" do
      assert {:ok, %{"answer" => 40, "refs" => []}} =
               Answer.check(%{"answer" => 40, "refs" => [], "gap" => nil}, cites?: false)

      assert {:error, _} = Answer.check(%{"answer" => 40}, cites?: false)
    end
  end
end
