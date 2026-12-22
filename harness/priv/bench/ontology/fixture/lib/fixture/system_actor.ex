defmodule Fixture.SystemActor do
  @moduledoc """
  The fixture's system actors: who writes when no person does.

  `grading` provisions grants and lands rows before questions are asked; `seed` loads
  the fixture's own sample data.
  """
  use AshPlatform.SystemActor,
    actors: [
      grading: "The grading step: provisions the asker's grants and lands rows.",
      seed: "Loading the fixture's sample data."
    ],
    machinery: :grading
end
