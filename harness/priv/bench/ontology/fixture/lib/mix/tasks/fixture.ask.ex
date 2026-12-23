defmodule Mix.Tasks.Fixture.Ask do
  @shortdoc "Asks competency questions of the fixture through the ontology-only asker"

  @moduledoc """
  Asks each question of a JSON Lines file through the asker (`AshAsker.Command`) and writes
  one `AshAcceptance.AgentRun` JSON per question.

      mix fixture.ask --questions QUESTIONS.jsonl --out DIR [--seed N | --tenant ID --slice SLICE_ID] [--max-cost-usd 1.00]

  The fixture's part is the data: without `--tenant`, a new tenant is made and the sample
  data of `--seed` (default 1) loaded into it, and the questions are asked under the slice
  `seed-<N>`. Everything else is the package's (`mix help ash_asker.ask`): the cost bound
  and cap, the owner's approval and the key, the model, the records.
  """

  use Mix.Task

  @requirements ["app.config"]

  @impl Mix.Task
  def run(argv) do
    {seed, argv} = take_seed(argv)

    case AshAsker.Command.run(argv,
           shell: fn line -> Mix.shell().info(line) end,
           bootstrap: fn -> Fixture.AskerHost.bootstrap(seed) end
         ) do
      {:ok, summary} ->
        Mix.shell().info(
          "asked #{Enum.count(summary["questions"], & &1["asked"])} question(s); " <>
            "spent $#{AshAsker.Spend.format(summary["usd"])}"
        )

      {:error, message} ->
        Mix.raise(message)
    end
  end

  # `--seed N` is the fixture's; the package's command does not know it.
  defp take_seed(argv) do
    case Enum.find_index(argv, &(&1 == "--seed")) do
      nil ->
        {1, argv}

      at ->
        {argv |> Enum.at(at + 1) |> String.to_integer(),
         List.delete_at(List.delete_at(argv, at + 1), at)}
    end
  end
end
