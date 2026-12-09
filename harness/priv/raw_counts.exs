cfg = Harness.Repo.config()

IO.puts(
  "DB cfg: " <>
    inspect(Keyword.take(cfg, [:hostname, :port, :database, :username, :password, :socket]))
)

r =
  Ecto.Adapters.SQL.Sanitizer.query!(
    Harness.Repo,
    [],
    "select (select count(*) from runs), (select count(*) from projects), (select count(*) from model_calls), (select count(*) from oban_jobs)"
  )

IO.inspect(r, label: "[runs, projects, model_calls, oban_jobs]")
