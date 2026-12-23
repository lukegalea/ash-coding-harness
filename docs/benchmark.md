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
anything runs.
