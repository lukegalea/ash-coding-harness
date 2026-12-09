# The Postgrex types module for `Harness.Repo`.
#
# Adds pgvector's `vector` column type (as `AshPostgres.Extensions.Vector`)
# on top of Postgrex's default extensions, so `Harness.Memory.Record`'s
# `embedding` (a `vector(1024)` column) encodes and decodes as `Ash.Vector`
# / a list of floats instead of an opaque binary.
#
# The standard recipe from `AshPostgres.Extensions.Vector`; the module is
# injected into the repo config from `Harness.Repo`'s `init/2` so no
# config file entry is needed. `Postgrex.Types.define/3` creates the module
# itself — the file must not also `defmodule` it (that redefines it).

Postgrex.Types.define(
  Harness.PostgrexTypes,
  [AshPostgres.Extensions.Vector] ++ Ecto.Adapters.Postgres.extensions(),
  []
)
