defmodule Harness.Work.Adapter.GitHub.Api do
  @moduledoc """
  The harness's one GitHub work-read resource.

  It declares the pinned `AshOperationsGithub.Api` operations with `work: true`
  (issues, comments, labels, pull requests, reviews and checks) on an
  `Ash.DataLayer.Simple` resource: there are no rows here, only typed provider
  reads through `AshOperationsGithub.Transport`.

  Policies permit only the owner actor. `AshOperations` independently requires
  `context: %{execution_context: :live}` on every call; any other or missing
  context is refused before a request is sent. The token is the host's runtime
  configuration (`:ash_operations_github`, `AshOperationsGithub.Transport`) and
  is never an argument; without one the call answers `:not_configured`.
  """

  use Ash.Resource,
    domain: Harness.Work.Adapter.GitHub.Domain,
    data_layer: Ash.DataLayer.Simple,
    validate_domain_inclusion?: false,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshOperations]

  resource do
    require_primary_key?(false)
  end

  use AshOperationsGithub.Api, transport: AshOperationsGithub.Transport, work: true

  policies do
    policy action_type(:action) do
      description(
        "the owner reads GitHub work data; AshOperations requires the live execution context"
      )

      authorize_if(actor_attribute_equals(:roles, ["owner"]))
    end
  end
end
