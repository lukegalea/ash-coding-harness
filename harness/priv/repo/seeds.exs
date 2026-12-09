# Seed the harness database from the working tree.
#
#   mix ecto.create   (first time only)
#   mix ecto.migrate
#   mix run priv/repo/seeds.exs
#
# Expects to run from the harness/ directory; the repository root is its parent.

repo_root = Path.expand("../")

Harness.Dev.Seeds.run(repo_root)

IO.puts("Seeded: repo files, project, coder agent version.")
