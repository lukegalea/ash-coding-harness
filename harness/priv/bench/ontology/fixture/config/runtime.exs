import Config

# The fixture's own database, on whatever Postgres PGPORT names. The database name
# comes from the environment so that several checkouts can share one cluster.
default_database = if config_env() == :test, do: "fixture_test", else: "fixture_dev"

config :fixture, Fixture.Repo,
  username: System.get_env("DB_USER", "postgres"),
  hostname: System.get_env("DB_HOST", "127.0.0.1"),
  port: String.to_integer(System.get_env("PGPORT", "5432")),
  database: System.get_env("FIXTURE_DATABASE", default_database),
  pool_size: String.to_integer(System.get_env("FIXTURE_POOL_SIZE", "5"))
