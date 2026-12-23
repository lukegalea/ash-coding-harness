defmodule CqGrader.Slice do
  @moduledoc """
  The slice a draw's addresses resolve in: every record address the slice holds, under
  one base (`https://<authority>/<slice_id>`).

  The oracle writes the slice's addresses once per slice, and every key of a draw over
  that slice pins them: its `slice` field gives the base and the digest of the record
  addresses (`CqGrader.Address.digest/1`). `new/2` builds the slice from the addresses
  the caller read and refuses them unless they are that base's and hash to that digest,
  so a citation is never resolved against a slice the key was not computed over.

  An address resolves when the record it names (its `as_of` and attribute dropped) is
  one of the slice's.
  """

  alias CqGrader.Address

  @enforce_keys [:base, :records]
  defstruct [:base, :records]

  @type t :: %__MODULE__{base: String.t(), records: MapSet.t(Address.t())}

  @doc """
  The slice of `addresses` (the slice's record addresses) against `pin` (a key's
  `slice` field, `%{"base", "sha256"}`), or why they are not the slice the key pinned.
  """
  @spec new(term(), map()) :: {:ok, t()} | {:error, String.t()}
  def new(addresses, %{"base" => base, "sha256" => sha256}) when is_list(addresses) do
    {records, bad} =
      addresses
      |> Enum.map(&Address.parse/1)
      |> Enum.split_with(&match?({:ok, _}, &1))

    records = for {:ok, parsed} <- records, do: parsed
    elsewhere = Enum.reject(records, &(&1.base == base))
    records = records |> Enum.map(& &1.record) |> Enum.uniq()

    cond do
      bad != [] ->
        {:error, "the slice lists #{length(bad)} entries that are not addresses"}

      elsewhere != [] ->
        {:error, "the slice lists #{length(elsewhere)} addresses outside its base #{base}"}

      Address.digest(records) != sha256 ->
        {:error, "the slice's addresses do not hash to the digest the key pinned"}

      true ->
        {:ok, %__MODULE__{base: base, records: MapSet.new(records)}}
    end
  end

  def new(nil, _pin), do: {:error, "the slice's addresses were not given"}
  def new(_addresses, _pin), do: {:error, "the slice's addresses are not a list"}

  @doc "Whether the record `address` names is one of the slice's."
  @spec resolves?(t(), String.t()) :: boolean()
  def resolves?(%__MODULE__{records: records}, address) do
    case Address.record(address) do
      {:ok, record} -> MapSet.member?(records, record)
      {:error, _} -> false
    end
  end
end
