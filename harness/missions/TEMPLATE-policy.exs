# Mission policy template (programme P6, item 2: owner-delegation
# governance v1). An Elixir script evaluating to a keyword list.
#
# Lanes route each governed effect (a tool/operation name):
#   routine   — auto-approved, workspace-scoped only
#   sensitive — approved only if the P5 judgment gate passes
#   (unlisted) — reserved: always the person gate (owner involvement)
[
  # A mission start requires this exact version in the mission lock.
  version: "2026-11-16.1",

  # Owner involvement point: the policy is approved by the owner, and the
  # approval is recorded here (who + when is the audit trail).
  approved_by: "luke",

  posture: :auto_approve,

  lanes: %{
    routine: %{
      allow: [
        :ash_describe, :ash_search, :ash_context, :ash_validate,
        :ash_edit, :memory_search, :journal, :read_file, :list_files
      ],
      max_per_step: 50
    },
    sensitive: %{
      allow: [
        :run_test, :run_migrate, :run_compile,
        :create_worktree, :tear_down, :restart_daemon
      ],
      max_per_step: 5
    }
    # no :reserved map needed: anything unlisted is reserved
  },

  # Budgets the ENVELOPE enforces (distinct from the contract's model
  # budgets: this is the repair/governance side).
  budgets: %{
    repairs: 3,
    wall_ms: 3_600_000,
    tokens: 1_000_000
  },

  # Failure behavior: what the runner does when a condition trips.
  #   :checkpoint_and_stop — checkpoint + park (resumable)
  #   :park_and_notify     — park + owner notification (person gate)
  failure: %{
    on_repair_exhausted: :checkpoint_and_stop,
    on_person_gate: :park_and_notify
  },

  # Paths no mission effect may ever touch (reserved lane by content,
  # not by tool): the programme's protected boundaries.
  protected_paths: [
    "docs/model-registry.md",
    "scripts/recovery",
    "harness/missions/TEMPLATE-",
    "vendor/"
  ]
]
