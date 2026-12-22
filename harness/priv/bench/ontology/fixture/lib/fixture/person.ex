defmodule Fixture.Person do
  @moduledoc """
  A person actor. The fixture keeps no user table: a person is an id, an owning business
  unit and a status, and what they may do is the role rows that name their id.
  """
  defstruct [
    :id,
    :owning_business_unit_id,
    :organization_id,
    :__metadata__,
    lifecycle_status: :active
  ]

  @type t :: %__MODULE__{}
end
