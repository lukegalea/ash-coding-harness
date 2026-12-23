defmodule Fixture.Test.Undeclared do
  @moduledoc false
  # A type whose read declares no effects: `AshAgent.Run.Toolset.build/3` drops its tool
  # without an error, which `AshAsker.Toolset.lint/4` must catch.
  use Ash.Resource,
    domain: Fixture.Test.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshAgent.Effects]

  attributes do
    uuid_primary_key(:id)
    attribute(:label, :string, public?: true)
  end

  actions do
    defaults([:read])
  end
end
