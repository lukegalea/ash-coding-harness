defmodule Harness.Work.Adapter.Plane do
  @moduledoc """
  Plane's v2 webhook for a work item.

  Plane posts one signed notification per event. The ones this adapter
  follows are about work items: `workitem.created` and `workitem.updated`.
  The event arrives in two forms in practice, the dotted name and an enum
  path such as `WebhookScope.ScopeChoices.WORK_ITEM_UPDATED`; both are read.

  ## What the payload is like

  Plane's webhook `data` is its internal record, not the API's: a null comes
  through as the string `"None"`, not JSON null, so every field is read
  through that lens. The payload names the state by id only, so decoding a
  state needs the project's states (their workflow groups and names) in the
  config. There is no actor block: who made the change is `updated_by_id`.

  ## Config

    * `state_groups` — state id to Plane's workflow group
      (`backlog`, `unstarted`, `started`, `completed`, `cancelled`, `triage`).
    * `state_names` — state id to its name in the project.
    * `overrides` — a state's name to a canonical state, for a review or
      blocked column the groups do not have.
    * `self_user_id` — the harness's own account in Plane. A notification
      whose `updated_by_id` is this is the echo of the harness's own write.
    * `types` — optional; a work item type id to a canonical kind.

  ## Who spoke

  `updated_by_id` naming someone other than the harness is a person's edit
  (`origin: :human`, who in `actor`). `updated_by_id` null is Plane itself
  or an automation there (`origin: :import`). In both of those the adapter
  leaves `echo` unsaid: whether it is the harness's own write coming back is
  decided by the version, against what `Harness.Work.Egress` last wrote.
  """

  @behaviour Harness.Work.Adapter

  alias Harness.Work.Adapter

  @header "x-plane-signature"

  @groups %{
    "backlog" => :open,
    "unstarted" => :open,
    "triage" => :open,
    "started" => :active,
    "completed" => :done,
    "cancelled" => :cancelled
  }

  @doc "Plane's workflow groups as this adapter decodes them by default."
  def groups, do: @groups

  @doc "The header Plane signs with."
  def signature_header, do: @header

  @impl true
  def verify(raw_body, headers, secret), do: Adapter.signed?(raw_body, headers, @header, secret)

  @doc "Plane writes the state of a work item; nothing else of the harness's is written."
  @impl true
  def writable, do: ["state"]

  @doc """
  Sets a work item's state through Plane's v2 API.

  The egress config names `base_url`, `workspace` (the slug), `token_var`
  (the environment variable holding the API key) and `state_ids`, which maps
  each project to its own state ids by canonical state: Plane's states are
  per project, so a canonical state is a different id in each.
  """
  @impl true
  def write(ref, change, config) do
    with {:ok, state_id} <- state_id(ref.project, change.attributes["state"], config[:state_ids]),
         {:ok, token} <- Adapter.credential(config) do
      url =
        "#{base_url(config)}/api/v2/workspaces/#{config[:workspace]}/projects/#{ref.project}/work-items/#{ref.external_id}/"

      case Adapter.request(:patch, url, [{"x-api-key", token}], %{"state_id" => state_id}, config) do
        {:ok, 200, %{"updated_at" => version}} -> {:ok, %{version: version}}
        {:ok, status, _body} -> {:error, {:http, status}}
        {:error, _} = error -> error
      end
    end
  end

  defp base_url(config), do: config[:base_url] || "https://plane.invalid"

  defp state_id(_project, nil, _table), do: {:error, {:nothing_to_write, "plane"}}

  defp state_id(project, state, table) when is_map(table) do
    case table[project][state] do
      nil -> {:error, {:unmapped_state, state}}
      id -> {:ok, id}
    end
  end

  defp state_id(_project, _state, _table), do: {:error, {:unmapped_state, :no_table}}

  @impl true
  def decode(payload, config) when is_map(payload) and is_map(config) do
    case event(payload) do
      {:ok, :workitem} ->
        case payload["data"] do
          data when is_map(data) and map_size(data) > 0 -> {:ok, landing(data, config)}
          _ -> {:ignore, :deleted}
        end

      {:ok, other} ->
        {:ignore, {:event, other}}

      :error ->
        {:error, {:event, payload["event"]}}
    end
  end

  def decode(_payload, _config), do: {:error, {:payload, :not_a_map}}

  @verbs ["created", "updated", "deleted", "archived"]

  # The event in either form it arrives: `workitem.updated`, or
  # `WebhookScope.ScopeChoices.WORK_ITEM_UPDATED`. Only the bare forms are
  # about the work item itself; `workitem.comment.created` and its like are
  # about something attached to it, which this adapter does not follow.
  defp event(%{"event" => event}) when is_binary(event) do
    case String.split(event, ".") do
      ["workitem", verb] when verb in @verbs ->
        {:ok, :workitem}

      [_, _, "WORK_ITEM_" <> upper] when upper in ["CREATED", "UPDATED", "DELETED", "ARCHIVED"] ->
        {:ok, :workitem}

      _ ->
        {:ok, String.downcase(event)}
    end
  end

  defp event(_), do: :error

  defp landing(data, config) do
    data = Map.new(data, fn {k, v} -> {k, none(v)} end)
    state_id = data["state_id"]
    group = config[:state_groups][state_id]
    name = config[:state_names][state_id]
    state = Adapter.state(group, name, @groups, config[:overrides] || %{})
    updated_at = Adapter.time(data["updated_at"])
    who = data["updated_by_id"]

    # The adapter says `true` only when it knows the change is the harness's
    # own. Otherwise it says nothing (`nil`), and the ingress decides by the
    # version against what the harness last wrote.
    {origin, actor, echo} =
      cond do
        who == config[:self_user_id] and is_binary(who) -> {:import, who, true}
        is_binary(who) -> {:human, who, nil}
        true -> {:import, nil, nil}
      end

    attributes =
      %{"title" => text(data["name"]), "description" => text(data["description_html"])}
      |> maybe("state", state && Atom.to_string(state))
      |> maybe("kind", kind_of(data["type_id"], config[:types]))

    [
      system: "plane",
      project: data["project_id"],
      external_id: data["id"],
      external_key: text(data["identifier"]),
      version: data["updated_at"],
      observed_at: updated_at,
      origin: origin,
      actor: actor,
      echo: echo,
      attributes: Enum.reject(attributes, fn {_k, v} -> is_nil(v) end) |> Map.new()
    ]
  end

  # Plane's webhook writes a null as the string "None".
  defp none("None"), do: nil
  defp none(other), do: other

  defp text(nil), do: nil
  defp text(""), do: nil

  defp text(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp text(_), do: nil

  defp maybe(map, _key, nil), do: map
  defp maybe(map, key, value), do: Map.put(map, key, value)

  defp kind_of(nil, _types), do: nil

  defp kind_of(type_id, types) when is_map(types) do
    case types[type_id] do
      nil -> nil
      kind -> Atom.to_string(kind)
    end
  end

  defp kind_of(_type_id, _types), do: nil
end
