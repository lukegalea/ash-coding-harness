# Stall census: how a run's model calls actually ended, appended beside the
# evidence so a failure that is a stall reads differently from a failure that
# is an answer. The interleaved clause A/B runs this after every ticket with
# the invocation's start time. (Not `scripts/model-call-census.sh`, which reads the
# whole journal's duration distribution to size the model-call stall limit.)
#
#   HARNESS_BENCH_CENSUS_SINCE=<unix seconds> HARNESS_BENCH_CENSUS_TAG=<tag> \
#   HARNESS_BENCH_CENSUS_PATH=<jsonl> mix run priv/bench/stall_census.exs
#
# `stalls_over_120s` counts calls that ran past the idle watchdog's scale (a
# stalled stream is failed by it after 2 minutes of silence); `by_finish` shows
# what the calls that did finish ended on.
since_raw =
  System.get_env("HARNESS_BENCH_CENSUS_SINCE") ||
    raise "set HARNESS_BENCH_CENSUS_SINCE (unix seconds)"

tag = System.get_env("HARNESS_BENCH_CENSUS_TAG", "")
path = System.get_env("HARNESS_BENCH_CENSUS_PATH")
since = DateTime.from_unix!(String.to_integer(since_raw))
owner = Harness.Execution.Identity.owner_actor()

# `filter_input` and a projected field list: the filter macro wants a
# compiled resource context a script does not have, and reading whole rows
# (the prompt and answer terms) over a busy table outlives the pool timeout.
calls =
  Harness.ModelCall
  |> Ash.Query.filter_input(%{started_at: %{greater_than: since}})
  |> Ash.Query.select([
    :id,
    :caller,
    :model,
    :status,
    :error,
    :started_at,
    :completed_at,
    :duration_us,
    :finish_reason,
    :usage,
    :attempt,
    :reasoning_cap,
    :cap_hit,
    :reasoning_est
  ])
  |> Ash.Query.sort(started_at: :asc)
  |> Ash.read!(actor: owner)

by_status =
  calls |> Enum.frequencies_by(& &1.status) |> Map.new(fn {k, v} -> {to_string(k), v} end)

by_finish = calls |> Enum.frequencies_by(fn c -> c.finish_reason || "none" end)
max_ms = calls |> Enum.map(&div(&1.duration_us || 0, 1000)) |> Enum.max(fn -> 0 end)
stalls = Enum.count(calls, &((&1.duration_us || 0) >= 120_000_000))

row = %{
  "tag" => tag,
  "since" => DateTime.to_iso8601(since),
  "calls" => length(calls),
  "by_status" => by_status,
  "by_finish" => by_finish,
  "stalls_over_120s" => stalls,
  "max_duration_ms" => max_ms
}

# The call-level readout of a reasoning-cap experiment, for every run, capped or not:
# `Harness.Bench.CapCensus` (output and reasoning tokens per call, cap hits, retries,
# estimator error).
row = Map.merge(row, Harness.Bench.CapCensus.summarize(calls))

json = Jason.encode!(row)
if path, do: File.write!(path, json <> "\n", [:append])
IO.puts(json)
