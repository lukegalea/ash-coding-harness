defmodule CqGrader.Ref do
  @moduledoc """
  A cited reference reduced to the source key it names: the identity of one landed
  source row, written `source=<s>;stream=<t>;external_id=<e>;region=<r>`.

  Evidence is scored at source keys, so the grader never needs to know what the app
  under test calls its types. A reference is accepted in three forms, all reduced to
  the same key:

    * the bare key, `source=...;stream=...;external_id=...;region=...`;
    * a trace reference, `<type>:<key>`;
    * an `AshProvenance.Address` IRI, `<base>/<type>/<key>[?as_of=...][#attribute]`.

  The address type is not read: whatever token an app binds its landed rows to, the
  identity is the evidence. A reference whose id is not exactly those four keys, each
  once and non-empty, is not a source key.

  **One encoding per form.** The bare key is raw: the fixture and the oracle write it by
  interpolating the four values, so it is never percent-decoded, and `external_id=a%2Fb`
  and `external_id=a/b` are two different rows. A trace reference and an address carry
  an `AshProvenance.Address` id, which is percent-encoded, in one of its two shapes:

    * a composite id (`k=v;k=v`, each key and value encoded): each pair is decoded;
    * a binary id (the whole bare key encoded as one string, so it holds no raw `=`):
      it is decoded once, and the bare key it gives is read raw.
  """

  @keys ~w(source stream external_id region)
  @type_prefix ~r/\A[a-z][a-z0-9_]*:(?!\/\/)/

  @typedoc "A source key in its one canonical form."
  @type key :: String.t()

  @doc "The canonical source key `ref` names, or why it names none."
  @spec source_key(term()) :: {:ok, key()} | {:error, String.t()}
  def source_key(ref) when is_binary(ref) do
    with {:ok, form, id} <- composite(ref),
         {:ok, pairs} <- id_pairs(form, id) do
      canonical(pairs)
    end
  end

  def source_key(other), do: {:error, "a reference must be a string (got #{inspect(other)})"}

  @doc "The stream of a canonical source key."
  @spec stream(key()) :: String.t()
  def stream(key) do
    {:ok, pairs} = raw_pairs(key)
    pairs |> Map.new() |> Map.fetch!("stream")
  end

  @doc """
  The digest of a set of source keys: the lowercase hex SHA-256 of the keys sorted
  and joined with a newline. An oracle and a re-read of the same set agree on it.
  """
  @spec digest([key()]) :: String.t()
  def digest(keys) do
    keys
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.join("\n")
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp composite("source=" <> _ = bare), do: {:ok, :raw, bare}

  defp composite("http://" <> _ = iri), do: address_id(last_segment(iri))
  defp composite("https://" <> _ = iri), do: address_id(last_segment(iri))

  defp composite(ref) do
    if Regex.match?(@type_prefix, ref) do
      [_type, rest] = String.split(ref, ":", parts: 2)
      address_id({:ok, rest})
    else
      {:error, "#{ref} is not a source key, a trace reference or an address"}
    end
  end

  # An address percent-encodes every "/" inside its id, so the id is the last path
  # segment once the query and fragment are cut off.
  defp last_segment(iri) do
    path = iri |> String.split("#", parts: 2) |> hd() |> String.split("?", parts: 2) |> hd()

    case path |> String.split("/") |> List.last() do
      segment when segment in [nil, ""] -> {:error, "#{iri} has no id"}
      segment -> {:ok, segment}
    end
  end

  # An address id with a raw `=` is composite; without one it is a binary id, the whole
  # bare key encoded as one string.
  defp address_id({:ok, id}) do
    if String.contains?(id, "=") do
      {:ok, :encoded, id}
    else
      case decode(id) do
        {:ok, bare} -> {:ok, :raw, bare}
        :error -> {:error, "#{id}: the address id is not percent-encoded"}
      end
    end
  end

  defp address_id(error), do: error

  defp id_pairs(:raw, id), do: raw_pairs(id)
  defp id_pairs(:encoded, id), do: pairs(id, &decode/1)

  defp raw_pairs(id), do: pairs(id, &{:ok, &1})

  defp pairs(composite, decode) do
    composite
    |> String.split(";")
    |> Enum.reduce_while({:ok, []}, fn part, {:ok, acc} ->
      case String.split(part, "=", parts: 2) do
        [k, v] ->
          case {decode.(k), decode.(v)} do
            {{:ok, k}, {:ok, v}} -> {:cont, {:ok, [{k, v} | acc]}}
            _ -> {:halt, {:error, "#{composite}: a key or value is not percent-encoded"}}
          end

        _ ->
          {:halt, {:error, "#{composite}: #{inspect(part)} is not key=value"}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp decode(text) do
    {:ok, URI.decode(text)}
  rescue
    ArgumentError -> :error
  end

  defp canonical(pairs) do
    names = Enum.map(pairs, &elem(&1, 0))
    map = Map.new(pairs)

    cond do
      Enum.sort(names) != Enum.sort(@keys) ->
        {:error,
         "a source key names exactly #{Enum.join(@keys, ", ")} once each (got #{Enum.join(names, ", ")})"}

      Enum.any?(@keys, &(map[&1] == "")) ->
        {:error, "a source key has an empty value"}

      Enum.any?(@keys, &String.contains?(map[&1], [";", "="])) ->
        {:error, "a source key value holds ; or =, so its one-string form is ambiguous"}

      true ->
        {:ok, Enum.map_join(@keys, ";", &"#{&1}=#{map[&1]}")}
    end
  end
end
