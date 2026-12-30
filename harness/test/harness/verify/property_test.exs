defmodule Harness.Verify.PropertyTest do
  @moduledoc false
  # Not async: the seed-from-environment test mutates the process environment.
  use ExUnit.Case, async: false

  alias Harness.Verify.{Counterexample, Property}

  describe "check/4" do
    test "a holding property answers :ok" do
      assert Property.check("holds", StreamData.positive_integer(), fn n -> n > 0 end) == :ok
    end

    test "a false property answers the minimal counterexample, and its token round-trips" do
      assert {:error, counterexample} =
               Property.check("false property", StreamData.positive_integer(), fn n -> n > 5 end,
                 seed: 1234
               )

      assert counterexample.property == "false property"
      assert counterexample.seed == 1234
      # the smallest failing value of positive_integer() under `n > 5`
      assert counterexample.shrunk == 1
      assert is_integer(counterexample.shrink_steps)

      assert {property, seed} = Counterexample.from_token(counterexample.replay)
      assert property == "false property"
      assert seed == 1234
    end

    test "a verdict property carries observed and expected through the shrink" do
      assert {:error, counterexample} =
               Property.check(
                 "verdict property",
                 StreamData.positive_integer(),
                 fn n ->
                   if n > 5,
                     do: {:ok, n},
                     else: {:error, %{input: n, observed: n, expected: "above 5"}}
                 end,
                 seed: 7
               )

      assert counterexample.shrunk == 1
      assert counterexample.observed == 1
      assert counterexample.expected == "above 5"
    end

    test "the seed comes from HARNESS_PROPERTY_SEED when set and no seed is given" do
      System.put_env("HARNESS_PROPERTY_SEED", "4242")

      try do
        assert {:error, counterexample} =
                 Property.check("env seeded", StreamData.positive_integer(), fn _ -> false end)

        assert counterexample.seed == 4242
      after
        System.delete_env("HARNESS_PROPERTY_SEED")
      end
    end

    test "a counterexample is appended to the evidence file when one is given" do
      dir = Harness.TestTmp.setup_dir("verify-evidence")
      path = Path.join(dir, "counterexamples.jsonl")

      assert {:error, counterexample} =
               Property.check("recorded", StreamData.positive_integer(), fn _ -> false end,
                 seed: 99,
                 evidence_path: path
               )

      assert File.read!(path) == Counterexample.evidence_line(counterexample)
      assert Jason.decode!(File.read!(path))["replay"] == counterexample.replay
    end

    test "no evidence file is written when none is configured" do
      assert {:error, _} =
               Property.check("unrecorded", StreamData.positive_integer(), fn _ -> false end,
                 seed: 5
               )
    end
  end

  describe "tokens" do
    test "from_token/1 raises for garbage and for terms that are not tokens" do
      assert_raise ArgumentError, fn -> Counterexample.from_token("garbage") end

      not_a_token = Base.url_encode64(:erlang.term_to_binary({:other, :shape}), padding: false)

      assert_raise ArgumentError, fn -> Counterexample.from_token(not_a_token) end
    end
  end
end
