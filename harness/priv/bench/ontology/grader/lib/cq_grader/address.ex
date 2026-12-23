defmodule CqGrader.Address do
  @moduledoc """
  The address a citation names: one `AshProvenance.Address` in text form,

      https://<authority>/<slice_id>/<type>/<id>[?as_of=<ISO 8601>][#<attribute>]

  where `https://<authority>/<slice_id>` is the slice's base, `<type>` the address type
  (`min_evidence.types` in the template names the types that count as support) and
  `<id>` the record's identity built from the source's own keys, never a surrogate id
  the app under test made up. Evidence is graded at addresses, so the grader never needs
  to know what the app calls its types or modules.

  An address is read with `AshProvenance.Address.parse/2` and written back with
  `to_iri/1`, so one address has one text: every byte outside the unreserved set
  percent-encoded with upper-case hex, and a composite id's `k=v` pairs sorted by key
  (then value), since `AshProvenance.Address` keeps them in the order it was given and
  the order says nothing about the record. The record it names (`record/1`) is the same
  text with its `as_of` and attribute dropped; two citations of one record, at two
  instants, of two attributes or with its pairs in two orders, name one record. Digests
  (`digest/1`) are taken over these canonical texts.

  Nothing else is an address: not a bare source key, a trace reference
  (`<type>:<id>`), an `http://` IRI, or an IRI whose path is not exactly
  `<slice_id>/<type>/<id>`.
  """

  alias AshProvenance.Address

  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i

  @typedoc "An address in its one canonical text."
  @type t :: String.t()

  @typedoc "An address read: its canonical text, the record it names, its base, type and id."
  @type parsed :: %{
          address: t(),
          record: t(),
          base: String.t(),
          type: String.t(),
          id: Address.id()
        }

  @doc "`text` read as an address, or why it is none."
  @spec parse(term()) :: {:ok, parsed()} | {:error, String.t()}
  def parse("https://" <> _ = text) do
    with {:ok, base} <- base_of(text),
         {:ok, address} <- read(text, base) do
      {:ok,
       %{
         address: Address.to_iri(address),
         record: Address.to_iri(%{address | as_of: nil, attribute: nil}),
         base: base,
         type: address.type,
         id: address.id
       }}
    end
  end

  def parse(text) when is_binary(text),
    do: {:error, "#{text} is not an address (https://<authority>/<slice_id>/<type>/<id>)"}

  def parse(other), do: {:error, "an address is a string (got #{inspect(other)})"}

  @doc "The record `text` names, as an address with no `as_of` or attribute."
  @spec record(term()) :: {:ok, t()} | {:error, String.t()}
  def record(text) do
    with {:ok, parsed} <- parse(text), do: {:ok, parsed.record}
  end

  @doc "The type of a canonical address."
  @spec type(t()) :: String.t()
  def type(address) do
    {:ok, parsed} = parse(address)
    parsed.type
  end

  @doc """
  Whether the id of `address` has the shape of a surrogate (a UUID). It is only a
  hint for the reason given when an address does not resolve: a source whose own keys
  are UUIDs resolves like any other.
  """
  @spec surrogate_shaped?(String.t()) :: boolean()
  def surrogate_shaped?(address) do
    case parse(address) do
      {:ok, %{id: id}} when is_binary(id) -> Regex.match?(@uuid, id)
      _ -> false
    end
  end

  @doc """
  The digest of a set of addresses: the lowercase hex SHA-256 of the addresses, unique,
  sorted and joined with a newline. An oracle and a re-read of the same set agree on it.
  """
  @spec digest([t()]) :: String.t()
  def digest(addresses) do
    addresses
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.join("\n")
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  @doc """
  Whether `base` is a slice's base: `https://<authority>/<slice_id>`, one path segment,
  no trailing slash, query or fragment.
  """
  @spec base?(term()) :: boolean()
  def base?("https://" <> rest = base) do
    case String.split(rest, "/") do
      [authority, slice] when authority != "" and slice != "" ->
        not String.contains?(base, ["?", "#", " "]) and
          match?({:ok, _}, Address.new(base: base, type: "t", id: "i"))

      _ ->
        false
    end
  end

  def base?(_), do: false

  # The slice's base is the scheme, the authority and the first path segment; the
  # address's id percent-encodes every "/", so the path has exactly three segments.
  defp base_of("https://" <> rest = text) do
    path = rest |> String.split("#", parts: 2) |> hd() |> String.split("?", parts: 2) |> hd()

    case String.split(path, "/") do
      [authority, slice, type, id] when authority != "" and slice != "" and id != "" ->
        if type != "", do: {:ok, "https://#{authority}/#{slice}"}, else: shape_error(text)

      _ ->
        shape_error(text)
    end
  end

  defp shape_error(text),
    do: {:error, "#{text} is not https://<authority>/<slice_id>/<type>/<id>"}

  defp read(text, base) do
    case Address.parse(text, base: base) do
      {:ok, %Address{id: pairs} = address} when is_list(pairs) ->
        {:ok, %{address | id: Enum.sort(pairs)}}

      {:ok, address} ->
        {:ok, address}

      {:error, reason} ->
        {:error, "#{text} is not an address (#{inspect(reason)})"}
    end
  end
end
