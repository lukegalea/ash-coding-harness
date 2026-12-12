# Compaction trigger census: replay every recorded bench run's conversation
# from its journal and ask the pure planner whether it would fire at several
# context windows. No model calls - this is the free datum the writer's
# default-on decision cites.
#
#   devenv shell -- bash -c 'cd harness && mix run priv/bench/compaction_census.exs'
#
# The view is the one the log-only observer has in prepare_messages: the raw
# journal messages, before the vendor folds them. A fired span is what a
# summarisation call would cost.
owner = Harness.Execution.Identity.owner_actor()

runs =
  Harness.Execution.Run
  |> Ash.read!(actor: owner)
  |> Enum.filter(fn run ->
    is_binary(run.run_key) and String.starts_with?(run.run_key, "bench-") and
      (run.step_count || 0) > 5 and run.status in [:completed, :failed]
  end)
  |> Enum.sort_by(& &1.run_key)

windows = [131_072, 65_536, 32_768]

{lines, stats} =
  Enum.map_reduce(runs, Enum.map(windows, &{&1, %{runs: 0, fires: 0}}), fn run, stats ->
    case AshAgent.Run.Journal.steps(run, []) do
      {:ok, steps} ->
        case AshAgent.Run.Journal.messages(run.input, steps) do
          {:ok, messages} ->
            estimate = AshAgent.Loop.Fold.tokens(messages)

            cells =
              for window <- windows do
                case Harness.Loop.Compaction.plan(messages, window: window) do
                  {:ok, plan} -> "#{div(window, 1024)}k:FIRE(span #{trunc(plan.span_tokens)})"
                  :none -> "#{div(window, 1024)}k:-"
                end
              end

            line =
              "#{run.run_key} status=#{run.status} steps=#{run.step_count} " <>
                "msgs=#{length(messages)} est=#{trunc(estimate)} " <> Enum.join(cells, " ")

            stats =
              Enum.map(stats, fn {window, s} ->
                fired? =
                  Enum.any?(cells, &String.starts_with?(&1, "#{div(window, 1024)}k:FIRE"))

                {window, %{s | runs: s.runs + 1, fires: s.fires + if(fired?, do: 1, else: 0)}}
              end)

            {line, stats}

          :unreadable ->
            {"#{run.run_key} unreadable", stats}
        end

      {:error, error} ->
        {"#{run.run_key} steps_error=#{inspect(error)}", stats}
    end
  end)

for line <- Enum.take(lines, -28), do: IO.puts(line)

IO.puts("")

for {window, s} <- stats,
    do: IO.puts("window #{div(window, 1024)}k: #{s.fires}/#{s.runs} runs would fire")
