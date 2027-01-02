defmodule Harness.Mission.Delegation do
  @moduledoc """
  Script-level fan-out over child missions (Direction v2, delegation option A, decided
  2026-12-15; `docs/design/direction-v2-remainder.md`).

  One catalogue item's criteria split into subsets; one child mission per subset, defined
  and approved when the fan-out is asked for — the decomposition is what the owner
  approves (decision 1), and a child's write scope is the parent's unchanged, so a child
  can never exceed what the parent was approved for. One run per child, each on its own
  workspace: the caller supplies each child's subject (decision 2). The children's
  envelope meters are a partition of the parent's (decision 3): tokens and tool calls
  divide across the children in proportion to the `:weights` the decomposition declares
  (equal by default; weights are part of what the owner approves, since a criteria split
  does not split the work evenly, #102), each child taking the floor of its share and the
  first child the remainder, so the parent bounds the sum by construction; the wall deadline is the parent's, children running concurrently inside
  it. A child that ends `not_met` repairs inside itself — the done-condition's repair
  loop (decision 4); `settle/3` is the rest of the ladder: one bounded respawn of a child
  that settled without a passing verdict, then the parent's verdict stands as folded.

  The vendor's mission model has no parent link: the fan-out is a convention of the
  children (`goal_item` names the parent item), which is exactly what option A is. A
  driver that dies between any two steps loses nothing a re-run cannot read back from
  the rows; `await/2` and `verdict/1` are the settle-and-fold half, over
  `Harness.Mission.Fanout.aggregate/1`.
  """

  require Ash.Query

  alias AshAcceptance.AgentRun.Criterion
  alias Harness.Execution.Runner
  alias Harness.Mission.{Catalogue, Fanout, Missions}

  @default_poll_ms 2_000
  @default_timeout_ms 3_600_000

  @additive_meters [:max_prompt_tokens, :max_tool_calls]

  @doc """
  The child item for one group of a parent item's criteria: the parent's goal, prompt,
  checks and write scope; `criteria` filtered to `criteria_ids` (parent order kept,
  unknown ids refused) with a fresh lock over just those entries; the parent's
  `AC-read-only` criterion is carried into every child, so a split question stays
  read-only in every part; the additive meters split across `n_groups` in proportion
  to `weights` (a list of `n_groups` positive integers; equal when nil), `index`
  (0-based) taking the division's remainder. Pure — `Catalogue.item/1` is the caller's
  when it has a key.
  """
  @spec child_item(
          map(),
          [String.t()],
          pos_integer(),
          non_neg_integer(),
          [pos_integer()] | nil
        ) :: {:ok, map()} | {:error, term()}
  def child_item(parent, criteria_ids, n_groups, index \\ 0, weights \\ nil)
      when is_map(parent) and is_list(criteria_ids) and is_integer(n_groups) and n_groups >= 1 and
             is_integer(index) and index >= 0 and index < n_groups do
    weights = weights || List.duplicate(1, n_groups)

    by_id = Map.new(parent.criteria, &{Criterion.normalize(&1)["id"], Criterion.normalize(&1)})
    known = MapSet.new(Map.keys(by_id))

    case Enum.reject(criteria_ids, &(&1 in known)) do
      [] ->
        criteria = Enum.map(criteria_ids, &Map.fetch!(by_id, &1))

        read_only =
          parent.criteria
          |> Enum.map(&Criterion.normalize/1)
          |> Enum.filter(&Catalogue.read_only_criterion?/1)
          |> Enum.reject(&(&1["id"] in criteria_ids))

        criteria = criteria ++ read_only

        {:ok,
         parent
         |> Map.merge(split_meters(parent, weights, index))
         |> Map.put(:criteria, criteria)
         |> Map.put(:criteria_lock, Catalogue.criteria_lock(criteria))}

      unknown ->
        {:error, {:unknown_criteria, Enum.sort(unknown)}}
    end
  end

  @doc """
  Define, approve and start one child per group. `groups` maps a child key to its
  criteria ids; `subjects` maps the same keys to the run attrs each child starts with
  (`subject_type`/`subject_id`, one workspace per child; `:input` overrides the parent
  item's prompt). Options: `:weights` (child key => positive integer, default 1 each; the
  keys must be the groups' keys) divides the additive meters; `:agent` and `:actor` as
  `Missions.define_and_approve/2`, plus any mission attribute override (they pass through to
  every child).
  """
  @spec fanout(String.t(), %{String.t() => [String.t()]}, %{String.t() => map()}, keyword()) ::
          {:ok, %{String.t() => %{mission: Ash.Resource.record(), run: Ash.Resource.record()}}}
          | {:error, term()}
  def fanout(parent_key, groups, subjects, opts \\ []) do
    with {:ok, parent} <- Catalogue.item(parent_key) do
      fanout_item(parent, groups, subjects, opts)
    end
  end

  @doc """
  The same, over a parent item map — the shape a test or a driver builds when the parent
  is not a catalogue item. Each child's subject should carry its own `:input`: the
  goal_item here is the caller's, and `Missions.start`'s catalogue default cannot read it.
  """
  @spec fanout_item(map(), %{String.t() => [String.t()]}, %{String.t() => map()}, keyword()) ::
          {:ok, %{String.t() => %{mission: Ash.Resource.record(), run: Ash.Resource.record()}}}
          | {:error, term()}
  def fanout_item(parent, groups, subjects, opts \\ []) when map_size(groups) >= 1 do
    n = map_size(groups)

    {declared, opts} = Keyword.pop(opts, :weights)

    with {:ok, weights} <- weights(groups, declared),
         {:ok, items} <- child_items(parent, groups, n, weights),
         {:ok, missions} <- define_approved(items, opts) do
      start_children(missions, subjects, opts)
    end
  end

  @doc """
  Poll every child's run until `Harness.Mission.Fanout.settled?/2` holds for all of them
  (or `:timeout_ms` passes, whichever first) and return the settled children for
  `verdict/1`. The reader is injectable so tests drive it without a database.
  """
  @spec await(%{String.t() => map()}, keyword()) :: %{String.t() => map()}
  def await(children, opts \\ []) do
    reader = Keyword.get(opts, :reader, &default_reader/1)
    poll_ms = Keyword.get(opts, :poll_ms, @default_poll_ms)

    deadline =
      System.monotonic_time(:millisecond) +
        Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    children
    |> Enum.map(fn {key, child} -> {key, refresh(child, reader)} end)
    |> do_await(reader, poll_ms, deadline)
  end

  @doc """
  The respawn ladder's second rung, over children `await/2` returned: every child whose
  run ended (`completed`, `failed`, `cancelled`) with a verdict of `not_met` or
  `insufficient` — its own repair loop already spent — is started again once, from the same
  mission and the same subject (its workspace keeps the first attempt's work). A child
  that is still running or parked, one that passed, and one that needs a person (`review`)
  is left alone, and no child is respawned twice (`:attempts` counts its runs). Returns
  `{children, respawned_keys}`; a respawn that cannot be started leaves the child as it
  was. `:starter` (default `Missions.start/3`) is injectable.
  """
  @spec respawn(%{String.t() => map()}, %{String.t() => map()}, keyword()) ::
          {%{String.t() => map()}, [String.t()]}
  def respawn(children, subjects, opts \\ []) do
    starter = Keyword.get(opts, :starter, &Missions.start/3)

    Enum.reduce(children, {%{}, []}, fn {key, child}, {acc, keys} ->
      with true <- respawnable?(child),
           {:ok, run} <- starter.(child.mission, Map.get(subjects, key, %{}), opts) do
        {Map.put(acc, key, %{child | run: run} |> Map.put(:attempts, 2)), [key | keys]}
      else
        _ -> {Map.put(acc, key, child), keys}
      end
    end)
    |> then(fn {acc, keys} -> {acc, Enum.sort(keys)} end)
  end

  @doc """
  `await/2`, `respawn/3` for the children that need it, `await/2` again for those: the
  whole ladder, bounded at one respawn per child. Returns `{settled, respawned_keys}`
  for `verdict/1`. `:timeout_ms` bounds each await round.
  """
  @spec settle(%{String.t() => map()}, %{String.t() => map()}, keyword()) ::
          {%{String.t() => map()}, [String.t()]}
  def settle(children, subjects, opts \\ []) do
    first = await(children, opts)

    case respawn(first, subjects, opts) do
      {_same, []} -> {first, []}
      {again, keys} -> {await(again, opts), keys}
    end
  end

  @doc """
  `await/2` alone, in `settle/3`'s return shape (nothing respawned): the single-agent baseline
  runs one child through the same driver without the ladder.
  """
  @spec settle_once(%{String.t() => map()}, %{String.t() => map()}, keyword()) ::
          {%{String.t() => map()}, [String.t()]}
  def settle_once(children, _subjects, opts \\ []), do: {await(children, opts), []}

  @doc "The parent's verdict over the settled children: `Harness.Mission.Fanout.aggregate/1`."
  @spec verdict(%{String.t() => map()}) :: %{String.t() => term()}
  def verdict(children) do
    rows =
      Enum.map(children, fn {key, child} ->
        run = Map.get(child, :run)

        %{
          key: key,
          status: run && Map.get(run, :status),
          blocked_on: run && Map.get(run, :blocked_on),
          verdict: run && Map.get(run, :verdict)
        }
      end)

    Fanout.aggregate(rows)
  end

  # The weights in group order (the order `child_items/4` indexes by), or an error naming
  # what is wrong: keys that are not the groups', a weight that is not a positive integer.
  defp weights(groups, nil), do: {:ok, groups |> Map.keys() |> Enum.map(fn _ -> 1 end)}

  defp weights(groups, declared) when is_map(declared) do
    keys = Map.keys(groups)

    cond do
      Enum.sort(Map.keys(declared)) != Enum.sort(keys) ->
        {:error, {:weights_keys, Enum.sort(Map.keys(declared)), Enum.sort(keys)}}

      not Enum.all?(declared, fn {_key, w} -> is_integer(w) and w > 0 end) ->
        {:error, {:weights_not_positive, declared}}

      true ->
        {:ok, Enum.map(keys, &Map.fetch!(declared, &1))}
    end
  end

  defp child_items(parent, groups, n, weights) do
    groups
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, %{}}, fn {{key, ids}, index}, {:ok, acc} ->
      case child_item(parent, ids, n, index, weights) do
        {:ok, item} -> {:cont, {:ok, Map.put(acc, key, item)}}
        error -> {:halt, error}
      end
    end)
  end

  defp define_approved(items, opts) do
    Enum.reduce_while(items, {:ok, %{}}, fn {key, item}, {:ok, acc} ->
      case Missions.define_and_approve_item(item, opts) do
        {:ok, mission} -> {:cont, {:ok, Map.put(acc, key, mission)}}
        error -> {:halt, error}
      end
    end)
  end

  defp start_children(missions, subjects, opts) do
    Enum.reduce_while(missions, {:ok, %{}}, fn {key, mission}, {:ok, acc} ->
      # The child mission's goal_item names the parent item, so Missions.start's default
      # input is the parent item's prompt; a subject's `:input` overrides it.
      attrs = Map.get(subjects, key, %{})

      case Missions.start(mission, attrs, opts) do
        {:ok, run} -> {:cont, {:ok, Map.put(acc, key, %{mission: mission, run: run})}}
        error -> {:halt, error}
      end
    end)
  end

  defp respawnable?(%{run: run} = child) when is_map(run) do
    Map.get(child, :attempts, 1) < 2 and
      Map.get(run, :status) in [:completed, :failed, :cancelled] and
      Fanout.verdict_of(%{verdict: Map.get(run, :verdict)}) in ["not_met", "insufficient"]
  end

  defp respawnable?(_child), do: false

  defp refresh(%{run: %{id: id}} = child, reader), do: %{child | run: reader.(id)}
  defp refresh(child, _reader), do: child

  defp do_await(children, reader, poll_ms, deadline) do
    all_settled? =
      Enum.all?(children, fn {_key, child} ->
        run = Map.get(child, :run)
        is_map(run) and Fanout.settled?(Map.get(run, :status), Map.get(run, :blocked_on))
      end)

    cond do
      all_settled? ->
        Map.new(children)

      System.monotonic_time(:millisecond) > deadline ->
        Map.new(children)

      true ->
        Process.sleep(poll_ms)

        children
        |> Enum.map(fn {key, child} -> {key, refresh(child, reader)} end)
        |> do_await(reader, poll_ms, deadline)
    end
  end

  defp default_reader(id) do
    Runner
    |> Ash.Query.filter(id == ^id)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, run} -> run
      _ -> nil
    end
  end

  defp split_meters(parent, weights, index) do
    # Only meters the parent actually sets are partitioned; an unset one stays unset
    # (a nil entry here would reintroduce the key with a nil value).
    total = Enum.sum(weights)

    for meter <- @additive_meters,
        value = Map.get(parent, meter),
        is_integer(value) and value >= 0,
        into: %{} do
      # The partition sums to the parent's meter: every child takes the floor of its
      # proportional share, index 0 the remainder.
      shares = Enum.map(weights, &div(value * &1, total))
      {meter, Enum.at(shares, index) + if(index == 0, do: value - Enum.sum(shares), else: 0)}
    end
  end
end
