# Peak model input per run, for named bench runs (`RUN_PEAKS=<run key>,...`), from the journaled
# usage of the run-loop calls (the provider's own `input_tokens`). The paired reasoning-replay A/B
# reads it next to the fire's rows.
#
#   RUN_PEAKS=bench-f10-note-share-1797701431,... PGPORT=5444 mix run priv/bench/run_peaks.exs
import Ecto.Query

names = System.fetch_env!("RUN_PEAKS") |> String.split(",", trim: true)

for name <- names do
  ids =
    Harness.Repo.all(from(r in "runs", where: r.run_key == ^name, select: type(r.id, :string)))

  inputs =
    for id <- ids,
        m <-
          Harness.Repo.all(
            from(m in "model_calls",
              where: like(m.caller, ^"run:#{id}:%") and not is_nil(m.usage),
              order_by: m.started_at,
              select: m.usage
            )
          ),
        %{input_tokens: n} when is_integer(n) <- [:erlang.binary_to_term(m)],
        do: n

  IO.puts(
    "PEAK #{name} runs=#{length(ids)} calls=#{length(inputs)} " <>
      "peak=#{Enum.max(inputs, fn -> 0 end)} last=#{List.last(inputs) || 0} " <>
      "at10=#{Enum.at(inputs, 9) || "-"} at30=#{Enum.at(inputs, 29) || "-"} at60=#{Enum.at(inputs, 59) || "-"}"
  )
end
