# The business exemplar's end-to-end run (docs/design/2026-12-12-business-exemplar.md).
# Not part of the suite: it calls real models (the doer and the judge).
# By hand, inside the devenv shell, against a database of its own:
#
#   PGDATABASE=harness_exemplar HARNESS_MODEL_KEY=qwen38-27b HARNESS_CLOUD_APPROVED=openrouter \
#   OPENROUTER_API_KEY=... EXEMPLAR_SEEDS=11,12,13,14,15 EXEMPLAR_OUT=/tmp/exemplar.jsonl \
#     mix run priv/exemplars/invoice_reconciliation/run.exs
#
# Environment: EXEMPLAR_SEEDS (comma separated integers), EXEMPLAR_OUT (a JSONL file, one row per
# run), EXEMPLAR_JUDGE (default 1; 0 leaves the judged criterion to a person with no judge),
# EXEMPLAR_JUDGE_REPEATS (default 3: the judge run again over the final evidence),
# EXEMPLAR_JUDGE_CONTROLS (default 2: per kind, the judge over a deliberately wrong dossier).
# The key is read from the environment by the model clients and never printed or recorded.

Logger.configure(level: :info)

seeds =
  "EXEMPLAR_SEEDS"
  |> System.get_env("11")
  |> String.split(",", trim: true)
  |> Enum.map(&String.to_integer(String.trim(&1)))

out = System.get_env("EXEMPLAR_OUT", "/tmp/exemplar-#{System.os_time(:second)}.jsonl")
repeats = String.to_integer(System.get_env("EXEMPLAR_JUDGE_REPEATS", "3"))
controls = String.to_integer(System.get_env("EXEMPLAR_JUDGE_CONTROLS", "2"))

if System.get_env("EXEMPLAR_JUDGE", "1") == "1" do
  Harness.Exemplar.Judge.configure!()
  IO.puts("judge: #{Harness.Exemplar.Judge.model()} (cloud, a different model from the doer)")
end

IO.puts("doer: #{inspect(Harness.Model.Registry.active())}")

version = Harness.Exemplar.Agent.publish!()
IO.puts("agent version #{version.key} #{version.id} published")

format_calls = fn report ->
  cost =
    case report["cost_micro_usd"] do
      n when is_integer(n) -> "#{n}uUSD"
      _other -> "unknown"
    end

  "calls=#{report["rows"]} cost=#{cost} unknown_calls=#{report["unknown_cost_rows"]}"
end

for seed <- seeds do
  IO.puts("== seed #{seed}")

  row =
    Harness.Exemplar.Runner.run_once(seed,
      version: version,
      judge_repeats: repeats,
      judge_controls: controls
    )

  File.write!(out, Jason.encode!(row) <> "\n", [:append])

  run = row["run"]

  IO.puts(
    "   run #{run["status"]}/#{run["blocked_on"]} verdict=#{run["verdict"]} repairs=#{run["repairs"]} " <>
      "calls=#{run["model_calls"]} tools=#{run["tool_calls"]} wall=#{div(run["wall_ms"], 1000)}s " <>
      "model_calls=#{format_calls.(row["model_calls"])}"
  )

  IO.puts(
    "   judge repeats: #{format_calls.(row["judge_repeats_calls"])}  " <>
      "controls: #{format_calls.(row["judge_controls_calls"])}"
  )

  for c <- row["criteria"],
      do:
        IO.puts(
          "   #{String.pad_trailing(c["id"], 16)} #{String.pad_trailing(c["verdict"], 13)} #{c["kind"]}"
        )

  IO.puts(
    "   proposal #{inspect(row["proposal"]["state"])} #{inspect(row["proposal"]["check_status"])}  gates #{inspect(row["gates"])}"
  )
end

IO.puts("rows written to #{out}")
