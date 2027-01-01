defmodule Harness.Work.Import do
  @moduledoc """
  Reads GitHub issues into the work-item sync.

  `github/2` is a preview unless `apply: true`. It reads every issue page
  first, decodes each issue with `Harness.Work.Adapter.GitHub.decode/2`, and
  only then reports or lands them. If any page fails or the page cap is
  reached, nothing is landed and the command returns an error.

  Host configuration is in `config :harness, :github_work`:

    * `repos` - the allow-list of `OWNER/REPO` strings that may be read; an
      empty list allows none.
    * `token` - the token read in `config/runtime.exs` from
      `HARNESS_GITHUB_WORK_TOKEN`; unset means "not configured". The token is
      never an argument, never printed and never included in an error.
    * `overrides` - an optional label-to-state table, applied to open issues
      only.

  The command's result carries the counts `opened`, `changed`, `left_alone`
  and `ignored` (with `ignored_reasons`), plus `rate_limit` only when the
  configured transport exposes one.
  """

  alias Harness.Execution.Identity
  alias Harness.Work.{Item, Land, Ref}
  alias Harness.Work.Adapter.GitHub

  @repo_pattern ~r/^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/

  @doc """
  Previews or applies a GitHub repository import.

  Options: `:apply` (default `false`).
  """
  @spec github(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def github(repo, opts \\ []) when is_binary(repo) do
    with :ok <- validate_repo(repo),
         :ok <- allowed_repo(repo),
         :ok <- configured?() do
      config = adapter_config(repo)

      read_opts = [
        actor: Identity.owner_actor(),
        context: %{execution_context: :live},
        per_page: 100,
        max_pages: GitHub.max_pages(),
        include_pull_requests: true
      ]

      case GitHub.list_issues(%{owner: owner(repo), repo: name(repo)}, read_opts) do
        {:ok, issues} ->
          plan_and_maybe_apply(issues, repo, config, Keyword.get(opts, :apply, false))

        {:error, reason} ->
          {:error, error_reason(reason)}
      end
    end
  end

  defp validate_repo(repo) do
    if Regex.match?(@repo_pattern, repo),
      do: :ok,
      else: {:error, "repository must be OWNER/REPO"}
  end

  defp allowed_repo(repo) do
    repos =
      case config_value(github_work(), :repos) ||
             config_value(Harness.Work.Intake.config("github"), :repos) do
        list when is_list(list) -> Enum.map(list, &to_string/1)
        _ -> []
      end

    if repo in repos,
      do: :ok,
      else: {:error, "repository not allowed: #{repo}"}
  end

  defp configured? do
    token = config_value(github_work(), :token) || transport_token()
    if is_binary(token) and String.trim(token) != "", do: :ok, else: {:error, "not configured"}
  end

  defp transport_token do
    case Application.get_env(:ash_operations_github, AshOperationsGithub.Transport) do
      config when is_list(config) -> Keyword.get(config, :token)
      config when is_map(config) -> Map.get(config, :token) || Map.get(config, "token")
      _ -> nil
    end
  end

  defp adapter_config(repo) do
    work_overrides = config_value(github_work(), :overrides)
    adapter_overrides = config_value(Harness.Work.Intake.config("github"), :overrides)
    %{project: repo, overrides: work_overrides || adapter_overrides || %{}}
  end

  defp github_work do
    case Application.get_env(:harness, :github_work) do
      map when is_map(map) -> map
      list when is_list(list) -> Map.new(list)
      _ -> %{}
    end
  end

  defp config_value(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  defp config_value(_map, _key), do: nil

  defp owner(repo), do: repo |> String.split("/", parts: 2) |> hd()
  defp name(repo), do: repo |> String.split("/", parts: 2) |> Enum.at(1)

  defp plan_and_maybe_apply(issues, repo, config, apply?) do
    with {:ok, decoded} <- decode_all(issues, config) do
      classified = Enum.map(decoded, &classify/1)

      with :ok <- maybe_apply(classified, apply?) do
        counts = counts(classified)

        {:ok,
         %{
           mode: if(apply?, do: "apply", else: "preview"),
           repository: repo,
           opened: counts.opened,
           changed: counts.changed,
           left_alone: counts.left_alone,
           ignored: counts.ignored,
           ignored_reasons: reasons_list(counts.ignored_reasons)
         }
         |> put_rate_limit()}
      end
    end
  end

  defp decode_all(issues, config) do
    issues
    |> Enum.reduce_while({:ok, []}, fn issue, {:ok, acc} ->
      case GitHub.decode(issue, config) do
        {:ok, fields} ->
          {:cont, {:ok, [{:issue, fields} | acc]}}

        {:ignore, reason} ->
          {:cont, {:ok, [{:ignored, reason} | acc]}}

        {:error, reason} ->
          {:halt, {:error, "GitHub issue could not be decoded: #{reason_text(reason)}"}}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      {:error, _} = error -> error
    end
  end

  defp classify({:ignored, reason}), do: {:ignored, reason}

  defp classify({:issue, fields}) do
    case Ref.locate(fields[:system], fields[:project], fields[:external_id]) do
      nil ->
        {:opened, fields}

      %Ref{item_id: item_id} ->
        case Ash.get(Item, item_id, domain: Harness.Domain, authorize?: false) do
          {:ok, item} ->
            if changed?(item, fields[:attributes]),
              do: {:changed, fields},
              else: {:left_alone, fields}

          _ ->
            {:changed, fields}
        end
    end
  end

  defp changed?(%Item{} = item, attributes) when is_map(attributes) do
    Enum.any?(attributes, fn {name, value} ->
      current = Map.get(item, String.to_existing_atom(name))
      current = if is_atom(current), do: Atom.to_string(current), else: current
      current != value
    end)
  end

  defp maybe_apply(_classified, false), do: :ok

  defp maybe_apply(classified, true) do
    Enum.reduce_while(classified, :ok, fn
      {kind, fields}, :ok when kind in [:opened, :changed] ->
        case Land.land(fields) do
          {:ok, _landed} -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, "GitHub landing failed: #{reason_text(reason)}"}}
        end

      _, :ok ->
        {:cont, :ok}
    end)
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
  defp reason_key({:action, action}) when is_binary(action), do: "action: #{action}"
  defp reason_key(reason), do: inspect(reason)

  defp reasons_list(map) do
    map
    |> Enum.sort_by(fn {reason, _count} -> reason end)
    |> Enum.map(fn {reason, count} -> %{reason: reason, count: count} end)
  end

  defp put_rate_limit(result) do
    case GitHub.rate_limit() do
      nil -> result
      limit -> Map.put(result, :rate_limit, limit)
    end
  end

  defp error_reason({:page_cap, operation, cap}),
    do: "GitHub read stopped: page cap reached for #{operation} after #{cap} pages"

  defp error_reason(%AshOperations.Error{} = error) do
    case AshOperations.Error.unwrap(error) do
      %{reason: :not_configured} -> "not configured"
      %{reason: :rate_limited} -> "GitHub rate limited"
      %{reason: reason} -> "GitHub read failed: #{inspect(reason)}"
      _ -> "GitHub read failed"
    end
  end

  defp error_reason(:not_configured), do: "not configured"
  defp error_reason(reason), do: "GitHub read failed: #{inspect(reason)}"

  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp reason_text(reason), do: inspect(reason)
end
