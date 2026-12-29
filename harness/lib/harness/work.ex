defmodule Harness.Work do
  @moduledoc """
  What an agent calls. The backlog as one canonical set of items, whatever
  system each came from.

  The design's rule holds here as everywhere else: an agent calls named
  operations and reads plain data. It never holds a ticket system's tool
  surface. These four verbs are the whole of it for now:

    * `backlog_next/1` — what is open, oldest first.
    * `claim/3` — the harness takes an item for a run.
    * `update/3` — the harness states something about an item.
    * `link/4` — names an item in another system.

  `claim` and `update` are two-way: what the harness states is written out
  to each system the item is named in, through `Harness.Work.Egress`.

  The harness's own statements are made with the source
  `Harness.Work.Policy.harness_source/0`, which the policy ranks ahead of
  every provider on state, owner and kind. A run's claim is therefore not
  undone by a stale import.

  All of them return plain data.
  """

  alias Harness.Work.{Assertion, Fold, Item, Land, Policy, Ref}

  require Ash.Query

  @doc """
  Open items, oldest first.

  Options: `:states` (a list of canonical states, default `[:open]`),
  `:limit` (default 20, at most 200), `:kind`.
  """
  @spec backlog_next(keyword()) :: [map()]
  def backlog_next(opts \\ []) do
    states = Keyword.get(opts, :states, [:open])
    limit = opts |> Keyword.get(:limit, 20) |> clamp(1, 200)

    Item
    |> Ash.Query.filter(state in ^states)
    |> maybe_kind(opts)
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.Query.limit(limit)
    |> Ash.read!(authorize?: false)
    |> Enum.map(&plain/1)
  end

  @doc """
  The harness takes an item for a run: state `active`, owner `harness`,
  `regarding_id` the run. `regarding_id` may be nil.

  What the harness just stated is then written out to every system the item
  is named in (`Harness.Work.Egress`); `pushed` in the result says what
  became of each. Pass `push: false` to state without writing out.
  """
  @spec claim(Item.t() | String.t(), String.t() | nil, keyword()) ::
          {:ok, map()} | {:error, term()}
  def claim(item, regarding_id, opts \\ []) do
    with {:ok, item} <- fetch(item) do
      {:ok, item, _} =
        harness_states(item, %{"state" => "active", "owner" => Policy.harness_source()})

      item =
        if regarding_id,
          do:
            Ash.update!(item, %{regarding_id: regarding_id},
              action: :regard,
              domain: Harness.Domain,
              authorize?: false
            ),
          else: item

      {:ok, pushed} = push(item, ["state", "owner"], opts)
      {:ok, plain(item) |> Map.put(:pushed, pushed)}
    end
  end

  @doc """
  The harness states something about an item. `attributes` is a map of
  canonical attribute names to values; `state` and `kind` as strings.
  A person-owned attribute (title, description) stated here folds like any
  other statement and may lose to a person's edit.

  What the harness just stated is then written out where it is the standing
  statement on an attribute the harness owns; `pushed` says what became of
  each. Pass `push: false` to state without writing out.
  """
  @spec update(Item.t() | String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def update(item, attributes, opts \\ []) when is_map(attributes) do
    with {:ok, item} <- fetch(item),
         {:ok, attributes} <- canonical(attributes) do
      {:ok, item, changed} = harness_states(item, attributes)
      {:ok, pushed} = push(item, changed, opts)
      {:ok, plain(item) |> Map.put(:pushed, pushed)}
    end
  end

  @doc """
  Names an item in another system.

  Returns `{:ok, ref}`, or `{:error, {:conflict, other_item_id}}` when that
  thing is already another item: two items that are one thing is a merge,
  which is a person's decision and not this verb's.
  """
  @spec link(Item.t() | String.t(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def link(item, system, project, external_id, opts \\ []) do
    with {:ok, item} <- fetch(item) do
      case Ref.locate(system, project, external_id) do
        %Ref{item_id: id} = ref when id == item.id ->
          {:ok, plain(ref)}

        %Ref{item_id: other} ->
          {:error, {:conflict, other}}

        nil ->
          ref =
            Ash.create!(
              Ref,
              %{
                item_id: item.id,
                system: system,
                project: project,
                external_id: external_id,
                external_key: opts[:external_key],
                url: opts[:url]
              },
              action: :link,
              domain: Harness.Domain,
              authorize?: false
            )

          {:ok, plain(ref)}
      end
    end
  end

  @doc "One item with what every source has said: the held values, the folded view and its references."
  @spec show(Item.t() | String.t()) :: {:ok, map()} | {:error, term()}
  def show(item) do
    with {:ok, item} <- fetch(item) do
      refs =
        Ref
        |> Ash.Query.filter(item_id == ^item.id)
        |> Ash.read!(authorize?: false)
        |> Enum.map(&plain/1)

      {:ok, Map.put(plain(item), :view, Fold.view(item)) |> Map.put(:refs, refs)}
    end
  end

  @doc "Lands one change from a source. See `Harness.Work.Land`."
  defdelegate land(fields), to: Land

  # What the harness just stated goes out, unless the caller said not to.
  defp push(item, changed, opts) do
    if opts[:push] == false or changed == [],
      do: {:ok, []},
      else: Harness.Work.Egress.push(item, changed, policy: Policy.new([]))
  end

  defp harness_states(%Item{} = item, attributes) do
    observed_at = DateTime.utc_now()

    Enum.each(attributes, fn
      {_name, nil} ->
        :ok

      {name, value} ->
        Ash.create!(
          Assertion,
          %{
            golden_resource: Assertion.golden(),
            golden_id: item.id,
            attribute: name,
            value: value,
            origin_kind: :judgment,
            origin_ref: %{"by" => "harness"},
            source: Policy.harness_source(),
            observed_at: observed_at
          },
          action: :assert,
          domain: Harness.Domain,
          authorize?: false
        )
    end)

    Fold.materialize(item)
  end

  # `state` and `kind` are asserted as strings, whatever the caller passed.
  defp canonical(attributes) do
    Enum.reduce_while(attributes, {:ok, %{}}, fn
      {name, value}, {:ok, acc} when name in [:state, :kind] or name in ["state", "kind"] ->
        key = if(is_atom(name), do: Atom.to_string(name), else: name)
        {:cont, {:ok, Map.put(acc, key, to_string(value))}}

      {name, value}, {:ok, acc} when is_binary(name) ->
        {:cont, {:ok, Map.put(acc, name, value)}}

      {name, _}, _ ->
        {:halt, {:error, {:invalid, {:attribute, name}}}}
    end)
  end

  defp maybe_kind(query, opts) do
    case Keyword.get(opts, :kind) do
      nil -> query
      kind -> Ash.Query.filter(query, kind == ^kind)
    end
  end

  defp fetch(%Item{} = item), do: {:ok, item}

  # An id that is not an id is not a runtime fault: it names no item.
  defp fetch(id) when is_binary(id) do
    case Ash.get(Item, id, domain: Harness.Domain, authorize?: false) do
      {:ok, item} -> {:ok, item}
      {:error, _} -> {:error, :not_found}
    end
  end

  defp clamp(n, lo, hi), do: min(max(n, lo), hi)

  @doc false
  def plain(%Item{} = item) do
    %{
      id: item.id,
      kind: item.kind,
      title: item.title,
      description: item.description,
      state: item.state,
      owner: item.owner,
      parent_id: item.parent_id,
      regarding_id: item.regarding_id,
      inserted_at: item.inserted_at
    }
  end

  def plain(%Ref{} = ref) do
    %{
      id: ref.id,
      item_id: ref.item_id,
      system: ref.system,
      project: ref.project,
      external_id: ref.external_id,
      external_key: ref.external_key,
      url: ref.url,
      last_version: ref.last_version
    }
  end
end
