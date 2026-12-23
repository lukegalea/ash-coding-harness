defmodule Mix.Tasks.Fixture.Port.Ask do
  @shortdoc "The ask verb of the p2p port, through the ontology-only asker"

  @moduledoc """
  Answers one competency question for `bin/p2p ask`. See `Fixture.Port.Command` for the
  arguments, the time limit and the guard.

  Standard output holds one JSON document and nothing else. The task sends the logger to
  standard error at `:warning`, so no query log reaches standard output whatever the
  environment's level; the caller compiles first with its output on standard error and
  runs the task with `--no-compile`, because mix's own compile banners go to standard
  output. The exit code is the contract's.
  """

  use Mix.Task

  require Logger

  @requirements ["app.config"]

  @impl Mix.Task
  def run(argv) do
    :logger.update_handler_config(:default, :config, %{type: :standard_error})
    Logger.configure(level: :warning)

    {code, json} = Fixture.Port.Command.run(argv)
    IO.puts(json)
    System.halt(code)
  end
end
