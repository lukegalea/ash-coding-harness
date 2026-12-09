# Mission m1-ash-bench policy: the declared record of the delegation for
# the A/B bench. Enforcement lives in the DRIVER (scripts/bench-ab.sh:
# protected-path diff check + no-commit/no-push checks evaluator-side) —
# this file is the machine-readable statement of what was granted, and it
# is what the mission lock pins.
[
  version: "2026-12-01.1",
  approved_by: "luke",
  posture: :auto_approve,
  lanes: %{
    routine: %{
      allow: [:ash_describe, :ash_search, :ash_context, :ash_validate, :ash_can,
              :ash_forbidden, :read_file, :list_files, :ash_edit, :run_tests, :journal],
      max_per_step: 25
    },
    sensitive: %{allow: [], max_per_step: 0},
    reserved: %{allow: [], max_per_step: 0}
  },
  budgets: %{repairs: 1, wall_ms: 2_700_000, tokens: 3_000_000},
  failure: %{on_repair_exhausted: :checkpoint_and_stop, on_person_gate: :park_and_notify},
  protected_paths: ["harness/lib/harness/mission/", "harness/missions/", "harness/priv/bench/",
                    "scripts/", "docs/", "AGENTS.md", "vendor/PINS.md",
                    "harness/lib/harness/execution/approval_authority.ex"]
]
