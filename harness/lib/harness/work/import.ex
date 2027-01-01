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

  alias Harness.Work.{Assertion, Fold, Item, Land, Policy, Ref}
  alias Harness.Work.Adapter.GitHub
  alias Harness.Work.GitHubAccess

  @doc """
  Previews or applies a GitHub repository import.

  Options: `:apply` (default `false`).
  """
  @spec github(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def github(repo, opts \\ []) when is_binary(repo) do
    with {:ok, owner, name} <- GitHubAccess.prepare(repo) do
      config = GitHubAccess.adapter_config(repo)

      read_opts =
        GitHubAccess.read_opts(
          per_page: 100,
          max_pages: GitHub.max_pages(),
          include_pull_requests: true
        )

      case GitHub.list_issues(
             %{owner: owner, repo: name, state: "all"},
             read_opts
           ) do
        {:ok, issues} ->
          plan_and_maybe_apply(issues, repo, config, Keyword.get(opts, :apply, false))

        {:error, reason} ->
          {:error, GitHubAccess.error_reason(reason)}
      end
    end
  end

  defp plan_and_maybe_apply(issues, repo, config, apply?) do
    with {:ok, decoded} <- decode_all(issues, config),
         classified = Enum.map(decoded, &classify/1),
         {:ok, report} <- maybe_apply(classified, apply?) do
      counts = counts(report)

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

  defp decode_all(issues, config) do
    issues
    |> Enum.reduce_while({:ok, []}, fn issue, {:ok, acc} ->
      case GitHub.decode(issue, config) do
        {:ok, fields} ->
          {:cont, {:ok, [{:issue, fields} | acc]}}

        {:ignore, reason} ->
          {:cont, {:ok, [{:ignored, reason} | acc]}}

        {:error, reason} ->
          {:halt,
           {:error, "GitHub issue could not be decoded: #{GitHubAccess.reason_text(reason)}"}}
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
            if fold_would_change?(item, fields),
              do: {:changed, fields},
              else: {:left_alone, fields}

          _ ->
            {:changed, fields}
        end
    end
  end

  # Preview must ask what the fold would hold after the landing's statements,
  # not compare the source's value with held columns: the harness owns state,
  # so a claimed item is active while its GitHub issue is open.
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
         "GitHub landing failed after #{landed_count} issues landed: #{GitHubAccess.reason_text(reason)}"}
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
end
