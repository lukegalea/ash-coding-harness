import Config

config :fixture, Fixture.Repo, pool: Ecto.Adapters.SQL.Sandbox

config :logger, level: :warning

# Tests never reach a provider: every step calls the scripted model.
config :fixture, Fixture.Execution.Runtime, req_llm: Fixture.Test.ScriptedModel
