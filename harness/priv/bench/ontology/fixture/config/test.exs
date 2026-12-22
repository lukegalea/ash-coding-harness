import Config

config :fixture, Fixture.Repo, pool: Ecto.Adapters.SQL.Sandbox

config :logger, level: :warning
