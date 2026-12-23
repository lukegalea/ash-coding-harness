defmodule Mix.Tasks.Fixture.Ask do
  @shortdoc "Asks competency questions of the fixture through the ontology-only asker"

  @moduledoc """
  Asks each question of a JSON Lines file through the asker (`Fixture.Ask`) and writes
  one `AshAcceptance.AgentRun` JSON per question.

      mix fixture.ask --questions QUESTIONS.jsonl --out DIR [--seed N | --tenant ID --slice SLICE_ID] [--max-cost-usd 1.00]

  The model is the one `config :fixture, Fixture.Execution.Runtime` names, reached
  through OpenRouter. Before anything else the task prints the cost bound and the cap,
  then refuses unless:

    * the bound is within the cap (`--max-cost-usd`, default $1.00);
    * `HARNESS_CLOUD_APPROVED` names `openrouter`, the owner's approval for a cloud call;
    * `OPENROUTER_API_KEY` is set.

  A refusal starts nothing, writes nothing and calls no model.

  `--tenant ID` asks in a tenant that already holds landed and projected rows; without
  it, a new tenant is made and the fixture's sample data loaded into it (`--seed`,
  default 1). Evidence is cited as addresses under `https://<authority>/<slice>`
  (`config :fixture, :address`), where the slice is `--slice`, required with `--tenant`,
  or `seed-<N>`. `FIXTURE_DATABASE` and `PGPORT` name the database, as for the tests.
  See `Fixture.Ask.Command` for the files written.
  """

  use Mix.Task

  @requirements ["app.config"]

  @impl Mix.Task
  def run(argv) do
    case Fixture.Ask.Command.run(argv, shell: fn line -> Mix.shell().info(line) end) do
      {:ok, summary} ->
        Mix.shell().info(
          "asked #{Enum.count(summary["questions"], & &1["asked"])} question(s); " <>
            "spent $#{Fixture.Ask.Spend.format(summary["usd"])}"
        )

      {:error, message} ->
        Mix.raise(message)
    end
  end
end
