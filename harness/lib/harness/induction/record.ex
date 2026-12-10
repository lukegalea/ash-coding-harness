defmodule Harness.Induction.Record do
  @moduledoc """
  Digests and keys for the induction records.

  A record cites what it was computed from by digest, not by pointer: the
  corpus of cases, the search options, a candidate's canonical key, or the
  record itself. Everything here is pure and total — a durable host can
  re-run the computation and land on the same digest.

  `digest/1` deliberately excludes a struct's `signal_id`: the id is
  generated at build time, so two evaluations of one search differ in id and
  agree in digest. A recorder keys facts by digest.
  """

  @spec corpus_digest([map()]) :: String.t()
  @spec digest(map() | struct() | term()) :: String.t()
  @spec key(atom(), term()) :: String.t()
  @spec decimal(term()) :: String.t() | nil

  @doc ~S"""
  The digest of a case corpus: the cases sorted by `id`, canonicalised, and
  hashed with a `"sha256:"` prefix.
  """
  def corpus_digest(cases) do
    "sha256:" <> AshAcceptance.Evidence.Atom.sha256(sha_bytes(Enum.sort_by(cases, & &1.id)))
  end

  @doc """
  The digest of a payload: canonical JSON of the payload — a struct reads as
  its fields minus `signal_id`; tuples (the kernel's canonical keys) read as
  lists — hashed as bare lower-case hex.
  """
  def digest(%{__struct__: _} = struct) do
    struct
    |> Map.from_struct()
    |> Map.delete(:signal_id)
    |> digest()
  end

  def digest(term), do: AshAcceptance.Evidence.Atom.sha256(sha_bytes(term))

  @doc """
  A record's stable key: the space name and the first sixteen hex characters
  of the payload's digest.
  """
  def key(space, payload), do: "#{space}:" <> String.slice(digest(payload), 0, 16)

  @doc """
  A ratio for a record: `nil` stays `nil`; everything else reads as a
  decimal string rounded to four places, trailing zeros stripped to at
  least one decimal place (`1.0` reads `"1.0"`, `0.5` reads `"0.5"`,
  `0.125` reads `"0.125"`).
  """
  def decimal(nil), do: nil
  def decimal(%Decimal{} = d), do: render(d)
  def decimal(f) when is_float(f), do: render(Decimal.from_float(f))
  def decimal(i) when is_integer(i), do: render(Decimal.new(i))

  # -- helpers ---------------------------------------------------------------

  defp sha_bytes(term), do: term |> normalise() |> AshAcceptance.AgentRun.canonical()

  defp normalise(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&normalise/1)

  defp normalise(%{__struct__: _} = struct),
    do: struct |> Map.from_struct() |> normalise()

  defp normalise(%{} = map), do: Map.new(map, fn {k, v} -> {k, normalise(v)} end)
  defp normalise(list) when is_list(list), do: Enum.map(list, &normalise/1)
  defp normalise(other), do: other

  defp render(d) do
    string = Decimal.to_string(Decimal.round(d, 4))

    if String.contains?(string, ".") do
      trimmed = String.trim_trailing(string, "0")
      if String.ends_with?(trimmed, "."), do: trimmed <> "0", else: trimmed
    else
      string
    end
  end
end
