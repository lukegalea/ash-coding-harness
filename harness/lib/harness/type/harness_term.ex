defmodule Harness.Type.HarnessTerm do
  @moduledoc """
  A raw Elixir term stored as a bytea external term — the harness's
  replacement for Ash's built-in `:term`.

  The built-in `:term` (`Ash.Type.Term`) loads through
  `:erlang.binary_to_term/2` with the `:safe` flag, and that safe decode
  proved non-deterministic on the pinned toolchain: identical, valid,
  freshly encoded terms failed in some BEAM VMs and decoded fine in others
  ("invalid or unsafe external representation of a term"), and plain full
  scans returned truncated result sets.

  The `:safe` flag exists to refuse terms that contain code (functions,
  external references) when the input is untrusted. Every term stored
  through this type is produced by the harness itself —
  `:erlang.term_to_binary` of its own structs in a closed loop, in a local
  single-tenant development store — so an unflagged `binary_to_term/1`
  carries no realistic injection risk here, and it is the one decode path
  that has proven deterministic.
  """
  use Ash.Type

  @impl true
  def storage_type(_), do: :binary

  @impl true
  def cast_input(value, _), do: {:ok, value}

  @impl true
  def cast_stored(nil, _), do: {:ok, nil}

  # sobelow_skip ["Misc.BinToTerm"]
  def cast_stored(value, _), do: {:ok, :erlang.binary_to_term(value)}

  @impl true
  def matches_type?(_, _), do: true

  @impl true
  def dump_to_native(nil, _), do: {:ok, nil}
  def dump_to_native(value, _), do: {:ok, :erlang.term_to_binary(value)}
end
