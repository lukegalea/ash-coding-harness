defmodule Harness.Induction.Split do
  @moduledoc """
  Gate 0: where a case sits, stated before anything is tuned.

  Anything a model touches — corpus, prompts, thresholds — is split into
  `:optimise`, `:calibration`, `:test` and `:audit` sides by a salted hash of
  the case id, so the same id lands on the same side in every process and
  every re-run. The `:audit` side is never drawn: it exists so a later
  programme can hold out cases nobody tuned against. The learner sees only
  `:optimise`; `:calibration` measures what the learner chose; `:test` is
  the person's yardstick.

  The partition is recorded as a manifest (string keys, JSON-safe) whose
  digests are computed by this module, so a record that cites a manifest can
  be re-verified against its side lists without trusting the writer.
  `measure/2` refuses to score at all when fewer outcomes arrived than the
  configured minimum: no evidence is not a score.

  The draw, digest and disjoint-check discipline now also ships upstream
  (`AshJudgments.Calibration.Splits`, ash_judgments #65 — the Gate 0
  upstream extraction, 2026-12-10). This module keeps its own
  byte-identical implementation for now: the upstream draw was found to
  place the same salt+key on different sides than the draws recorded in
  this repo's manifests, and recorded evidence stays continuous with the
  draws that produced it. Aligning the two is future work; until then a
  bump of the vendored package still brings its fixes and advisories.

  Pure: no config, no application env, no clock, no database.
  """

  @splits [:optimise, :calibration, :test, :audit]
  @draw_order [:optimise, :calibration, :test]
  @default_weights [optimise: 25, calibration: 50, test: 25]
  @default_salt "harness.induction.split.v1"
  @default_minimum_held_out 10
  @method "sha256(salt:key) as an unsigned big-endian integer mod 100, over cumulative weights; audit is never drawn"

  @type split :: :optimise | :calibration | :test | :audit
  @type partition :: %{
          optional(split()) => [String.t()],
          manifest: map()
        }
  @type outcome :: %{id: String.t(), predicted: [term()], actual: [term()]}

  @doc "The four sides, lowest draw order first."
  @spec splits() :: [split()]
  def splits, do: @splits

  @doc """
  The side `key` draws under `salt` and `weights`: the SHA-256 of
  `"salt:key"` read as an unsigned big-endian integer mod 100, walked over
  the cumulative weights in draw order. Deterministic across processes.
  """
  @spec assign(String.t(), keyword()) :: :optimise | :calibration | :test
  def assign(key, opts \\ []) when is_binary(key) do
    salt = Keyword.get(opts, :salt, @default_salt)
    weights = validate_weights!(Keyword.get(opts, :weights, @default_weights))

    if String.trim(key) == "" do
      raise ArgumentError, "a split key must not be blank"
    end

    bucket =
      :crypto.hash(:sha256, salt <> ":" <> key)
      |> :binary.decode_unsigned()
      |> rem(100)

    bounds = cumulative_bounds(weights)

    case Enum.find(bounds, fn {_split, upper} -> bucket < upper end) do
      {split, _upper} -> split
      nil -> :test
    end
  end

  @doc """
  `"sha256:" <> lower-case hex` over the ids stringified, uniqued, sorted
  and joined with newlines. Two sides are the same sides iff their digests
  are equal.
  """
  @spec digest(Enumerable.t()) :: String.t()
  def digest(ids) do
    payload = ids |> Enum.map(&to_string/1) |> Enum.uniq() |> Enum.sort() |> Enum.join("\n")
    "sha256:" <> Base.encode16(:crypto.hash(:sha256, payload), case: :lower)
  end

  @doc "The ids both sides carry, if any."
  @spec verify_disjoint(Enumerable.t(), Enumerable.t()) ::
          :ok | {:error, {:split_overlap, [String.t()]}}
  def verify_disjoint(a, b) do
    shared = MapSet.intersection(MapSet.new(a), MapSet.new(b)) |> MapSet.to_list() |> Enum.sort()

    if shared == [],
      do: :ok,
      else: {:error, {:split_overlap, shared}}
  end

  @doc """
  Draw every id onto a side and record the manifest. `:audit_ids` names ids
  that leave the draw entirely. Every side keeps the order of `ids`.
  """
  @spec partition([String.t()], keyword()) :: {:ok, partition()} | {:error, term()}
  def partition(ids, opts \\ [])

  def partition([], _opts), do: {:error, :empty_ids}

  def partition(ids, opts) when is_list(ids) do
    salt = Keyword.get(opts, :salt, @default_salt)
    weights = Keyword.get(opts, :weights, @default_weights)
    audit_ids = Keyword.get(opts, :audit_ids, [])
    minimum = Keyword.get(opts, :minimum_held_out, @default_minimum_held_out)

    with :ok <- duplicate_check(ids),
         {:ok, audit_ids} <- audit_check(audit_ids, ids) do
      draw_opts = [salt: salt, weights: weights]
      {drawn, audit} = Enum.split_with(ids, &(&1 not in audit_ids))

      sides =
        Enum.reduce(drawn, %{optimise: [], calibration: [], test: []}, fn id, acc ->
          Map.update!(acc, assign(id, draw_opts), &[id | &1])
        end)
        |> Map.new(fn {side, reversed} -> {side, Enum.reverse(reversed)} end)
        |> Map.put(:audit, audit)

      for side <- @draw_order, sides[side] == [] do
        throw({:error, :"empty_#{side}_split"})
      end

      manifest = %{
        "disjoint" => true,
        "method" => @method,
        "salt" => salt,
        "weights" =>
          weights |> validate_weights!() |> Map.new(fn {k, v} -> {to_string(k), v} end),
        "minimum_held_out" => minimum,
        "optimise_split_hash" => digest(sides.optimise),
        "calibration_split_hash" => digest(sides.calibration),
        "test_split_hash" => digest(sides.test),
        "audit_split_hash" => if(sides.audit == [], do: nil, else: digest(sides.audit)),
        "counts" => Map.new(@splits, fn side -> {to_string(side), length(sides[side])} end)
      }

      {:ok, Map.put(sides, :manifest, manifest)}
    end
  catch
    {:error, _} = error -> error
  end

  @doc """
  Re-verify a partition against its own manifest: every pair of sides
  disjoint, every side's digest the manifest's hash (an empty audit side
  must read `nil`). `:ok`, or `{:error, findings}`.
  """
  @spec verify(partition()) :: :ok | {:error, [%{finding: atom(), message: String.t()}]}
  def verify(%{manifest: manifest} = partition) when is_map(manifest) do
    overlaps =
      for {a, i} <- Enum.with_index(@splits),
          b <- Enum.drop(@splits, i + 1),
          {a_ids, b_ids} = {Map.get(partition, a, []), Map.get(partition, b, [])},
          shared =
            MapSet.intersection(MapSet.new(a_ids), MapSet.new(b_ids))
            |> MapSet.to_list()
            |> Enum.sort(),
          shared != [] do
        %{finding: :split_overlap, message: "#{a} and #{b} share #{inspect(shared)}"}
      end

    mismatches =
      for side <- @splits do
        side_ids = Map.get(partition, side, [])
        expected = if(side_ids == [], do: nil, else: digest(side_ids))
        recorded = manifest["#{side}_split_hash"]

        if recorded != expected do
          %{
            finding: :split_hash_mismatch,
            message:
              "#{side} hashes to #{inspect(expected)} but the manifest records " <>
                inspect(recorded)
          }
        end
      end
      |> Enum.reject(&is_nil/1)

    case overlaps ++ mismatches do
      [] -> :ok
      findings -> {:error, findings}
    end
  end

  @doc """
  Count what the measured side shows. Each outcome is judged whole: an
  outcome whose predicted and actual sets are equal counts a
  `true_positive`; one carrying a prediction outside its actual counts a
  `false_positive`; one missing something actual counts a
  `false_negative` (an outcome may carry both a false positive and a false
  negative). `exact` counts the outcomes whose sorted unique lists are
  equal. Fewer outcomes than `:minimum_held_out` reads `"insufficient"`
  with every ratio `nil`: no evidence is not a score. Ratios are decimals
  rounded to four places and never floats.
  """
  @spec measure([outcome()], keyword()) :: map()
  def measure(outcomes, opts \\ []) when is_list(outcomes) do
    minimum = Keyword.get(opts, :minimum_held_out, @default_minimum_held_out)
    measured = length(outcomes)

    {tp, fp, fn_} =
      Enum.reduce(outcomes, {0, 0, 0}, fn outcome, {tp, fp, fn_} ->
        predicted = MapSet.new(outcome.predicted)
        actual = MapSet.new(outcome.actual)
        extras = MapSet.size(MapSet.difference(predicted, actual))
        missing = MapSet.size(MapSet.difference(actual, predicted))

        {tp + boolean(extras == 0 and missing == 0), fp + boolean(extras > 0),
         fn_ + boolean(missing > 0)}
      end)

    exact =
      Enum.count(outcomes, fn outcome ->
        Enum.uniq(outcome.predicted) |> Enum.sort() == Enum.uniq(outcome.actual) |> Enum.sort()
      end)

    shape = %{
      "evidence" => if(measured >= minimum, do: "sufficient", else: "insufficient"),
      "measured" => measured,
      "minimum" => minimum,
      "exact" => exact,
      "true_positive" => tp,
      "false_positive" => fp,
      "false_negative" => fn_,
      "precision" => ratio(tp, tp + fp),
      "recall" => ratio(tp, tp + fn_),
      "accuracy" => ratio(exact, measured)
    }

    if shape["evidence"] == "insufficient" do
      Map.new(shape, fn {k, v} ->
        {k, if(k in ["evidence", "measured", "minimum"], do: v, else: nil)}
      end)
    else
      shape
    end
  end

  # -- helpers ---------------------------------------------------------------

  defp boolean(true), do: 1
  defp boolean(false), do: 0

  defp cumulative_bounds(weights) do
    {pairs, _} =
      Enum.map_reduce(@draw_order, 0, fn side, acc ->
        upper = acc + Keyword.fetch!(weights, side)
        {{side, upper}, upper}
      end)

    pairs
  end

  defp validate_weights!(weights) do
    unless Keyword.keyword?(weights) and
             Enum.sort(Keyword.keys(weights)) == Enum.sort(@draw_order) and
             Enum.all?(weights, fn {_k, v} -> is_integer(v) and v >= 0 end) and
             Keyword.values(weights) |> Enum.sum() == 100 do
      raise ArgumentError,
            "weights must be three non-negative integers for #{inspect(Enum.sort(@draw_order))} summing to 100, " <>
              "got #{inspect(weights)}"
    end

    Enum.map(@draw_order, &{&1, Keyword.fetch!(weights, &1)})
  end

  defp duplicate_check(ids) do
    case ids -- Enum.uniq(ids) do
      [] -> :ok
      dups -> {:error, {:duplicate_ids, Enum.uniq(dups) |> Enum.sort()}}
    end
  end

  defp audit_check(audit_ids, ids) do
    unknown = audit_ids -- ids

    if unknown == [],
      do: {:ok, audit_ids},
      else: {:error, {:unknown_audit_ids, Enum.uniq(unknown) |> Enum.sort()}}
  end

  defp ratio(_numerator, 0), do: nil

  defp ratio(numerator, denominator) do
    Decimal.div(Decimal.new(numerator), Decimal.new(denominator))
    |> Decimal.round(4)
    |> render_ratio()
  end

  # Strip trailing zeros entirely ("1.0000" reads "1"), except a zero reads
  # "0.0" so a measured-but-empty ratio still reads as a decimal.
  defp render_ratio(decimal) do
    string = Decimal.to_string(decimal)

    if Decimal.eq?(decimal, 0) do
      "0.0"
    else
      if String.contains?(string, ".") do
        string |> String.trim_trailing("0") |> String.trim_trailing(".")
      else
        string
      end
    end
  end
end
