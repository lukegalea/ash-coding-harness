defmodule Harness.Loop.Handles do
  @moduledoc """
  Result handles (slice 3.2; orchestration contract Slice A): a
  capped tool result names its journal row as `tc:<id>`, and two read tools
  give the model the rest in pieces instead of re-running the tool.

  * `handle_peek(handle, offset, limit)`: `limit` characters (default 4000,
    at most 16000) of the full journaled result from `offset`.
  * `handle_grep(handle, pattern, context)`: each match of `pattern` (a
    plain substring, case-insensitive) in the full result, with its character
    offset and `context` x 100 characters either side (default 2), at most 60.

  A handle resolves only within its own run: a run reads its own results.

  The reads themselves are the package's (`AshAgent.Loop.Handles`); this module
  only resolves a handle to its journaled result.
  """
  require Ash.Query

  @tools ["handle_peek", "handle_grep"]

  @doc "The handle tool names."
  def tools, do: @tools

  @doc "Runs a handle tool for `run_id`; `{:ok, payload}` or `{:error, reason}`."
  def run(tool, args, run_id) do
    with {:ok, id} <- parse(args["handle"]),
         {:ok, text} <- fetch(id, run_id) do
      case tool do
        "handle_peek" -> {:ok, AshAgent.Loop.Handles.peek(text, args)}
        "handle_grep" -> grep(text, args)
      end
    end
  end

  defp grep(text, args) do
    case AshAgent.Loop.Handles.grep(text, args) do
      {:ok, payload} -> {:ok, payload}
      {:error, :bad_pattern} -> {:error, {:bad_pattern, "pattern is required"}}
    end
  end

  defp parse("tc:" <> id) do
    case Ecto.UUID.cast(String.trim(id)) do
      {:ok, uuid} ->
        {:ok, uuid}

      :error ->
        {:error, {:bad_handle, "a handle looks like tc:<uuid>, as a truncated result names it"}}
    end
  end

  defp parse(_),
    do: {:error, {:bad_handle, "a handle looks like tc:<uuid>, as a truncated result names it"}}

  defp fetch(_id, nil), do: {:error, {:no_run, "handles resolve only inside a run"}}

  defp fetch(id, run_id) do
    Harness.ToolCall
    |> Ash.Query.filter(id == ^id and run_id == ^run_id)
    |> Ash.read(authorize?: false)
    |> case do
      {:ok, [row]} -> {:ok, row.result || ""}
      _ -> {:error, {:unknown_handle, "no result tc:#{id} in this run"}}
    end
  end
end
