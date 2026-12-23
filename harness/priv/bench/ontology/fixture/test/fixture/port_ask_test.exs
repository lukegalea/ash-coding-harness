defmodule Fixture.Port.AskTest do
  use ExUnit.Case, async: true

  alias Fixture.Port.Ask

  @wording %{
    "CQ-1.01" => "When was {item} last received?",
    "CQ-1.07" => "Which events touched {document} between {window.from} and {window.to}?"
  }

  describe "request/1" do
    test "takes the cq-id and the parameters object" do
      assert {:ok, {"CQ-1.01", %{"item" => "x"}}} = Ask.request(["CQ-1.01", ~s({"item":"x"})])
    end

    test "refuses anything that is not one JSON object, or the wrong number of arguments" do
      for argv <- [
            ["CQ-1.01", "[1]"],
            ["CQ-1.01", "nope"],
            ["CQ-1.01"],
            [],
            ["", "{}"],
            ["a", "{}", "b"]
          ] do
        assert {:error, {:invalid_params, _}} = Ask.request(argv)
      end
    end
  end

  describe "realise/3" do
    test "fills each hole, dotted paths included" do
      params = %{
        "document" => "https://p2p.invalid/s/document/D1",
        "window" => %{"from" => "2024-01-01", "to" => "2024-02-01"}
      }

      assert {:ok, text} = Ask.realise(@wording, "CQ-1.07", params)

      assert text ==
               "Which events touched https://p2p.invalid/s/document/D1 between 2024-01-01 and 2024-02-01?"
    end

    test "a cq-id the wording does not hold is unknown_subject" do
      assert {:error, {:unknown_subject, _}} = Ask.realise(@wording, "CQ-9.99", %{})
    end

    test "a hole the parameters cannot fill is invalid_params, never asked with a hole" do
      for params <- [%{}, %{"item" => ""}, %{"item" => %{"a" => 1}}, %{"item" => nil}] do
        assert {:error, {:invalid_params, message}} = Ask.realise(@wording, "CQ-1.01", params)
        assert message =~ "item"
      end

      assert {:error, {:invalid_params, _}} =
               Ask.realise(@wording, "CQ-1.07", %{"document" => "d", "window" => %{"from" => "a"}})
    end

    test "integers fill a hole" do
      assert {:ok, "n is 3"} = Ask.realise(%{"c" => "n is {n}"}, "c", %{"n" => 3})
    end
  end

  describe "output/1" do
    test "an answer prints its value and its cited addresses, once each" do
      record = %{
        "answer" => %{"answer" => "2024-03-01T00:00:00Z", "refs" => ["a", "b", "a"], "gap" => nil}
      }

      assert Ask.output(record) == %{"answer" => "2024-03-01T00:00:00Z", "evidence" => ["a", "b"]}
    end

    test "a gap prints a null answer, no evidence and the kind" do
      record = %{"answer" => %{"answer" => nil, "refs" => [], "gap" => "not_recorded"}}
      assert Ask.output(record) == %{"answer" => nil, "evidence" => [], "gap" => "not_recorded"}
    end

    test "a record with no answer is a failed gap, never a guess" do
      assert Ask.output(%{"answer" => nil}) == %{
               "answer" => nil,
               "evidence" => [],
               "gap" => "failed"
             }

      assert Ask.output(%{}) == %{"answer" => nil, "evidence" => [], "gap" => "failed"}
    end

    test "the same record prints the same bytes" do
      record = %{"answer" => %{"answer" => 3, "refs" => ["x"], "gap" => nil}}
      assert Jason.encode!(Ask.output(record)) == Jason.encode!(Ask.output(record))
    end
  end

  describe "error/2" do
    test "exit codes follow the contract" do
      assert {2, json} = Ask.error(:invalid_params, "m")
      assert Jason.decode!(json) == %{"error" => %{"code" => "invalid_params", "message" => "m"}}
      assert {4, _} = Ask.error(:unknown_subject, "m")
      assert {1, _} = Ask.error(:internal, "m")
    end

    test "a code outside the three is refused" do
      assert_raise FunctionClauseError, fn -> Ask.error(:not_authorised, "m") end
    end
  end
end
