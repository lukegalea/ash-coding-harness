defmodule Mix.Tasks.Fixture.Port.Ask do
  @shortdoc "The ask verb of the p2p port, through the ontology-only asker"

  @moduledoc """
  The fixture's entry to `mix ash_asker.port.ask` (see `AshAsker.Port.Command`): the
  harness's `bin/p2p` calls this name. Same arguments, same one JSON document on standard
  output, same exit codes.
  """

  use Mix.Task

  @requirements ["app.config"]

  @impl Mix.Task
  def run(argv), do: Mix.Tasks.AshAsker.Port.Ask.run(argv)
end
