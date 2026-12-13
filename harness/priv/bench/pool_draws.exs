# Pools repeated draws of one arm pair into one paired table (no model call, no database).
#
#   mix run --no-start priv/bench/pool_draws.exs --base harness-shell --test harness \
#       [--draws draw-1,draw-2,draw-3] [--tickets f5-note-pin,...] [--iterations 10000] [--seed 1] \
#       [--tiers missions/m1-ash-bench/tiers.tsv] <tsv...>
#
#   mix run --no-start priv/bench/pool_draws.exs --repeat harness --draws draw 15,draw 18 [--tiers FILE] <tsv...>
#       the draw-to-draw noise of ONE arm (the same tickets drawn again), no second arm needed
#
# Reads the 16-column TSVs scripts/bench-ab.sh writes (acceptance/ab/*.tsv); the draw label is the
# `rep` column. See Harness.Bench.Pool for what is counted and the small-sample caveat, which is
# printed with every table.
{opts, files, _} =
  OptionParser.parse(System.argv(),
    strict: [
      base: :string,
      test: :string,
      repeat: :string,
      tiers: :string,
      draws: :string,
      tickets: :string,
      iterations: :integer,
      seed: :integer
    ]
  )

csv = fn
  nil -> nil
  s -> String.split(s, ",", trim: true)
end

if (opts[:repeat] == nil and (opts[:base] == nil or opts[:test] == nil)) or files == [] do
  IO.puts(
    :stderr,
    "usage: pool_draws.exs (--base ARM --test ARM | --repeat ARM) [--draws a,b] [--tickets x,y] [--iterations N] [--seed N] [--tiers FILE] <tsv...>"
  )

  System.halt(2)
end

rows = Harness.Bench.Pool.read(files)
tiers = if opts[:tiers], do: Harness.Bench.Tiers.read(opts[:tiers]), else: %{}

if opts[:repeat] do
  rows
  |> Harness.Bench.Pool.repeat(opts[:repeat],
    draws: csv.(opts[:draws]),
    tickets: csv.(opts[:tickets])
  )
  |> Harness.Bench.Pool.format_repeat(tiers)
  |> IO.puts()

  System.halt(0)
end

result =
  Harness.Bench.Pool.pool(rows, opts[:base], opts[:test],
    draws: csv.(opts[:draws]),
    tickets: csv.(opts[:tickets]),
    iterations: opts[:iterations] || 10_000,
    seed: opts[:seed] || 1
  )

IO.puts(Harness.Bench.Pool.format(result, tiers))
