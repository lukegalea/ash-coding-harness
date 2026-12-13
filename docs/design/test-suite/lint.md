# Hygiene and fixture guards (`Harness.Lint.*`)

Companion: [`contracts.md`](contracts.md).

## What

Static guards that generalise "this one test" (`FixturesApplyTest`,
`RuntimeEnvTest`) to "every test", plus the one wiring test the suite keeps on
purpose. All are in the default `mix test`; tag `:lint`.

| Module | Guards |
|---|---|
| `SuiteHygieneTest` (with `Harness.Lint.SuiteScan`, the AST scanner defined in the same file) | Over `test/**/*.exs`: an `assert`/`refute` that reads `System.get_env`/`fetch_env` (directly, or through a variable bound from one in the same test), so a suite that is green on a dev box cannot be red in a bench worktree; an async module that mutates global application or process environment; `@tag :tmp_dir` (a directory in the project tree nothing removes); a scratch path two VMs can pick alike (a literal `/tmp` path, or `System.unique_integer` folded into one); and a `config :harness` key that nothing in `lib/` reads. |
| `ProdObanConfigTest` | What **production** boots, not what the suite boots: `config/config.exs` read with `Config.Reader` for `:prod` and run through `AshOban.config(domains, oban, require?: true)` as `Harness.Application` does. The `SchedulerRescue` plugin is configured for every domain with triggers; `Oban.Lifeline` (with a `rescue_after`) and `Oban.Pruner` are in the list; every queue a trigger names has a worker budget; the four trigger sweeps are scheduled on the minute. Oban forces plugins and cron off under `testing: :manual`, so no other test would notice the plugin missing from the config. |
| `ToolCeilingTest` (sync) | The margin under `Oban.Lifeline`: puts a stand-in `timeout` first on `PATH`, calls the `shell`, `run` and `test` tools with a requested timeout of 1e9 s, reads the `-k <grace> <seconds>` each really passed (1810, 1810, 960) and requires the production `rescue_after` to be at least 1.5 x (the longest + 300 s of overhead) and at least 1.5 x the longest step lease. It pins the 1810 itself, so a bump of the kit's cap fails here. |
| `TestConfigTest` | The *effective* test configuration, not the file: `Oban.config/0` is `testing: :manual`, no queues, no plugins, no stager, an isolated non-leader peer; the flags `runtime.exs` derives from the environment hold their `:test` values. |
| `FixturesTest` (with `Harness.Lint.PatchScan`) | Every `*.patch` under `missions/` is structurally sound (each hunk header counts its body, nothing follows a finished hunk, no hunk stops short), edits files that exist, and applies to the committed tree; every JSON fixture decodes carrying the keys its replay reads. |

## Fixes made with the lint

- The five async modules that mutate global application or process environment
  are now `async: false`: `action/run_test`, `induction/coder_prompts_test`,
  `induction/success_patterns_test`, `loop/runtime_loop_test`,
  `mission/self_check_test`.
- Scratch paths the rule found are routed through `Harness.TestTmp.dir/1`.

## Findings, not fixed

- ~~`config :harness, Oban, engine: ..., lifeline: ..., pruner: ...` is inert~~ **Closed.** The block is
  deleted; `Oban.Lifeline` (`rescue_after` 1 hour) and `Oban.Pruner` (7 days) are in the `:oban` plugin
  list the application reads, `SuiteHygieneTest`'s allowance list is gone (any inert key now fails), and
  `ProdObanConfigTest` and `ToolCeilingTest` hold the wiring and the margin. Why: `chaos.md`.
- `config/runtime.exs` gates every other environment-driven flag on
  `config_env() != :test` but not the done-condition judge: with
  `HARNESS_MISSION_JUDGE=1` in the environment the `:test` config gains
  `Harness.Mission.Judge`. Not asserted here (a bench arm may set it on purpose).
- The scanner does not flag `System.unique_integer` used as a **database key**
  (agent keys, seeds, contract numbers): the gate gives each run its own database;
  two suites on one database are the case it does not cover.

## How to run

```sh
cd harness
mix test --only lint     # the four modules above
mix test test/lint
```

Both layers: `mix test --only contract --only lint` (ExUnit takes the union).

## Flake controls

Static (AST, files, `Config.Reader`, one `git apply --check` per patch): no
database except `TestConfigTest`'s `Oban.config/0` read, no sleeps, no clocks,
hermetic (no environment reads). The lint modules are `async: true` and write
nothing.
