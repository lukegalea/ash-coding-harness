defmodule Harness.ToolCall.Journal do
  @moduledoc """
  Writes the journal row of one tool call, numbered in order within its run.

  The fragment's `record` action needs a `seq` that is unique with the run. The calls of one model
  turn run concurrently (each is its own job), so two of them could ask for the same next number;
  the write takes a lock on the run first, and the `unique_seq` identity stays as the backstop.

  A call with no run has nothing to be numbered within; it is not journaled.
  """

  require Ash.Query

  @doc """
  Journals one call and returns the row's id, or nil when it was not journaled (no run, or the
  write failed: the journal never fails the tool).

  `attrs` holds `:run_id`, `:tool`, and any of `:args`, `:result`, `:exit_code`, `:duration_ms`,
  `:status`, `:paths`, `:workspace_id`, `:digest_before`, `:digest_after`, `:symbols`. `opts` goes to the
  Ash call (`:actor`, `:tenant`, `:authorize?`).
  """
  @spec record(map(), keyword()) :: String.t() | nil
  def record(attrs, opts \\ [])

  def record(%{run_id: run_id} = attrs, opts) when is_binary(run_id) do
    attrs = Map.update(attrs, :args, %{}, &args_map/1)

    # The number is read and used under one lock on the run, so two calls written at once cannot
    # take the same one. The lock is released when the transaction ends. The write's notifications
    # are held back and sent once the transaction has committed (`Harness.Events`); inside a
    # caller's own transaction they are not sent, as Ash does not send them.
    case Harness.Repo.transaction(fn ->
           Harness.Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [run_id])

           create = Map.put(attrs, :seq, next_seq(run_id))

           case Ash.create(
                  Harness.ToolCall,
                  create,
                  [action: :record, return_notifications?: true] ++ opts
                ) do
             {:ok, row, notifications} -> {row.id, notifications}
             {:error, error} -> Harness.Repo.rollback(error)
           end
         end) do
      {:ok, {id, notifications}} ->
        unless Harness.Repo.in_transaction?(), do: Ash.Notifier.notify(notifications)
        id

      {:error, _} ->
        nil
    end
  rescue
    _ -> nil
  end

  def record(_attrs, _opts), do: nil

  defp next_seq(run_id) do
    top =
      Harness.ToolCall
      |> Ash.Query.filter(run_id == ^run_id)
      |> Ash.aggregate!({:top, :max, field: :seq}, authorize?: false)
      |> Map.get(:top)

    (top || 0) + 1
  end

  @doc """
  The arguments as the map the journal stores: a map stays a map (keys as text), anything else
  the model sent is kept whole under `"value"`, nil is empty.
  """
  @spec args_map(term()) :: map()
  def args_map(nil), do: %{}

  def args_map(args) do
    case args |> Jason.encode!() |> Jason.decode!() do
      %{} = map -> map
      other -> %{"value" => other}
    end
  rescue
    _ -> %{"value" => inspect(args)}
  end
end
