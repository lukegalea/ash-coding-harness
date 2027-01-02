# Service principals per agent version

A run of a published agent version executes as its requester (a person) by default.
A host can instead publish an automation authority for an agent key, so the run
executes as its own service principal:

1. `config :harness, :agent_authorities, %{"coder" => %{"type" => "automation", "name" => "coder-service"}}`
   makes the seeds publish that version with `authority = %{"type" => "automation", "name" => "coder-service"}`
   (and optional `"requesterless" => true`).
2. `config :harness, :service_principals, %{"coder-service" => %{roles: ["owner"]}}`
   grants the service principal's actor roles. Without an entry the run cannot
   start as that principal (`:no_service_principal_grant`); `roles: []` is an explicit
   grant of no roles.

`Harness.Execution.Identity.run_principal/3` stores the principal as
`%{type: :automation, id: name, on_behalf_of: requester_id, agent: version.key}`.
`actor_for/1` and `requester_for/1` later build the same automation actor from that
principal, carrying only the configured roles. The type remains `:automation`, so
person-only actions (accept, approve, decide) refuse it even if its roles include
`"owner"`. A run with no person asking is allowed only for a version published with
`requesterless: true`; its `on_behalf_of` is `nil`.
