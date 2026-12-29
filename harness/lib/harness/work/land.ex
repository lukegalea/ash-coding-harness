defmodule Harness.Work.Land do
  @moduledoc """
  Lands one change a source system reported about one thing, as statements.

  `land/1` is the ingress of the work-item sync. It takes what a provider
  adapter has already mapped onto canonical attributes, and records it as
  `Harness.Work.Assertion` rows on the item that thing is. If the thing has
  never been seen, it opens an item and links the reference.

  ## The echo

  A write the harness made comes back as the source's own notification. Each
  outbound write records the source's version (`Harness.Work.Outbound`), and
  a landing carrying that version is the echo: it touches the reference and
  asserts nothing. An adapter that can recognise its own write by other means
  (the actor, a tag) passes `echo: true` itself.

  ## What a landing says

  Every attribute in `attributes` becomes one statement, dated
  `observed_at` — when the source said it, not when it was read — from the
  source `system`, with who said it in `origin_ref`. A nil value says
  nothing and is skipped: a source cannot withdraw by asserting nil. The
  harness's own statements are made by `Harness.Work.claim/2` and
  `Harness.Work.update/2`, never here.

  Canonical enums (`state`, `kind`) are asserted as strings.

  By default the item is then materialised from the fold, so the returned
  item holds the values the policy settled on.
  """

  alias Harness.Work.{Assertion, Fold, Item, Outbound, Ref, States}

  @enforce_keys [:system, :project, :external_id]
  defstruct system: nil,
            project: nil,
            external_id: nil,
            version: nil,
            observed_at: nil,
            origin: :import,
            actor: nil,
            attributes: %{},
            external_key: nil,
            url: nil,
            echo: nil

  @type t :: %__MODULE__{}

  @doc """
  Lands one change. See the moduledoc for the fields.

  Returns `{:ok, %{status: :echo}}`, or `{:ok, %{status: :landed, item: item,
  ref: ref, opened: boolean, asserted: names, changed: names}}`, or
  `{:error, reason}`.
  """
  @spec land(t() | keyword()) :: {:ok, map()} | {:error, term()}
  def land(fields) when is_list(fields), do: land(struct!(__MODULE__, fields))

  def land(%__MODULE__{} = landing) do
    with :ok <- check(landing) do
      ref = Ref.locate(landing.system, landing.project, landing.external_id)

      if echo?(landing) do
        {:ok, %{status: :echo, ref: ref && touch!(ref, landing)}}
      else
        land_on(landing, ref)
      end
    end
  end

  defp land_on(%__MODULE__{} = landing, %Ref{item_id: item_id} = ref) do
    item = Ash.get!(Item, item_id, domain: Harness.Domain, authorize?: false)
    finish(item, ref, landing, false)
  end

  defp land_on(%__MODULE__{} = landing, nil) do
    with {:ok, item} <- open_item(landing),
         {:ok, item, ref, opened} <- link_or_join(item, landing) do
      finish(item, ref, landing, opened)
    end
  end

  defp finish(%Item{} = item, %Ref{} = ref, %__MODULE__{} = landing, opened) do
    asserted = assert_all(item, landing)
    ref = touch!(ref, landing)
    {:ok, item, changed} = Fold.materialize(item)

    {:ok,
     %{
       status: :landed,
       item: item,
       ref: ref,
       opened: opened,
       asserted: asserted,
       changed: changed
     }}
  end

  defp check(%__MODULE__{} = l) do
    cond do
      not is_binary(l.system) or blank?(l.system) ->
        {:error, {:invalid, :system}}

      not is_binary(l.project) ->
        {:error, {:invalid, :project}}

      not is_binary(l.external_id) or blank?(l.external_id) ->
        {:error, {:invalid, :external_id}}

      l.origin not in AshMdm.Assertions.origin_kinds() ->
        {:error, {:invalid, :origin}}

      l.origin == :retraction ->
        {:error, {:invalid, {:origin, :retraction}}}

      l.observed_at != nil and not match?(%DateTime{}, l.observed_at) ->
        {:error, {:invalid, :observed_at}}

      not is_map(l.attributes) ->
        {:error, {:invalid, :attributes}}

      true ->
        :ok
    end
  end

  defp blank?(""), do: true
  defp blank?(s) when is_binary(s), do: String.trim(s) == ""

  defp echo?(%__MODULE__{echo: echo}) when is_boolean(echo), do: echo
  defp echo?(%__MODULE__{version: nil}), do: false

  defp echo?(%__MODULE__{} = l) do
    match?(
      %Outbound{source_version: v} when v == l.version,
      Outbound.latest(l.system, l.project, l.external_id)
    )
  end

  defp open_item(%__MODULE__{} = l) do
    title = l.attributes["title"]

    cond do
      not is_binary(title) or blank?(title) ->
        {:error, {:no_title, {l.system, l.project, l.external_id}}}

      true ->
        with {:ok, kind} <- kind_of(l) do
          {:ok,
           Ash.create!(Item, %{kind: kind, title: title},
             action: :open,
             domain: Harness.Domain,
             authorize?: false
           )}
        end
    end
  end

  # A new item's kind is the first statement made about it. The atom exists
  # because `States.kinds/0` names it; anything else is not canonical.
  defp kind_of(%__MODULE__{} = l) do
    case l.attributes["kind"] do
      nil ->
        {:ok, :task}

      kind when is_binary(kind) ->
        if kind in Enum.map(States.kinds(), &Atom.to_string/1),
          do: {:ok, String.to_existing_atom(kind)},
          else: {:error, {:invalid, {:kind, kind}}}

      other ->
        {:error, {:invalid, {:kind, other}}}
    end
  end

  # The reference's identity is unique per system thing. Two landings of one
  # new thing race here: the second loses the `link`, and joins the item the
  # first opened, discarding its own.
  defp link_or_join(%Item{} = item, %__MODULE__{} = l) do
    case Ash.create(Ref, ref_fields(item, l),
           action: :link,
           domain: Harness.Domain,
           authorize?: false
         ) do
      {:ok, ref} ->
        {:ok, item, ref, true}

      {:error, _} ->
        case Ref.locate(l.system, l.project, l.external_id) do
          %Ref{item_id: item_id} = ref ->
            Ash.destroy!(item, domain: Harness.Domain, authorize?: false)
            {:ok, Ash.get!(Item, item_id, domain: Harness.Domain, authorize?: false), ref, false}

          nil ->
            {:error, {:link_failed, {l.system, l.project, l.external_id}}}
        end
    end
  end

  defp ref_fields(%Item{} = item, %__MODULE__{} = l) do
    %{
      item_id: item.id,
      system: l.system,
      project: l.project,
      external_id: l.external_id,
      external_key: l.external_key,
      url: l.url
    }
  end

  # A person's edit is attributed to the system they edited in, with who in
  # origin_ref. People share one source per system, so among them the oldest
  # order holds and a later correction by someone else is not outranked.
  defp assert_all(%Item{} = item, %__MODULE__{} = l) do
    observed_at = l.observed_at || DateTime.utc_now()

    Enum.flat_map(l.attributes, fn
      {_name, nil} ->
        []

      {name, value} ->
        Ash.create!(
          Assertion,
          %{
            golden_resource: Assertion.golden(),
            golden_id: item.id,
            attribute: name,
            value: value,
            origin_kind: l.origin,
            origin_ref: %{
              "system" => l.system,
              "project" => l.project,
              "external_id" => l.external_id,
              "version" => l.version,
              "actor" => l.actor
            },
            source: l.system,
            observed_at: observed_at
          },
          action: :assert,
          domain: Harness.Domain,
          authorize?: false
        )

        [name]
    end)
  end

  defp touch!(%Ref{} = ref, %__MODULE__{} = l) do
    Ash.update!(ref, %{last_version: l.version, external_key: l.external_key, url: l.url},
      action: :touch,
      domain: Harness.Domain,
      authorize?: false
    )
  end
end
