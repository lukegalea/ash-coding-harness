defmodule Harness.Work.Adapter.GitHub.RulesApi do
  @moduledoc """
  Paged read of the rules every ruleset applies to one branch.

  The shared `AshOperationsGithub.Api` exposes this endpoint without page
  parameters, so the harness declares the same read with `per_page` and `page`
  here, through the same owner-only policy, live execution context and
  `AshOperationsGithub.Transport`.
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

  operations do
    provider(:github)
    transport(AshOperationsGithub.Transport)

    operation :list_branch_rules_page, :get, "/repos/{owner}/{repo}/rules/branches/{branch}" do
      description("One page of the rules every ruleset applies to one branch.")
      documented_at("https://docs.github.com/rest/branches/branch-rules#get-rules-for-a-branch")
      param(:owner, :string, in: :path)
      param(:repo, :string, in: :path)
      param(:branch, :string, in: :path)
      param(:per_page, :integer, constraints: [min: 1, max: 100])
      param(:page, :integer, constraints: [min: 1])
    end
  end

  policies do
    policy action_type(:action) do
      description(
        "the owner reads branch rules; AshOperations requires the live execution context"
      )

      authorize_if(actor_attribute_equals(:roles, ["owner"]))
    end
  end
end
