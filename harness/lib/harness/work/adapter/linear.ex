defmodule Harness.Work.Adapter.Linear do
  @moduledoc """
  Linear's webhook for an issue.

  Linear posts one signed notification per change: `action` is `create`,
  `update` or `remove`; `type` is the entity (`Issue` for the ones this
  adapter follows); `data` is the issue as Linear's GraphQL API shapes it; and
  `actor` is who did it, with a `type`.

  ## State

  Linear sorts every state into one of five workflow types: `backlog`,
  `unstarted`, `started`, `completed` and `canceled`. The type is in the
  payload, so no lookup is needed; a project that has a review or blocked
  state names it in `overrides`.

  ## Config

    * `overrides` — a state's name to a canonical state.
    * `self_actor_id` — the harness's own account or integration in Linear.
      A notification whose actor is this is the echo of its own write.

  ## Who spoke

  An actor of type `user` other than the harness is a person's edit
  (`origin: :human`, who in `actor`). Anything else (an integration, a
  deleted actor) is `origin: :import`. Linear also says when the change
  happened, in `createdAt`, which is the landing's `observed_at`.

  A `remove` is not landed: the sync has no retraction through the ingress
  yet, so it is ignored until it does.
  """

  @behaviour Harness.Work.Adapter

  alias Harness.Work.Adapter

  @header "linear-signature"

  @groups %{
    "backlog" => :open,
    "unstarted" => :open,
    "started" => :active,
    "completed" => :done,
    "canceled" => :cancelled
  }

  @doc "Linear's workflow types as this adapter decodes them by default."
  def groups, do: @groups

  @doc "The header Linear signs with."
  def signature_header, do: @header

  @impl true
  def verify(raw_body, headers, secret), do: Adapter.signed?(raw_body, headers, @header, secret)

  @doc "Linear writes the state of an issue; nothing else of the harness's is written."
  @impl true
  def writable, do: ["state"]

  @update """
  mutation($id: String!, $stateId: String!) {
    issueUpdate(id: $id, input: {stateId: $stateId}) {
      success
      issue { updatedAt }
    }
  }
  """

  @doc """
  Sets an issue's state through Linear's GraphQL API.

  The egress config names `token_var` (the environment variable holding the
  API key) and `state_ids`, which maps each team key to its state ids by
  canonical state. `base_url` is optional and defaults to Linear's API.
  """
  @impl true
  def write(ref, change, config) do
    with {:ok, state_id} <- state_id(ref.project, change.attributes["state"], config[:state_ids]),
         {:ok, token} <- Adapter.credential(config) do
      body = %{query: @update, variables: %{id: ref.external_id, stateId: state_id}}

      case Adapter.request(
             :post,
             base_url(config),
             [{"authorization", "Bearer " <> token}],
             body,
             config
           ) do
        {:ok, 200,
         %{
           "data" => %{
             "issueUpdate" => %{"success" => true, "issue" => %{"updatedAt" => version}}
           }
         }} ->
          {:ok, %{version: version}}

        {:ok, 200, %{"data" => %{"issueUpdate" => %{"success" => false}}}} ->
          {:error, :refused}

        {:ok, status, _body} ->
          {:error, {:http, status}}

        {:error, _} = error ->
          error
      end
    end
  end

  defp base_url(config), do: config[:base_url] || "https://api.linear.app/graphql"

  defp state_id(_team, nil, _table), do: {:error, {:nothing_to_write, "linear"}}

  defp state_id(team, state, table) when is_map(table) do
    case table[team][state] do
      nil -> {:error, {:unmapped_state, state}}
      id -> {:ok, id}
    end
  end

  defp state_id(_team, _state, _table), do: {:error, {:unmapped_state, :no_table}}

  @impl true
  def decode(%{"type" => "Issue", "action" => action, "data" => issue} = payload, config)
      when is_map(issue) and is_map(config) do
    case action do
      a when a in ["create", "update"] -> {:ok, landing(issue, payload, config)}
      "remove" -> {:ignore, :removed}
      other -> {:error, {:action, other}}
    end
  end

  def decode(%{"type" => other}, _config) when is_binary(other), do: {:ignore, {:type, other}}
  def decode(_payload, _config), do: {:error, {:payload, :not_an_issue_event}}

  defp landing(issue, payload, config) do
    state = issue["state"] || %{}
    team = issue["team"] || %{}
    actor = payload["actor"] || %{}
    self = config[:self_actor_id]

    canonical =
      Adapter.state(state["type"], state["name"], @groups, config[:overrides] || %{})

    # `true` only when the adapter knows it is the harness's own write;
    # otherwise unsaid, and the ingress decides by the version.
    {origin, who, echo} =
      cond do
        is_binary(self) and actor["id"] == self -> {:import, actor["id"], true}
        actor["type"] == "user" -> {:human, actor["id"], nil}
        true -> {:import, nil, nil}
      end

    attributes =
      %{"title" => text(issue["title"]), "description" => text(issue["description"])}
      |> maybe("state", canonical && Atom.to_string(canonical))

    [
      system: "linear",
      project: team["key"],
      external_id: issue["id"],
      external_key: text(issue["identifier"]),
      url: text(issue["url"]),
      version: issue["updatedAt"],
      observed_at: Adapter.time(payload["createdAt"]) || Adapter.time(issue["updatedAt"]),
      origin: origin,
      actor: who,
      echo: echo,
      attributes: Enum.reject(attributes, fn {_k, v} -> is_nil(v) end) |> Map.new()
    ]
  end

  defp text(nil), do: nil
  defp text(""), do: nil

  defp text(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp text(_), do: nil

  defp maybe(map, _key, nil), do: map
  defp maybe(map, key, value), do: Map.put(map, key, value)
end
