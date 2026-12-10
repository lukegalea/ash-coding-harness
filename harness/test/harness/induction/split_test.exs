defmodule Harness.Induction.SplitTest do
  use ExUnit.Case, async: true

  alias Harness.Induction.Split

  @ids for i <- 1..40, do: "case-#{String.pad_leading(Integer.to_string(i), 2, "0")}"

  describe "assign/2" do
    test "the same key draws the same side on every call" do
      sides =
        for key <- Enum.map(?a..?z, &<<&1>>) do
          key
          |> then(
            &[Split.assign(&1), Split.assign(&1, salt: "other"), Split.assign(&1, salt: "other")]
          )
        end

      # Under one salt the draw is stable; a different salt is a different draw.
      for [plain, s1, s2] <- sides do
        assert s1 == s2
        assert plain in [:optimise, :calibration, :test]
        assert s1 in [:optimise, :calibration, :test]
      end
    end

    test "a blank key raises" do
      assert_raise ArgumentError, ~r/blank/, fn -> Split.assign("  ") end
    end

    test "bad weights raise" do
      assert_raise ArgumentError, ~r/weights/, fn ->
        Split.assign("a", weights: [optimise: 50, calibration: 50, test: 50])
      end

      assert_raise ArgumentError, ~r/weights/, fn ->
        Split.assign("a", weights: [optimise: -1, calibration: 51, test: 50])
      end
    end
  end

  describe "partition/2" do
    test "every id lands on exactly one side and the manifest re-verifies" do
      assert {:ok, partition} = Split.partition(@ids)
      assert Split.verify(partition) == :ok

      sided =
        for side <- Split.splits(), id <- Map.fetch!(partition, side), do: {id, side}

      assert length(sided) == 40
      assert sided |> MapSet.new() |> MapSet.size() == 40

      for side <- Split.splits() do
        hash = partition.manifest["#{side}_split_hash"]
        # the audit side is never drawn, so its hash reads nil
        if side == :audit do
          assert hash == nil
        else
          assert hash == Split.digest(partition[side])
        end
      end

      assert partition.manifest["counts"] |> Map.values() |> Enum.sum() == 40
      assert partition.manifest["disjoint"] == true
      assert partition.manifest["minimum_held_out"] == 10
    end

    test "audit ids leave the draw" do
      assert {:ok, partition} = Split.partition(@ids, audit_ids: ["case-01", "case-02"])

      assert partition.audit == ["case-01", "case-02"]

      for side <- [:optimise, :calibration, :test] do
        refute "case-01" in partition[side]
        refute "case-02" in partition[side]
      end

      assert partition.manifest["audit_split_hash"] == Split.digest(partition.audit)
      assert partition.manifest["counts"]["audit"] == 2
      assert Split.verify(partition) == :ok
    end

    test "draw errors, in order" do
      assert Split.partition([]) == {:error, :empty_ids}
      assert Split.partition(["b", "a", "b"]) == {:error, {:duplicate_ids, ["b"]}}
      assert Split.partition(@ids, audit_ids: ["zz"]) == {:error, {:unknown_audit_ids, ["zz"]}}

      assert Split.partition(["a", "b", "c"], weights: [optimise: 100, calibration: 0, test: 0]) ==
               {:error, :empty_calibration_split}
    end

    test "empty optimise and test sides are refused in side order" do
      assert Split.partition(["a"], weights: [optimise: 0, calibration: 100, test: 0]) ==
               {:error, :empty_optimise_split}

      # enough ids that the draw populates optimise and calibration, leaving test empty
      letters = Enum.map(?a..?z, &<<&1>>)

      assert {:error, :empty_test_split} =
               Split.partition(letters, weights: [optimise: 50, calibration: 50, test: 0])
    end
  end

  describe "verify/1" do
    test "a shared id is a split_overlap finding" do
      {:ok, partition} = Split.partition(@ids)

      tampered =
        partition
        |> Map.update!(:calibration, &["case-01" | &1])
        |> update_manifest()

      assert {:error, [%{finding: :split_overlap, message: message}]} = Split.verify(tampered)
      assert message =~ "optimise and calibration"
    end

    test "an altered hash is a split_hash_mismatch finding" do
      {:ok, partition} = Split.partition(@ids)

      tampered =
        Map.update!(
          partition,
          :manifest,
          &Map.put(&1, "calibration_split_hash", "sha256:deadbeef")
        )

      assert {:error, [%{finding: :split_hash_mismatch, message: message}]} =
               Split.verify(tampered)

      assert message =~ "calibration"
    end

    test "an audit side with ids must carry its digest, not nil" do
      {:ok, partition} = Split.partition(@ids, audit_ids: ["case-01"])
      tampered = Map.update!(partition, :manifest, &Map.put(&1, "audit_split_hash", nil))

      assert {:error, findings} = Split.verify(tampered)
      assert [%{finding: :split_hash_mismatch}] = findings
    end

    test "an empty audit side must read nil" do
      {:ok, partition} = Split.partition(@ids)
      tampered = Map.update!(partition, :manifest, &Map.put(&1, "audit_split_hash", "sha256:x"))

      assert {:error, [%{finding: :split_hash_mismatch}]} = Split.verify(tampered)
    end
  end

  describe "measure/2" do
    @outcomes [
      %{id: "1", predicted: [:x], actual: [:x]},
      %{id: "2", predicted: [:x], actual: [:x]},
      %{id: "3", predicted: [:x, :y], actual: [:x]},
      %{id: "4", predicted: [], actual: [:z]}
    ]

    test "sufficient evidence counts and scores" do
      measure = Split.measure(@outcomes, minimum_held_out: 4)

      assert measure["evidence"] == "sufficient"
      assert measure["measured"] == 4
      assert measure["minimum"] == 4
      assert measure["exact"] == 2
      assert measure["true_positive"] == 2
      assert measure["false_positive"] == 1
      assert measure["false_negative"] == 1
      assert measure["precision"] == "0.6667"
      assert measure["recall"] == "0.6667"
      assert measure["accuracy"] == "0.5"
    end

    test "no evidence is not a score" do
      measure = Split.measure(@outcomes, minimum_held_out: 5)

      assert measure["evidence"] == "insufficient"
      assert measure["measured"] == 4
      assert measure["minimum"] == 5

      for key <- ~w(exact true_positive false_positive false_negative precision recall accuracy) do
        assert measure[key] == nil
      end
    end

    test "a measured empty precision reads nil and an empty recall reads 0.0" do
      measure = Split.measure([%{id: "1", predicted: [], actual: [:z]}], minimum_held_out: 1)

      assert measure["precision"] == nil
      assert measure["recall"] == "0.0"
    end

    test "a perfect side reads accuracy 1" do
      measure = Split.measure([%{id: "1", predicted: [:a], actual: [:a]}], minimum_held_out: 1)
      assert measure["accuracy"] == "1"
    end
  end

  describe "digest/1" do
    test "order and duplicates do not change the digest" do
      assert Split.digest(["b", "a", "b"]) == Split.digest(["a", "b"])
      assert String.starts_with?(Split.digest(["a"]), "sha256:")
    end

    test "verify_disjoint/2" do
      assert Split.verify_disjoint(["a", "b"], ["c"]) == :ok
      assert Split.verify_disjoint(["a", "b"], ["b", "c"]) == {:error, {:split_overlap, ["b"]}}
    end
  end

  defp update_manifest(partition) do
    hashes =
      for side <- Split.splits() do
        ids = Map.fetch!(partition, side)
        {:"#{side}_split_hash", if(ids == [], do: nil, else: Split.digest(ids))}
      end

    manifest =
      partition.manifest
      |> Map.merge(Map.new(hashes, fn {k, v} -> {to_string(k), v} end))

    Map.put(partition, :manifest, manifest)
  end
end
