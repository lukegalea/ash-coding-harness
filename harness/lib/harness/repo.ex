# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Repo do
  @moduledoc """
  The host's Ash/Postgres repo. Ash 3 style: `AshPostgres.Repo` is a thin
  wrapper over `Ecto.Repo`; the datasource is configured with the normal
  Ecto.Repo keys (see `config/config.exs`).

  The Postgres cluster is the devenv one (port read back from its
  `postgresql.conf` into `PGPORT`; database `harness_dev`/`harness_test` are
  pre-created by `devenv.nix`).
  """
  use AshPostgres.Repo,
    otp_app: :harness,
    warn_on_missing_ash_functions?: false

  @impl true
  def min_pg_version, do: %Version{major: 16, minor: 0, patch: 0}

  # "ash-functions" is required by Ash's `||`/`&&` expression operators;
  # "uuid-ossp" makes UUID primary keys default-friendly; "vector" (pgvector)
  # backs the memory records' embedding column and exposes the
  # `vector_cosine_distance`/`vector_l2_distance` query functions.
  @impl true
  def installed_extensions, do: ["ash-functions", "uuid-ossp", "vector"]

  # The data layer gates its vector functions on `installed_extensions` being
  # present in the *config* (not just the callback above), and Postgrex needs
  # the pgvector types module to round-trip `vector` columns. Inject both here
  # so the repo needs no config file entry of its own.
  @impl true
  def init(_context, config) do
    config
    |> Keyword.put_new(:types, Harness.PostgrexTypes)
    |> Keyword.put_new(:installed_extensions, installed_extensions())
    |> then(&{:ok, &1})
  end

  # Ash actions run without an outer transaction; the durable loop relies on
  # per-fence commits (see AshAgent.Runtime).
  @impl true
  def prefer_transaction?, do: false
end
