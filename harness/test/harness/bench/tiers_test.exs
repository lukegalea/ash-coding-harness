defmodule Harness.Bench.TiersTest do
  use ExUnit.Case, async: true

  alias Harness.Bench.Tiers

  test "parses ticket, tier and basis; comments and the header are skipped" do
    text =
      "# a comment\nticket\ttier\tbasis\nf1\teasy\tsolved by every draw\nf2\thard\tnobody solves it\n"

    assert %{"f1" => %{tier: "easy", basis: "solved by every draw"}, "f2" => %{tier: "hard"}} =
             Tiers.parse(text)
  end

  test "an unknown tier or a repeated ticket is refused" do
    assert_raise ArgumentError, ~r/tier "medium"/, fn -> Tiers.parse("f1\tmedium\tx\n") end

    assert_raise ArgumentError, ~r/f1 is listed twice/, fn ->
      Tiers.parse("f1\teasy\tx\nf1\thard\ty\n")
    end
  end

  test "tickets/2 selects by tier, sorted" do
    tiers = Tiers.parse("b\thard\tx\na\tdiscriminating\tx\nc\teasy\tx\n")
    assert Tiers.tickets(tiers, ["discriminating", "hard"]) == ["a", "b"]
  end

  @bench Path.expand("../../../missions/m1-ash-bench", __DIR__)

  # The bench is hidden from a bench worktree (its suite runs this file too): nothing to check there.
  test "the committed tiers cover the 25 tickets of the v2 + v3 sets once, each with a real tier" do
    if File.exists?(Path.join(@bench, "tiers.tsv")) do
      tiers = Tiers.read()
      assert map_size(tiers) == 25
      assert Enum.all?(Map.values(tiers), &(&1.tier in Tiers.names()))
      assert Enum.all?(Map.values(tiers), &(String.length(&1.basis) > 10))

      for t <- Map.keys(tiers),
          do: assert(File.exists?(Path.join(@bench, "tickets/#{t}.md")), "#{t} has no ticket")
    end
  end
end
