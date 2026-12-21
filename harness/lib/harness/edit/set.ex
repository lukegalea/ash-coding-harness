defmodule Harness.Edit.Set do
  @moduledoc """
  What a run has changed, read from the journal.

  `Harness.Edit.PathLedger` remembers the edits of one model turn in process memory, for the
  rebase of sibling edits, and forgets them with the VM. Each applied edit is also a row of
  `Harness.ToolCall` carrying `paths`, `digest_before` and `digest_after`, so the set of files a
  run changed, and what each held after its last edit, can be read at any time and by any node.

  `for_run/2` is that read. A file is in the set when an applied call (`status: :ok`) recorded
  both digests and they differ; the entry holds the file's first `digest_before`, its latest
  `digest_after` and the calls that touched it. A file edited back to what it held is not in the
  set.
  """
  require Ash.Query

  @type entry :: %{
          path: String.t(),
          digest_before: String.t() | nil,
          digest_after: String.t(),
          calls: [String.t()]
        }

  @doc "The files `run_id` changed, ordered by path. Options are passed to the read (`:actor`, `:tenant`)."
  @spec for_run(String.t(), keyword()) :: [entry()]
  def for_run(run_id, opts \\ []) when is_binary(run_id) do
    Harness.ToolCall
    |> Ash.Query.filter(run_id == ^run_id and status == :ok and not is_nil(digest_after))
    |> Ash.Query.sort(seq: :asc)
    |> Ash.read!(Keyword.put_new(opts, :authorize?, false))
    |> fold()
  end

  @doc "The files `run_id` changed, as a list of paths."
  @spec paths(String.t(), keyword()) :: [String.t()]
  def paths(run_id, opts \\ []), do: run_id |> for_run(opts) |> Enum.map(& &1.path)

  defp fold(calls) do
    calls
    |> Enum.filter(&(&1.paths != []))
    |> Enum.reduce(%{}, fn call, acc ->
      path = hd(call.paths)

      Map.update(
        acc,
        path,
        %{
          path: path,
          digest_before: call.digest_before,
          digest_after: call.digest_after,
          calls: [call.id]
        },
        fn entry ->
          %{entry | digest_after: call.digest_after, calls: entry.calls ++ [call.id]}
        end
      )
    end)
    |> Map.values()
    |> Enum.reject(&(&1.digest_before == &1.digest_after))
    |> Enum.sort_by(& &1.path)
  end
end
