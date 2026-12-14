# Loop guards: the edit class from the tool declarations, and a progress-aware rerun guard

## The defect

The loop guards in `AshAgent.Loop.Guards` (`loop_repeat`, `no_progress_reading`, `rerun_failing`) reset
their counts at the last successful **edit-class** call. `Harness.AgentRuntime` named that class with a
hand-kept list, `@loop_tools`, which held `ash_edit` only. `apply_edit` and the structured edits
(`edit_symbol`, `edit_section`, `edit_json`, `rewrite`) were never in it, so all three guards counted
straight through a run's edits: a model that edited, reran its test and met a different failure each time
was stopped by the same count as one that reran an unchanged failure.

## The fix (always on)

`Harness.Loop.ToolClasses` derives the class from the tool declarations: an action whose `AshAgent.Effects`
declaration has `kind` `:edit`, `:delete` or `:move` mutates workspace files. `edit_tools/0` is the
model-facing names of those tools, so a tool added with an edit-class declaration joins every consumer
without a second list. `Harness.AgentRuntime` reads it; `@loop_tools` no longer exists.
`test/harness/loop/tool_classes_test.exs` pins it: `edit_tools/0` is exactly the declared mutating tools,
each resets all three counts, and four failing reruns after the last edit still end the run.

## The switch (off by default)

`HARNESS_RERUN_GUARD=progress` (`config :harness, :rerun_guard`) makes `Harness.Loop.RerunProgress` uphold
the package's `rerun_failing` kill only when the failing set and the output of the last four reruns are
unchanged; a failure that moved lets the run continue. Unset, the package's guard is as it was. The test
suite ignores the variable and sets the config where it exercises the wiring.

## Evidence

- Re-run here: the full suite (1247 passed). With `edit_tools/0` changed back to `["ash_edit"]`, ten tests
  in `test/harness/loop` fail, and the file was restored from a backup.
- **Not re-run here:** the study behind the change. It read 24 `rerun_failing` kills in the private line's
  run journals, found that all 24 had a successful `apply_edit` between the counted reruns and that all 24
  changed the failing set or the output, and it is not repeatable from this repository. Whether the switch
  should become the default is not decided by anything in this repository.

`test/harness/loop/prefix_stability_test.exs` is carried with it: what the model server is sent on step
N+1 starts, byte for byte, with what it was sent on step N, so a server with prefix caching re-reads only
the suffix.
