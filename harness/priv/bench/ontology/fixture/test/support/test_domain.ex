defmodule Fixture.Test.Domain do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource(Fixture.Test.Undeclared)
    resource(Fixture.Test.NoRead)
  end
end
