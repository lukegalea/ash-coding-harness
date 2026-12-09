defmodule Harness.Bench.Stats do
  @moduledoc """
  Paired statistics for the A/B bench .

  Two arms run the same (rep, ticket) cells, so the comparison is paired:
  only *discordant* cells carry information — `b` = cells arm A resolved
  and arm B did not, `c` = the reverse. Under "no difference" each
  discordant cell is a fair coin, so the evidence is the exact two-sided
  sign (binomial) test over `b + c` — McNemar's exact test.

  The plan's A5 classification (±3 resolved) stays the decision rule; this
  p-value is reported beside it so a 3-of-30 "win" that luck explains is
  visible as such. Pure functions; no I/O.
  """

  @typedoc "A cell key, e.g. {rep, ticket}, mapped to resolved?."
  @type cells :: %{optional(term()) => boolean()}

  @doc """
  Pairs two arms' cells on their shared keys.

  Returns `%{pairs: n, both: n, neither: n, b: n, c: n, p: float}` where
  `b` counts cells only `a` resolved and `c` cells only `b` resolved.
  Keys present in just one arm are ignored (an unpaired cell has no
  comparison).
  """
  @spec paired(cells(), cells()) :: map()
  def paired(a, b) when is_map(a) and is_map(b) do
    keys = a |> Map.keys() |> Enum.filter(&Map.has_key?(b, &1))

    tally =
      Enum.reduce(keys, %{both: 0, neither: 0, b: 0, c: 0}, fn k, acc ->
        case {Map.fetch!(a, k), Map.fetch!(b, k)} do
          {true, true} -> %{acc | both: acc.both + 1}
          {false, false} -> %{acc | neither: acc.neither + 1}
          {true, false} -> %{acc | b: acc.b + 1}
          {false, true} -> %{acc | c: acc.c + 1}
        end
      end)

    Map.merge(tally, %{pairs: length(keys), p: sign_test_p(tally.b, tally.c)})
  end

  @doc """
  Exact two-sided sign-test p-value for `b` successes against `c`.

  `p = min(1, 2 * P(X <= min(b, c)))`, `X ~ Binomial(b + c, 1/2)`.
  No discordant cells gives `1.0`.
  """
  @spec sign_test_p(non_neg_integer(), non_neg_integer()) :: float()
  def sign_test_p(b, c) when is_integer(b) and is_integer(c) and b >= 0 and c >= 0 do
    n = b + c

    if n == 0 do
      1.0
    else
      k = min(b, c)
      tail = Enum.reduce(0..k, 0, fn i, acc -> acc + binomial(n, i) end)
      min(1.0, 2 * tail / Integer.pow(2, n))
    end
  end

  defp binomial(n, k) when k > n - k, do: binomial(n, n - k)
  defp binomial(_n, 0), do: 1

  defp binomial(n, k) do
    Enum.reduce(1..k, 1, fn i, acc -> div(acc * (n - k + i), i) end)
  end
end
