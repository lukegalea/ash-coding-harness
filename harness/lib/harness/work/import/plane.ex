defmodule Harness.Work.Import.Plane do
  @moduledoc """
  Reads Plane's work items into the work-item sync.

  `plane/1` is a preview unless `apply: true`. It reads every project of every
  workspace named in `HARNESS_PLANE_WORKSPACES` (comma-separated), each
  project's states and every issue page first, decodes each
  issue into a landing (system `plane`, the project's id, the issue's id,
  its identifier as the external key, its state mapped from Plane's workflow
  group), and only then reports or lands them. Archived, deleted and draft
  issues are ignored. If any read fails, nothing is landed.

  Configuration: `HARNESS_PLANE_URL` (required; there is no default) and the
  token from `HARNESS_PLANE_TOKEN`, else `PLANE_API_TOKEN`. The token is
  never printed and never included in an error.

  Host configuration is the same Plane adapter config the webhook intake
  uses (`config :harness, :work_adapters` -> `plane`): `overrides` (a state's
  name to a canonical state) and `types` (a work item type id to a kind).
  """

  alias Harness.Work.{Assertion, Fold, Item, Land, Policy, Ref}
  alias Harness.Work.Adapter
  alias Harness.Work.Adapter.Plane, as: PlaneAdapter

  @doc """
  Previews or applies a Plane import. Options: `:apply` (default `false`).
  """
  @spec plane(keyword()) :: {:ok, map()} | {:error, term()}
  def plane(opts \\ []) do
    with {:ok, token} <- token(),
         {:ok, base} <- base_url(),
         {:ok, workspaces} <- workspaces(),
         {:ok, projects} <- projects(base, token, workspaces),
         {:ok, states} <- states(base, token, projects),
         {:ok, entries} <- issues(base, token, projects, states) do
      classified = Enum.map(entries, &classify/1)

      with {:ok, report} <- maybe_apply(classified, Keyword.get(opts, :apply, false)) do
        counts = counts(report)

        {:ok,
         %{
           mode: if(Keyword.get(opts, :apply, false), do: "apply", else: "preview"),
           workspaces: workspaces,
           projects: length(projects),
           opened: counts.opened,
           changed: counts.changed,
           left_alone: counts.left_alone,
           ignored: counts.ignored,
           ignored_reasons: reasons_list(counts.ignored_reasons)
         }}
      end
    end
  end

  # --- configuration -------------------------------------------------------

  defp token do
    case System.get_env("HARNESS_PLANE_TOKEN") || System.get_env("PLANE_API_TOKEN") do
      t when is_binary(t) and t != "" -> {:ok, t}
      _ -> {:error, "not configured: no HARNESS_PLANE_TOKEN or PLANE_API_TOKEN"}
    end
  end

  defp base_url do
    case System.get_env("HARNESS_PLANE_URL") do
      url when is_binary(url) and url != "" -> {:ok, String.trim_trailing(String.trim(url), "/")}
      _ -> {:error, "not configured: no HARNESS_PLANE_URL"}
    end
  end

  defp workspaces do
    list =
      (System.get_env("HARNESS_PLANE_WORKSPACES") || "")
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    if list == [], do: {:error, "not configured: no HARNESS_PLANE_WORKSPACES"}, else: {:ok, list}
  end

  defp adapter_config do
    all = Application.get_env(:harness, :work_adapters, %{})

    plane =
      cond do
        is_map(all) -> Map.get(all, "plane") || Map.get(all, :plane)
        is_list(all) -> find_plane_config(all)
        true -> nil
      end

    case plane do
      m when is_map(m) -> Map.new(m, fn {k, v} -> {to_string(k), v} end)
      l when is_list(l) -> Map.new(l, fn {k, v} -> {to_string(k), v} end)
      _ -> %{}
    end
  end

  defp find_plane_config(list) do
    Enum.find_value(list, fn
      {key, value} when key in ["plane", :plane] -> value
      _ -> nil
    end)
  end

  # --- reads ---------------------------------------------------------------

  defp projects(base, token, workspaces) do
    Enum.reduce_while(workspaces, {:ok, []}, fn ws, {:ok, acc} ->
      case get_all(base, token, "/api/v1/workspaces/#{ws}/projects/") do
        {:ok, list} ->
          rows =
            for p <- list do
              %{
                ws: ws,
                base: base,
                id: p["id"],
                identifier: p["identifier"],
                name: p["name"]
              }
            end

          {:cont, {:ok, acc ++ rows}}

        {:error, reason} ->
          {:halt, {:error, "Plane projects read failed for #{ws}: #{reason_text(reason)}"}}
      end
    end)
  end

  defp states(base, token, projects) do
    Enum.reduce_while(projects, {:ok, %{}}, fn p, {:ok, acc} ->
      case get_all(base, token, "/api/v1/workspaces/#{p.ws}/projects/#{p.id}/states/") do
        {:ok, list} ->
          table =
            Map.new(list, fn s ->
              {s["id"], %{group: s["group"], name: s["name"]}}
            end)

          {:cont, {:ok, Map.put(acc, p.id, table)}}

        {:error, reason} ->
          {:halt,
           {:error, "Plane states read failed for #{p.identifier}: #{reason_text(reason)}"}}
      end
    end)
  end

  defp issues(base, token, projects, states) do
    Enum.reduce_while(projects, {:ok, []}, fn p, {:ok, acc} ->
      path = "/api/v1/workspaces/#{p.ws}/projects/#{p.id}/issues/"

      case get_all(base, token, path) do
        {:ok, list} ->
          rows =
            for issue <- list do
              {:issue, p, states[p.id] || %{}, issue}
            end

          {:cont, {:ok, acc ++ rows}}

        {:error, reason} ->
          {:halt,
           {:error, "Plane issues read failed for #{p.identifier}: #{reason_text(reason)}"}}
      end
    end)
  end

  # Every page of a Plane v1 list endpoint: the response carries `results`,
  # `next_page_results` and `next_cursor`.
  defp get_all(base, token, path) do
    url = base <> path <> "?per_page=100"

    case get_page(url, token, [], 0) do
      {:ok, list} -> {:ok, list}
      {:error, _} = error -> error
    end
  end

  @max_pages 80

  defp get_page(url, token, acc, page) when page < @max_pages do
    case Req.get(url, headers: [{"x-api-key", token}], receive_timeout: 30_000) do
      {:ok, %Req.Response{status: 200, body: %{"results" => results} = body}} ->
        acc = acc ++ results

        cond do
          body["next_page_results"] == true and is_binary(body["next_cursor"]) and
              body["next_cursor"] != "" ->
            next =
              url
              |> URI.parse()
              |> Map.put(:query, "per_page=100&cursor=#{body["next_cursor"]}")
              |> URI.to_string()

            get_page(next, token, acc, page + 1)

          body["next_page_results"] == true ->
            {:error, "next page without a cursor"}

          true ->
            {:ok, acc}
        end

      {:ok, %Req.Response{status: 200, body: results}} when is_list(results) ->
        {:ok, acc ++ results}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp get_page(_url, _token, _acc, _page), do: {:error, :page_cap}

  # --- decode --------------------------------------------------------------

  defp classify({:issue, project, states, issue}) do
    cond do
      issue["archived_at"] != nil ->
        {:ignored, :archived}

      issue["deleted_at"] != nil ->
        {:ignored, :deleted}

      issue["is_draft"] == true ->
        {:ignored, :draft}

      true ->
        {:ok, fields} = landing(project, states, issue)

        case Ref.locate(fields[:system], fields[:project], fields[:external_id]) do
          nil ->
            {:opened, fields}

          %Ref{item_id: item_id} ->
            case Ash.get(Item, item_id, domain: Harness.Domain, authorize?: false) do
              {:ok, item} ->
                if fold_would_change?(item, fields),
                  do: {:changed, fields},
                  else: {:left_alone, fields}

              _ ->
                {:changed, fields}
            end
        end
    end
  end

  defp landing(project, states, issue) do
    config = adapter_config()
    state_id = issue["state"]
    state_info = states[state_id] || %{}
    group = state_info[:group]
    overrides = Map.get(config, :overrides) || Map.get(config, "overrides") || %{}
    state = Adapter.state(group, state_info[:name], PlaneAdapter.groups(), overrides)
    updated_at = parse_time(issue["updated_at"])

    attributes =
      %{
        "title" => text(issue["name"]),
        "description" => text(issue["description_html"])
      }
      |> maybe("state", state && Atom.to_string(state))
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)
      |> Map.new()

    external_key =
      cond do
        is_binary(project.identifier) and is_integer(issue["sequence_id"]) ->
          "#{project.identifier}-#{issue["sequence_id"]}"

        true ->
          nil
      end

    {:ok,
     [
       system: "plane",
       project: project.id,
       external_id: issue["id"],
       external_key: external_key,
       version: issue["updated_at"],
       observed_at: updated_at,
       origin: :import,
       actor: nil,
       echo: nil,
       url: "#{project.base}/#{project.ws}/projects/#{project.id}/issues/#{issue["id"]}",
       attributes: attributes
     ]}
  end

  defp parse_time(nil), do: nil

  defp parse_time(str) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp text(nil), do: nil
  defp text(""), do: nil

  defp text(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp text(_), do: nil

  defp maybe(map, _key, nil), do: map
  defp maybe(map, key, value), do: Map.put(map, key, value)

  # --- apply ---------------------------------------------------------------

  defp maybe_apply(classified, false), do: {:ok, classified}
  defp maybe_apply(classified, true), do: apply_all(classified, [])

  defp apply_all([], acc), do: {:ok, Enum.reverse(acc)}

  defp apply_all([{:ignored, reason} | rest], acc),
    do: apply_all(rest, [{:ignored, reason} | acc])

  defp apply_all([{:left_alone, fields} | rest], acc),
    do: apply_all(rest, [{:left_alone, fields} | acc])

  defp apply_all([{kind, fields} | rest], acc) when kind in [:opened, :changed] do
    landed_count = Enum.count(acc, &match?({outcome, _} when outcome in [:opened, :changed], &1))

    case Land.land(fields) do
      {:ok, landed} ->
        outcome =
          cond do
            landed.opened -> :opened
            landed.changed != [] -> :changed
            true -> :left_alone
          end

        apply_all(rest, [{outcome, fields} | acc])

      {:error, reason} ->
        {:error,
         "Plane landing failed after #{landed_count} issues landed: #{reason_text(reason)}"}
    end
  end

  defp counts(classified) do
    base = %{opened: 0, changed: 0, left_alone: 0, ignored: 0, ignored_reasons: %{}}

    Enum.reduce(classified, base, fn
      {:opened, _}, acc ->
        %{acc | opened: acc.opened + 1}

      {:changed, _}, acc ->
        %{acc | changed: acc.changed + 1}

      {:left_alone, _}, acc ->
        %{acc | left_alone: acc.left_alone + 1}

      {:ignored, reason}, acc ->
        key = reason_key(reason)

        %{
          acc
          | ignored: acc.ignored + 1,
            ignored_reasons: Map.update(acc.ignored_reasons, key, 1, &(&1 + 1))
        }
    end)
  end

  defp reason_key(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_key(reason), do: inspect(reason)

  defp reasons_list(map) do
    map
    |> Enum.sort_by(fn {reason, _} -> reason end)
    |> Enum.map(fn {reason, count} -> %{reason: reason, count: count} end)
  end

  defp reason_text(reason) when is_binary(reason), do: redact_token(reason)
  defp reason_text(reason) when is_atom(reason), do: redact_token(Atom.to_string(reason))
  defp reason_text(reason), do: redact_token(inspect(reason))

  defp redact_token(text) do
    case System.get_env("HARNESS_PLANE_TOKEN") || System.get_env("PLANE_API_TOKEN") do
      token when is_binary(token) and token != "" -> String.replace(text, token, "[redacted]")
      _ -> text
    end
  end

  # --- fold comparison (the same rule the GitHub import uses) --------------

  defp fold_would_change?(%Item{} = item, fields) do
    rows = assertions(item) ++ synthetic_assertions(item, fields)
    %{merged: merged} = AshMdm.Assertions.fold(Policy.new([]), rows)

    wanted =
      merged
      |> Map.take(Fold.attributes())
      |> Map.new(fn {name, value} -> {String.to_existing_atom(name), Fold.cast(name, value)} end)

    Enum.any?(Fold.attributes(), fn name ->
      key = String.to_existing_atom(name)
      Map.has_key?(wanted, key) and wanted[key] != Map.get(item, key)
    end)
  end

  defp assertions(%Item{} = item) do
    Assertion
    |> Ash.Query.new()
    |> Ash.Query.set_argument(:item_id, item.id)
    |> Ash.Query.for_read(:for_item)
    |> Ash.read!(authorize?: false)
  end

  defp synthetic_assertions(%Item{} = item, fields) do
    observed_at = fields[:observed_at] || DateTime.utc_now()

    for {name, value} <- fields[:attributes] || %{}, not is_nil(value) do
      %{
        id: nil,
        golden_id: item.id,
        attribute: name,
        value: AshMdm.Assertions.wrap_value(value),
        origin_kind: fields[:origin],
        origin_ref: %{
          "system" => fields[:system],
          "project" => fields[:project],
          "external_id" => fields[:external_id],
          "version" => fields[:version],
          "actor" => fields[:actor]
        },
        source: fields[:system],
        band: nil,
        observed_at: observed_at,
        inserted_at: DateTime.utc_now()
      }
    end
  end
end
