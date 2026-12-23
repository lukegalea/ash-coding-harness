defmodule Mix.Tasks.Fixture.Port.Ask do
  @shortdoc "The ask verb of the p2p port, through the ontology-only asker"

  @moduledoc """
  Answers one competency question for `bin/p2p ask`. See `Fixture.Port.Command` for the
  arguments, the time limit and the guard.

  Standard output holds one JSON document and nothing else, so the caller compiles first
  (`mix compile` with its output sent to standard error); the task itself prints only
  that document. The exit code is the contract's.
  """

  use Mix.Task

  @requirements ["app.config"]

  @impl Mix.Task
  def run(argv) do
    {code, json} = Fixture.Port.Command.run(argv)
    IO.puts(json)
    System.halt(code)
  end
end
