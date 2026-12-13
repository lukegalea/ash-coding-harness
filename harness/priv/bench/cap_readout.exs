# The call-level readout of a reasoning-cap fire: reads the census-<rep>.jsonl files an
# interleaved fire appends (scripts/bench-ab.sh, one record per run, tagged <rep>.<ticket>.<arm>) and
# prints, per arm, output and reasoning tokens per call, the share of calls that hit the cap, the
# retries after it, and the estimator's error against the provider's own reasoning_tokens.
#
#   mix run --no-start priv/bench/cap_readout.exs acceptance/ab/census-draw1.jsonl ...
paths = System.argv()

if paths == [] do
  IO.puts(:stderr, "usage: cap_readout.exs <census.jsonl...>")
  System.halt(2)
end

records =
  for path <- paths,
      line <- path |> File.read!() |> String.split("\n", trim: true),
      {:ok, record} <- [Jason.decode(line)],
      do: record

records |> Harness.Bench.CapCensus.aggregate() |> Harness.Bench.CapCensus.format() |> IO.puts()
