defmodule Fixture.Ask.Evidence do
  @moduledoc """
  The evidence behind an answer: every read the run made that succeeded, run again after
  the run, as the asker, through `AshAgent.Run.Toolset.run_read/3`, and the address of
  the landed row behind every row it returns (each `origins` entry's `source_record_id`,
  written as its address by `Fixture.Ask.Address`).

  The addresses are what the run's reads returned, never more:

    * a row read (`run_query`, the default) is re-run with its own arguments, limit,
      offset and cursor included, so its keys are the rows the model was shown;
    * a count, an exists or an aggregate is backed by the rows it was computed over: it
      is re-run as a row query with its filter and input kept and its result type,
      limit, offset and cursor dropped (the tool ignores limit and offset for these
      too), read page by page (250 rows a page, the base's largest).

  The rows read for one answer stop at a cap (10,000 by default). A read that reaches it
  says so (`capped`), and the keys past it are not read. A re-run that fails is listed
  with its text, never taken as an empty result, and so is an origin whose key has no
  address.
  """

  alias AshAgent.Run.Toolset
  alias Fixture.Ask.Address

  @cap 10_000
  @page 250
  @dropped ~w(result_type limit offset after before)

  @typedoc "One tool call as the record lists it."
  @type call :: %{required(String.t()) => term()}

  @doc "The default cap on rows read again for one answer."
  @spec cap() :: pos_integer()
  def cap, do: @cap

  @doc """
  Re-runs each successful call of `calls` that `toolset` offers as an in-loop read, with
  `context` (the asker's), and addresses what they return under `base` (the slice's).
  Returns `%{keys, reads, rows, capped, errors}`: `keys` the addresses, sorted and unique,
  `reads` the calls re-run, `rows` the rows read, `errors` one `%{name, error}` per
  re-run that failed and per origin with no address.
  """
  @spec collect([call()], Toolset.t(), map(), String.t(), pos_integer()) :: map()
  def collect(calls, toolset, context, base, cap \\ @cap) do
    initial = %{keys: [], reads: 0, rows: 0, capped: false, errors: []}

    calls
    |> Enum.filter(& &1["ok"])
    |> Enum.reduce(initial, fn call, acc ->
      case Toolset.lookup(toolset, call["name"]) do
        %{in_loop?: true} = tool -> rerun(tool, call, context, cap - acc.rows, acc)
        _not_offered -> acc
      end
    end)
    |> address(base)
    |> then(fn acc ->
      %{acc | keys: acc.keys |> Enum.uniq() |> Enum.sort(), errors: Enum.reverse(acc.errors)}
    end)
  end

  defp address(acc, base) do
    Enum.reduce(acc.keys, %{acc | keys: []}, fn key, acc ->
      case Address.of_key(key, base) do
        {:ok, address} ->
          %{acc | keys: [address | acc.keys]}

        {:error, why} ->
          %{acc | errors: [%{"name" => "address", "error" => why} | acc.errors]}
      end
    end)
  end

  @doc """
  The SHA-256 of `keys`, unique, sorted and joined by newlines, in lowercase hex: the
  grader's digest of a set of addresses.
  """
  @spec digest([String.t()]) :: String.t()
  def digest(keys) do
    keys
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.join("\n")
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp rerun(_tool, _call, _context, left, acc) when left <= 0, do: %{acc | capped: true}

  defp rerun(tool, call, context, left, acc) do
    args = call["args"] || %{}
    acc = %{acc | reads: acc.reads + 1}

    if (args["result_type"] || "run_query") == "run_query" do
      pages(tool, Map.delete(args, "result_type"), context, left, acc, call["name"], :one)
    else
      arguments = args |> Map.drop(@dropped) |> Map.put("limit", @page)
      pages(tool, arguments, context, left, acc, call["name"], :all)
    end
  end

  defp pages(tool, arguments, context, left, acc, name, which) do
    text = Toolset.run_read(tool, %{arguments: arguments}, context)

    case Jason.decode(text) do
      {:ok, %{"results" => rows} = page} when is_list(rows) ->
        {taken, more_here?} = take(rows, left)
        keys = for row <- taken, origin <- row["origins"] || [], do: origin["source_record_id"]
        acc = %{acc | keys: keys ++ acc.keys, rows: acc.rows + length(taken)}
        left = left - length(taken)

        cond do
          more_here? ->
            %{acc | capped: true}

          which == :one ->
            acc

          page["has_more"] and left <= 0 ->
            %{acc | capped: true}

          page["has_more"] ->
            case next(arguments, page) do
              {:ok, arguments} ->
                pages(tool, arguments, context, left, acc, name, which)

              :error ->
                error = %{
                  "name" => name,
                  "error" => "a page says there is more but gives no cursor"
                }

                %{acc | errors: [error | acc.errors]}
            end

          true ->
            acc
        end

      _error ->
        %{acc | errors: [%{"name" => name, "error" => text} | acc.errors]}
    end
  end

  defp take(rows, left) when length(rows) <= left, do: {rows, false}
  defp take(rows, left), do: {Enum.take(rows, left), true}

  defp next(arguments, %{"end_keyset" => cursor}) when is_binary(cursor),
    do: {:ok, Map.put(arguments, "after", cursor)}

  defp next(arguments, %{"next_offset" => offset}) when is_integer(offset),
    do: {:ok, Map.put(arguments, "offset", offset)}

  defp next(_arguments, _page), do: :error
end
