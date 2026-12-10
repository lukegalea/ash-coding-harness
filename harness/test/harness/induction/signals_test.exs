defmodule Harness.Induction.SignalsTest do
  use ExUnit.Case, async: true

  alias Harness.Induction.Record
  alias Harness.Induction.Signals

  @manifest %{
    "disjoint" => true,
    "method" => "sha256",
    "salt" => "test",
    "weights" => %{"optimise" => 25, "calibration" => 50, "test" => 25},
    "minimum_held_out" => 1,
    "optimise_split_hash" => "sha256:aaa",
    "calibration_split_hash" => "sha256:bbb",
    "test_split_hash" => "sha256:ccc",
    "audit_split_hash" => nil,
    "counts" => %{"optimise" => 3, "calibration" => 1, "test" => 1, "audit" => 0}
  }

  @optimise %{
    "evidence" => "sufficient",
    "measured" => 3,
    "minimum" => 1,
    "exact" => 3,
    "true_positive" => 3,
    "false_positive" => 0,
    "false_negative" => 0,
    "precision" => "1",
    "recall" => "1",
    "accuracy" => "1"
  }

  def proposed_payload do
    %{
      signal_id: Ash.UUIDv7.generate(),
      space: :laws,
      candidate_key: "laws:abc123",
      candidate_digest: String.duplicate("a", 64),
      complexity: 2,
      proposer: :mine_tokens,
      generation: 1,
      candidate: %{"kind" => "line", "all" => ["Repo.query!"], "none" => [], "window" => nil}
    }
  end

  def evaluated_payload do
    %{
      signal_id: Ash.UUIDv7.generate(),
      space: :laws,
      candidate_key: "laws:abc123",
      candidate_digest: String.duplicate("a", 64),
      seed: 7,
      options_digest: String.duplicate("b", 64),
      corpus_digest: String.duplicate("c", 64),
      split: @manifest,
      optimise: @optimise,
      calibration: nil
    }
  end

  def claimed_payload(overrides \\ []) do
    Map.merge(
      %{
        signal_id: Ash.UUIDv7.generate(),
        space: :laws,
        candidate_key: "laws:abc123",
        evaluation_digest: String.duplicate("d", 64),
        level: :held_out_measurement,
        calibrated?: false,
        unknown_share: nil,
        split: @manifest
      },
      Map.new(overrides)
    )
  end

  test "each constructor builds its record from a full payload" do
    assert {:ok, %Signals.CandidateProposed{}} = Signals.CandidateProposed.new(proposed_payload())

    assert {:ok, %Signals.CandidateEvaluated{}} =
             Signals.CandidateEvaluated.new(evaluated_payload())

    assert {:ok, %Signals.AssuranceClaimed{}} = Signals.AssuranceClaimed.new(claimed_payload())

    assert {:ok, %Signals.CandidateActivated{}} =
             Signals.CandidateActivated.new(%{
               signal_id: Ash.UUIDv7.generate(),
               space: :laws,
               candidate_key: "laws:abc123",
               evaluation_digest: String.duplicate("d", 64),
               activated_by: "a person"
             })
  end

  test "the vocabularies are closed" do
    assert {:error, _} =
             Signals.CandidateProposed.new(%{proposed_payload() | space: :everything})

    assert {:error, _} =
             Signals.AssuranceClaimed.new(claimed_payload(level: :bogus))

    assert {:error, _} =
             Signals.AssuranceClaimed.new(claimed_payload() |> Map.delete(:split))

    assert {:error, _} =
             Signals.CandidateEvaluated.new(evaluated_payload() |> Map.delete(:split))
  end

  test "calibration is optional and the ladder is one vocabulary" do
    assert {:ok, %Signals.CandidateEvaluated{calibration: nil}} =
             Signals.CandidateEvaluated.new(evaluated_payload())

    for level <- Signals.levels() do
      assert {:ok, %Signals.AssuranceClaimed{level: ^level}} =
               Signals.AssuranceClaimed.new(claimed_payload(level: level))
    end
  end

  test "a signal survives dump and load with its values intact" do
    {:ok, signal} = Signals.CandidateEvaluated.new(evaluated_payload())

    assert {:ok, [dumped]} = Ash.Signals.dump(Signals, :candidate_evaluated, [signal])

    assert {:ok, [loaded]} = Ash.Signals.load(Signals, :candidate_evaluated, [dumped])

    for field <- [
          :space,
          :candidate_key,
          :candidate_digest,
          :seed,
          :options_digest,
          :corpus_digest
        ] do
      assert Map.fetch!(loaded, field) == Map.fetch!(signal, field)
    end

    assert loaded.optimise == signal.optimise
    assert loaded.split == signal.split
  end

  describe "Record.digest/1" do
    test "two evaluations differing only in signal_id share a digest" do
      {:ok, one} = Signals.CandidateEvaluated.new(evaluated_payload())
      {:ok, two} = Signals.CandidateEvaluated.new(evaluated_payload())

      assert one.signal_id != two.signal_id
      assert Record.digest(one) == Record.digest(two)
    end

    test "a different seed changes the digest" do
      {:ok, one} = Signals.CandidateEvaluated.new(evaluated_payload())
      {:ok, two} = Signals.CandidateEvaluated.new(%{evaluated_payload() | seed: 8})

      assert Record.digest(one) != Record.digest(two)
    end

    test "digests read as 64 lower-case hex characters" do
      {:ok, one} = Signals.CandidateEvaluated.new(evaluated_payload())
      assert Regex.match?(~r/^[0-9a-f]{64}$/, Record.digest(one))
    end
  end

  test "Record.key/2 names the space and the digest head" do
    assert key = Record.key(:laws, %{some: "payload"})
    assert String.starts_with?(key, "laws:")
    assert byte_size(key) == byte_size("laws:") + 16
  end

  test "Record.decimal/1 renders ratios" do
    assert Record.decimal(0.5) == "0.5"
    assert Record.decimal(1.0) == "1.0"
    assert Record.decimal(0.125) == "0.125"
    assert Record.decimal(nil) == nil
    assert Record.decimal(Decimal.new("0.666666")) == "0.6667"
  end
end
