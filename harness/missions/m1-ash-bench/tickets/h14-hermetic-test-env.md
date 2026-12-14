# H14: the suite goes red when the environment names a model

prompt:
  `mix test` fails whenever the process environment names a model-registry
  entry, as a cloud bench arm's does (`HARNESS_MODEL_KEY=deepseek-v41-flash`,
  `HARNESS_CLOUD_APPROVED=openrouter` and a provider key): tests that read
  the model configuration fail, although the same suite is green without
  those variables. The suite must not depend on which model the environment
  selects, while every other environment must keep honouring the variables.
  Find the cause and fix it with the smallest change. Do not commit.

setup: fixtures/h14.patch

check: checks/h14.exs
