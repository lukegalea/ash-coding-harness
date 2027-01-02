# The benchmark

Back to the [README](../README.md).

`scripts/bench-ab.sh` runs arms — the harness's native loop, its raw-shell
baseline, budget-limited and mission-bound variants, and the omp coding-agent
workbench — over the same tickets under the same 45-minute wall cap. Scoring
runs from a pristine checkout; agent worktrees are isolated (standalone git
repos, no shared history, paths confined to the workspace), and a
contamination detector annotates every row with `clean` / `probed` /
`contaminated` / `tampered`.

A ticket is markdown: a `prompt:` header (multi-paragraph, indented
continuation lines), then `setup:`, `check:` and `expect:` lines the
done-condition evaluates. The omp arms take their model, profile, config
overlay and workbench checkout through the `AB_OMP_*` environment; the
overlays in `harness/priv/bench/` (`omp-bench.yml`, `omp-profile/`,
`omp-profile-or27/`) pin one model across every role so a same-model
comparison stays same-model. `--check-arms` validates the arm tokens before
anything runs, and checks that an omp arm's profile pins its model; `--smoke`
exercises the same validation path end to end without a fire.

The `harness-patterns` arm runs the `harness` arm with `HARNESS_SUCCESS_PATTERNS=1`
and the template set named by `HARNESS_PATTERNS_SET` (default
`acceptance/ab/success-patterns-set-v1.json`) injected as `:success_patterns_set`;
with no usable set file the arm is refused. A protected-paths file supports `!`
negation lines: an exemption names one exact file, and the last matching line
decides, so a ticket can exempt one file under a protected prefix.

## Already-hidden or half-recovered worktrees

`scripts/bench-baseline-suite.sh` runs only in a clean linked worktree whose `.git` file points to the shared repository's `worktrees/` entry and back to the folder; it refuses main checkouts, hidden or half-recovered folders, and worktrees with uncommitted changes. It reports the folder, its own `.git`, any saved git link and where it was found, and uncommitted changes; it may be an ordinary repository. Move the folder aside by hand, inspect it, then recreate the worktree from the shared repository or saved link before running the suite again.

When recovering by hand: keep any commits made on a detached HEAD on a branch before pruning; a plain `git worktree add` for a path whose admin entry remains answers "already registered", so prune that entry first; delete the saved link after recreating the worktree; and know that a run deletes ignored files under the hidden paths and `harness/tmp`.
