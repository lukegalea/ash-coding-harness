# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.ParkRequest do
  @moduledoc """
  Structured requests attached to a parked run (`Harness.TypedStop`): one row per entry
  of `needed` for a `capability_missing` or `scope_must_change` stop. The row is a
  request for a person only: it records what the run said it lacked, never changes a
  tool set, write scope, child view or verdict.

  `open_requests/0` lists entries whose run is still parked on that same stop, grouped
  by `(what, name)` with the run ids and count. A row from a resumed, closed or replaced
  park is not open.
  """
  require Ash.Query
  require Logger

  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("park_requests")
    repo(Harness.Repo)

    custom_indexes do
      index([:run_id])
      index([:what, :name])
    end
  end

  attributes do
    uuid_primary_key(:id)

    attribute(:run_id, :uuid, allow_nil?: false, public?: true)
    attribute(:kind, :string, allow_nil?: false, public?: true)
    attribute(:what, :string, allow_nil?: false, public?: true)
    attribute(:name, :string, allow_nil?: false, public?: true)
    attribute(:why, :string, allow_nil?: false, public?: true)
    attribute(:evidence, {:array, :string}, allow_nil?: false, default: [], public?: true)
    attribute(:position, :integer, allow_nil?: false, default: 0, public?: true)

    create_timestamp(:inserted_at)
  end

  actions do
    defaults([:read, :destroy])

    create :record do
      primary?(true)
      accept([:run_id, :kind, :what, :name, :why, :evidence, :position])
    end
  end

  @doc """
  Record the structured `needed` request with the park for `run`. Replaces any earlier
  rows for the run in one transaction; a failure is logged and never stops the park.
  """
  @spec record(map(), AshAgent.Run.Park.t(), [map()]) :: :ok | :error
  def record(%{id: run_id} = _run, %{kind: kind, evidence: evidence}, needed)
      when is_binary(run_id) and is_list(needed) and needed != [] do
    kind = to_string(kind)
    evidence = evidence || []

    try do
      {:ok, _} =
        Harness.Repo.transaction(fn ->
          clear!(run_id)

          needed
          |> Enum.with_index()
          |> Enum.each(fn {entry, index} ->
            %{
              run_id: run_id,
              kind: kind,
              what: entry["what"],
              name: entry["name"],
              why: entry["why"],
              evidence: evidence,
              position: index
            }
            |> then(&Ash.Changeset.for_create(__MODULE__, :record, &1))
            |> Ash.create!()
          end)
        end)

      :ok
    rescue
      error ->
        Logger.warning("could not record park request for #{run_id}: #{Exception.message(error)}")
        :error
    end
  end

  def record(_run, _park, _needed), do: :ok

  defp clear!(run_id) do
    __MODULE__
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.read!(authorize?: false)
    |> Enum.each(&Ash.destroy!/1)
  end

  @doc "The structured `needed` entries of `run`'s current park, in order; `[]` when none."
  @spec needed_for(map()) :: [map()]
  def needed_for(%{id: run_id, park_kind: kind, park_evidence: evidence})
      when is_binary(run_id) and not is_nil(kind) do
    kind = to_string(kind)
    evidence = evidence || []

    if kind in ["capability_missing", "scope_must_change"] do
      __MODULE__
      |> Ash.Query.filter(run_id == ^run_id and kind == ^kind)
      |> Ash.Query.sort(position: :asc)
      |> Ash.read!(authorize?: false)
      |> Enum.filter(&(&1.evidence == evidence))
      |> Enum.map(&%{what: &1.what, name: &1.name, why: &1.why})
    else
      []
    end
  end

  def needed_for(_run), do: []

  @doc """
  Open requests across all runs: currently parked `capability_missing` /
  `scope_must_change` entries, grouped by `(what, name)` with sorted unique run ids and
  their count.
  """
  @spec open_requests() :: {:ok, [map()]} | {:error, term()}
  def open_requests do
    with {:ok, rows} <- Ash.read(__MODULE__, authorize?: false),
         {:ok, runs} <- runs_by_id(Enum.map(rows, & &1.run_id)) do
      groups =
        rows
        |> Enum.filter(fn row ->
          case Map.get(runs, row.run_id) do
            nil -> false
            run -> open_for?(run, row)
          end
        end)
        |> Enum.group_by(&{&1.what, &1.name})
        |> Enum.map(fn {{what, name}, entries} ->
          run_ids = entries |> Enum.map(& &1.run_id) |> Enum.uniq() |> Enum.sort()
          %{what: what, name: name, run_ids: run_ids, count: length(run_ids)}
        end)
        |> Enum.sort_by(&{&1.what, &1.name})

      {:ok, groups}
    end
  end

  defp open_for?(run, row) do
    run.status == :waiting and run.blocked_on == :needs_person and
      not is_nil(run.park_kind) and to_string(run.park_kind) == row.kind and
      (run.park_evidence || []) == (row.evidence || [])
  end

  defp runs_by_id([]), do: {:ok, %{}}

  defp runs_by_id(ids) do
    ids = Enum.uniq(ids)

    case Harness.Execution.Run
         |> Ash.Query.filter(id in ^ids)
         |> Ash.read(actor: Harness.Execution.Identity.owner_actor()) do
      {:ok, runs} -> {:ok, Map.new(runs, &{&1.id, &1})}
      {:error, error} -> {:error, {:unavailable, error}}
    end
  end
end
