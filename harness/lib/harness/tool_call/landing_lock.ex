# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.ToolCall.LandingLock do
  @moduledoc """
  The owner of the landing lock table.

  A named ETS table dies with the process that made it. When the landing's own
  process owned the table, a landing whose table died mid-flight raised on the
  cleanup and its caller could be told the landing failed while main already
  carried the change (landing re-test, fault 3). The table now belongs to this
  GenServer, which lives in the harness's supervision tree and outlives every
  landing.

  `claim/4` never rescues around the landing itself: the function runs exactly
  once, and a death inside it propagates to the caller as the failure it is.
  """

  use GenServer

  @table :harness_drive_integration_locks

  @doc "The lock table's name."
  @spec table() :: atom()
  def table, do: @table

  @doc "Start the owner. Called by the harness's supervision tree."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set])
    end

    {:ok, %{}}
  end

  @doc """
  Claims `run_id` against `base` with `scope` and runs the landing. Another
  landing on the same base with an overlapping scope answers `{:busy, follow:}`,
  naming the run that holds it.
  """
  @spec claim(String.t(), [String.t()], String.t(), (-> term())) :: term()
  def claim(base, scope, run_id, fun) when is_function(fun, 0) do
    # The owner is in the supervision tree: the table is alive here, and the
    # cleanup cannot outlive it. `insert_new` makes the claim exclusive: a
    # second landing of the SAME run answers busy naming itself instead of
    # overwriting the first claim's row and running beside it (two landings of
    # one run ran concurrently, and whichever finished first deleted the row
    # the other still held — landing review, fault 10).
    if :ets.insert_new(@table, {run_id, base, scope, run_id}) do
      try do
        overlapping =
          :ets.tab2list(@table)
          |> Enum.reject(fn {other, _base, _other_scope, _own} -> other == run_id end)
          |> Enum.find(fn {_other, other_base, other_scope, _own} ->
            other_base == base and overlapping_scope?(scope, other_scope)
          end)

        case overlapping do
          nil -> fun.()
          {other, _base, _scope, _own} -> {:busy, follow: other}
        end
      after
        # Only a row this call inserted is deleted: the loser of `insert_new`
        # never touches the winner's row.
        :ets.delete(@table, run_id)
      end
    else
      {:busy, follow: run_id}
    end
  end

  # Two empty scopes never exclude each other; one empty and one declared never
  # overlap (the empty scope means "nobody said", so it excludes nothing).
  # Declared globs overlap when one covers the other's prefix before the first
  # wildcard or they are equal: `lib/**` and `lib/a.ex` are one scope, while
  # `lib/**` and `test/**` are not (literal comparison read them as disjoint).
  defp overlapping_scope?(scope, other) do
    Enum.any?(scope, fn glob -> Enum.any?(other, &overlaps(glob, &1)) end)
  end

  # The text before the first of `* ? [ {`, plain-text compared: either
  # prefix starting with the other is an overlap. Sometimes too careful
  # (`lib` vs `libx`), which is the safe side (landing review, point 12).
  defp overlaps(a, b) do
    a = prefix_before_wildcard(a)
    b = prefix_before_wildcard(b)
    String.starts_with?(a, b) or String.starts_with?(b, a)
  end

  defp prefix_before_wildcard(glob) do
    glob
    |> String.trim_trailing("/")
    |> String.split(~r/[*?\[{]/, parts: 2)
    |> hd()
    |> String.trim_trailing("/")
  end
end
