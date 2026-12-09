# m0-locator policy: a read-only mission. Everything the agent does is a
# routine-lane read (describe/search/context); it has no edit effect and
# no sensitive effect — the reserved lane (push/deploy/OpenAI-compatible) is
# unreachable by construction. This is the minimal delegation the
# baseline bench needs; M1/M2 missions will widen the lanes.
[
  version: "2026-11-16.1",
  approved_by: "luke",

  posture: :auto_approve,

  lanes: %{
    routine: %{
      allow: [
        :ash_describe, :ash_search, :ash_context, :ash_validate,
        :memory_search, :read_file, :list_files, :journal
      ],
      max_per_step: 25
    }
  },

  budgets: %{
    repairs: 1,
    wall_ms: 1_800_000,
    tokens: 300_000
  },

  failure: %{
    on_repair_exhausted: :checkpoint_and_stop,
    on_person_gate: :park_and_notify
  },

  protected_paths: []
]
