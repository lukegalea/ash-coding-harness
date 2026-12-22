defmodule Fixture.Test.NoRead do
  @moduledoc false
  # A type with no read action at all.
  use Ash.Resource,
    domain: Fixture.Test.Domain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshAgent.Effects]

  attributes do
    uuid_primary_key(:id)
  end

  actions do
    create(:create)
  end

  effects do
    action(:create, kind: :edit, destructive?: false, open_world?: false, intent: :execute)
  end
end
