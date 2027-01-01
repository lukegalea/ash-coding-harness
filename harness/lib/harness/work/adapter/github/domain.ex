defmodule Harness.Work.Adapter.GitHub.Domain do
  @moduledoc """
  The small domain for the read-only GitHub work operations. It is not part of
  `Harness.Domain` because these are generic operations over the provider, not
  rows in the harness database.

  `validate_config_inclusion?: false` keeps this domain out of the host's
  configured domain map; the resource is still a normal Ash resource with
  policies.
  """

  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource(Harness.Work.Adapter.GitHub.Api)
    resource(Harness.Work.Adapter.GitHub.RulesApi)
  end
end
