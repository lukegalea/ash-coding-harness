# H9: the structured-edit steering note never fires in a real run

prompt:
  `Harness.Loop.EditPolicy.note/1` is meant to steer a model that rewrites
  many lines with the plain `edit` tool toward `edit_symbol` or
  `edit_section`. In real runs it never fires, although the model makes
  plenty of large plain `edit` calls, and its unit tests pass. The tool-call
  arguments of a real run reach the policy wrapped in the Ash action input
  the agent package serializes; the unit tests' conversations carry them
  bare. Find why and fix it with the smallest change; the bare shape must
  keep working. Do not commit.

setup: fixtures/h9.patch

check: checks/h9.exs
