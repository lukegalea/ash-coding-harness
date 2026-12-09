import Config

# The test VM boots the app, whose run-lease reaper polls the database every
# second with debug SQL; keep the suite output readable.
config :logger, level: :warning

# The supervised reaper must not tick during tests: the reaper tests call
# `DeadlineReaper.reap/1` directly, so a long interval keeps the two from
# racing on the same fixture rows.
config :harness, deadline_reaper: [interval_ms: 3_600_000]

# The unit tests are pure Elixir (behaviours, toolsets, digests): no
# database and no network. The durable-loop acceptance runs as scripts
# (priv/) against the real OpenAI-compatible, not as ExUnit cases.
test_port = System.get_env("PGPORT", "5432")
# Same override as config/runtime.exs: nix devenv clusters listen on the
# host's 127.0.0.1; the devcontainer's postgres is a compose sibling.
test_host = System.get_env("HARNESS_DB_HOST", "127.0.0.1")
test_db = System.get_env("PGDATABASE_TEST", "harness_test")

config :harness, Harness.Repo,
  url: "postgres://#{System.get_env("DB_USER", "postgres")}@#{test_host}:#{test_port}/#{test_db}",
  pool_size: 2,
  pool_timeout: 5_000

# The Oban the app boots reads the `:oban` key (application.ex:
# `AshOban.config([Harness.Domain], Application.get_env(:harness, :oban))`).
# Under test it is in `:manual` mode: no queues, no plugins and no stager run,
# so no background worker picks up a run a test is stepping by hand
# (`Stepper.step`). With `testing: :disabled` and live queues, the `step`
# worker raced those tests and they saw `{:ok, :skipped}` instead of
# `{:ok, :queued}` (the MissionsTest flake, about 4 runs in 9 on a slow host).
# AshOban's triggers still insert their jobs; a test that wants them run
# drains the queue explicitly (`Oban.drain_queue/2`).
#
# (An earlier line here, `config :harness, Oban, testing: :manual`, set a key
# nothing reads, so it never took effect.)
config :harness, :oban,
  testing: :manual,
  repo: Harness.Repo,
  cron: [crontab: []]

# No canary calls to the OpenAI-compatible from the suite.
config :harness, Harness.Model.Fingerprint, enabled: false
