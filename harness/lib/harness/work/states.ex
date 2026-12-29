defmodule Harness.Work.States do
  @moduledoc """
  The canonical state set of a work item, and the decode tables that map each
  source's workflow onto it.

  The set is small on purpose. Many statuses map to few states, so a decode
  table is many-to-one, is per source and project, and carries a declared
  default: a status the table does not name decodes to the default rather
  than refusing the row.
  """

  @states [:open, :active, :blocked, :review, :done, :cancelled]
  @kinds [:epic, :story, :task, :bug, :chore]

  @doc "The canonical states."
  def all, do: @states

  @doc "The canonical item kinds."
  def kinds, do: @kinds

  @doc """
  Decodes one source's status onto a canonical state.

  `table` maps the source's own status string to a state and must declare
  its own `:default`. A status the table does not name decodes to that
  default. Raises `ArgumentError` on a table `validate_table/1` rejects.
  """
  @spec decode(String.t(), %{optional(String.t()) => atom(), :default => atom()}) :: atom()
  def decode(status, table) do
    case validate_table(table) do
      :ok ->
        Map.get(table, status, table[:default])

      {:error, reasons} ->
        raise(ArgumentError, "invalid decode table: #{Enum.join(reasons, "; ")}")
    end
  end

  @doc """
  Checks a decode table before it is used: every status decodes to a
  canonical state, and a canonical default is declared.

  Returns `:ok` or `{:error, reasons}`.
  """
  @spec validate_table(term()) :: :ok | {:error, [String.t()]}
  def validate_table(table) when is_map(table) do
    bad_default =
      case Map.fetch(table, :default) do
        {:ok, d} when d in @states -> []
        {:ok, d} -> ["declared default #{inspect(d)} is not canonical"]
        :error -> ["no default declared"]
      end

    bad_entries =
      table
      |> Enum.reject(fn {k, _v} -> k == :default end)
      |> Enum.flat_map(fn {status, state} ->
        status_errors =
          if(is_binary(status), do: [], else: ["status key #{inspect(status)} is not a string"])

        state_errors =
          if(state in @states,
            do: [],
            else: ["status #{inspect(status)} decodes to non-canonical #{inspect(state)}"]
          )

        status_errors ++ state_errors
      end)

    case bad_default ++ bad_entries do
      [] -> :ok
      reasons -> {:error, reasons}
    end
  end

  def validate_table(other), do: {:error, ["decode table is not a map: #{inspect(other)}"]}
end
