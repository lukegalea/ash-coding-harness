defmodule Fixture.Repo do
  @moduledoc "The fixture's own database."
  use AshPostgres.Repo, otp_app: :fixture

  @impl true
  def installed_extensions, do: ["ash-functions"]

  @impl true
  def min_pg_version, do: %Version{major: 16, minor: 0, patch: 0}
end
