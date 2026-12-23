defmodule Fixture.Ask.Address do
  @moduledoc """
  The address of a landed source row, the form the asker's records cite evidence in: one
  `AshProvenance.Address` in text form,

      https://<authority>/<slice_id>/<type>/external_id=<e>;region=<r>;source=<s>;stream=<t>

  `https://<authority>/<slice_id>` is the slice's base (`base/1`); `<type>` is the address
  type of the row's stream (`config :fixture, :address, types: %{stream => type}`); and the
  id is the landed row's own key, `(source, stream, external_id, region)`, as composite
  pairs sorted by key: the canonical text the grader reads (`cq/README.md`), so the
  record has one text whatever order the key is shown in. The id is the source's, never
  a surrogate the model shows (a row's `id`): a citation names the landed row its
  `origins` name.

  The model is shown the key as `source_record_id`, in the same `k=v;...` text, and cites
  it as shown. `of_key/2` writes that key as its address; `rewrite/2` does so for every
  source key in an answer's value. Anything that is not a source key of a known stream
  has no address.
  """

  alias AshProvenance.Address

  @parts ~w(source stream external_id region)

  @doc "The address settings: `authority` and `types` (stream to address type)."
  @spec config() :: %{authority: String.t(), types: %{String.t() => String.t()}}
  def config do
    config = Application.fetch_env!(:fixture, :address)
    %{authority: Keyword.fetch!(config, :authority), types: Keyword.fetch!(config, :types)}
  end

  @doc """
  The base of the slice `slice_id`: `https://<authority>/<slice_id>`, or why there is none.
  """
  @spec base(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def base(slice_id) when is_binary(slice_id) do
    base = "https://#{config().authority}/#{slice_id}"

    cond do
      not String.match?(slice_id, ~r/\A[A-Za-z0-9._~-]+\z/) ->
        {:error, "the slice id #{inspect(slice_id)} must be one URI path segment"}

      match?({:ok, _}, Address.new(base: base, type: "t", id: "i")) ->
        {:ok, base}

      true ->
        {:error, "#{base} is not a slice base"}
    end
  end

  def base(other), do: {:error, "the slice id must be a string (got #{inspect(other)})"}

  @doc "The base of the slice the sample data of `seed` makes: `seed-<seed>`."
  @spec seed_slice(integer()) :: String.t()
  def seed_slice(seed), do: "seed-#{seed}"

  @doc "Whether `text` is a landed row's key in its one-string form."
  @spec source_key?(term()) :: boolean()
  def source_key?(text), do: match?({:ok, _}, pairs(text))

  @doc """
  The address of the landed row whose key is `key` (`source=..;stream=..;external_id=..;
  region=..`), under `base`, or why there is none.
  """
  @spec of_key(term(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def of_key(key, base) do
    with {:ok, pairs} <- pairs(key),
         {:ok, type} <- type(pairs) do
      case Address.new(base: base, type: type, id: Enum.sort(pairs)) do
        {:ok, address} -> {:ok, Address.to_iri(address)}
        {:error, reason} -> {:error, "#{key} has no address (#{inspect(reason)})"}
      end
    end
  end

  @doc """
  `value` with every source key in it written as its address: the value itself when it
  is one, and each member of a list and each value of a map, at any depth. A string that
  is not a source key, or has no address, is kept as it is.
  """
  @spec rewrite(term(), String.t()) :: term()
  def rewrite(value, base) when is_binary(value) do
    case of_key(value, base) do
      {:ok, address} -> address
      {:error, _} -> value
    end
  end

  def rewrite(value, base) when is_list(value), do: Enum.map(value, &rewrite(&1, base))

  def rewrite(value, base) when is_map(value),
    do: Map.new(value, fn {k, v} -> {k, rewrite(v, base)} end)

  def rewrite(value, _base), do: value

  defp pairs(key) when is_binary(key) do
    pairs =
      key
      |> String.split(";")
      |> Enum.map(&String.split(&1, "=", parts: 2))

    if Enum.map(pairs, &hd/1) == @parts and Enum.all?(pairs, &match?([_, v] when v != "", &1)),
      do: {:ok, Enum.map(pairs, fn [k, v] -> {k, v} end)},
      else: {:error, "#{inspect(key)} is not a source key (#{Enum.join(@parts, "=..;")}=..)"}
  end

  defp pairs(key), do: {:error, "#{inspect(key)} is not a source key"}

  defp type(pairs) do
    stream = :proplists.get_value("stream", pairs)

    case Map.fetch(config().types, stream) do
      {:ok, type} -> {:ok, type}
      :error -> {:error, "the stream #{inspect(stream)} has no address type"}
    end
  end
end
