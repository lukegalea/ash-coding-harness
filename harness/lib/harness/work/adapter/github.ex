defmodule Harness.Work.Adapter.GitHub do
  @moduledoc """
  GitHub's read-only work adapter.

  The webhook signature half (`verify/3`) is unchanged. The read functions call
  the pinned `AshOperationsGithub.Api` operations on
  `Harness.Work.Adapter.GitHub.Api` through its code interface, with the
  caller's `actor` and `context`. Every call must carry
  `context: %{execution_context: :live}`: `AshOperations` refuses a missing or
  non-live context before anything is sent, and the resource's policy admits
  only the owner actor. No read function holds a token or makes a raw HTTP
  call; without a configured transport token the call answers
  `{:error, :not_configured}` (wrapped in the provider error).

  ## Reads and paging

  All list operations page from page 1 with `per_page` (default and maximum
  100, GitHub's limit) until a page comes back shorter than `per_page`. A
  full run of pages is refused with `{:error, {:page_cap, operation, cap}}`
  after `max_pages` (default #{20}); a short list is never returned as if it
  were complete.

  `list_issues` drops entries carrying GitHub's `"pull_request"` key.
  `list_check_runs_for_ref` returns GitHub's map (`"total_count"` and
  `"check_runs"`) with the check runs accumulated across pages.
  `get_combined_status_for_ref` returns its map (`"state"`, `"total_count"`,
  `"statuses"`) with statuses accumulated across pages; a `"pending"` state
  with `"total_count"` 0 means there are no statuses, not that one is running.

  Titles, bodies and comments are returned as GitHub's decoded JSON and are
  untrusted data. They are not instructions and are never passed to a shell.

  Known limit: GitHub's `updated_at` has whole-second resolution, so two
  changes within one second can leave the earlier folded value standing until
  the next change.
  """

  alias Harness.Work.Adapter
  alias Harness.Work.Adapter.GitHub.{Api, RulesApi}

  @behaviour Harness.Work.Adapter

  @header "x-hub-signature-256"
  @default_per_page 100
  @max_pages 20

  # The `issues` webhook actions that can change a work item. comment events
  # carry an `issue` too and are not issues actions; deleted/transferred and
  # other actions are ignored with a reason.
  @issue_actions ~w(opened edited closed reopened labeled unlabeled assigned unassigned
                   milestoned demilestoned typed untyped)

  @doc "The header GitHub signs a webhook delivery with."
  @spec signature_header() :: String.t()
  def signature_header, do: @header

  @doc "GitHub's issue states and close reasons as this adapter decodes them."
  def groups do
    %{
      "open" => :open,
      "completed" => :done,
      "not_planned" => :cancelled,
      "duplicate" => :cancelled,
      "closed_unknown" => :cancelled
    }
  end

  @doc "GitHub is read-only in the work sync: no attribute is writable."
  @impl true
  def writable, do: []

  @doc "GitHub's read-only work adapter refuses every write."
  @impl true
  def write(_ref, _change, _config), do: {:error, :read_only}

  @doc """
  Verifies a GitHub webhook signature over `raw_body` in constant time.
  Refuses when the secret is unset/empty, the header is missing, it is not
  `sha256=<64 hex>`, or the digest does not match.
  """
  @spec verify(binary(), map(), binary() | nil) :: :ok | {:error, :bad_signature}
  @impl true
  def verify(raw_body, headers, secret)
      when is_binary(raw_body) and is_map(headers) and is_binary(secret) and
             byte_size(secret) > 0 do
    with value when is_binary(value) <- header(headers, @header),
         "sha256=" <> signature <- value,
         true <- byte_size(signature) == 64,
         expected =
           :crypto.mac(:hmac, :sha256, secret, raw_body)
           |> Base.encode16(case: :lower),
         true <- Plug.Crypto.secure_compare(String.downcase(signature), expected) do
      :ok
    else
      _ -> {:error, :bad_signature}
    end
  end

  def verify(_raw_body, _headers, _secret), do: {:error, :bad_signature}

  @doc """
  Turns a GitHub issue into the fields `Harness.Work.Land.land/1` takes.

  It accepts an issue read through GitHub's API (the map `get_issue/2`
  returns) and the `issues` webhook envelope (`action`, `issue`,
  `repository`, `sender`). A pull request is ignored, never landed as an
  issue; a deleted issue is ignored.

  State is `open` or `closed` with a close reason: `completed` (and an empty
  reason, which GitHub shows as completed) is `done`; `not_planned`,
  `duplicate` and any unknown close reason are `cancelled`. A project's own
  label table (`config[:overrides]`) may override an open issue's state by
  label name; no default label names are hard-coded, and labels never turn
  closed work back into open work. A human sender (`type: "User"`) is
  `origin: :human`, with its login in `actor` for a webhook; a `Bot` or `App`
  is `origin: :import`.
  An API issue read credits its author for the origin but leaves `actor` nil,
  because only a webhook says who acted.

  Only the named `issues` actions are landed; a comment event (which also
  carries an `issue`) is ignored, as are deleted and transferred issues and
  other actions, with a reason.

  `config[:project]` is the repository (`owner/repo`) for an API issue; a
  webhook payload supplies it in `repository.full_name`. A configured
  `self_actor_id`/`self_login` makes the echo of a harness write
  `echo: true`, as for the other adapters.
  """
  @impl true
  def decode(%{"issue" => issue} = payload, config) when is_map(issue) and is_map(config) do
    cond do
      Map.has_key?(payload, "comment") ->
        {:ignore, :comment}

      pull_request?(issue) ->
        {:ignore, :pull_request}

      payload["action"] == "deleted" ->
        {:ignore, :deleted}

      payload["action"] == "transferred" ->
        {:ignore, :transferred}

      payload["action"] not in @issue_actions ->
        {:ignore, {:action, payload["action"]}}

      true ->
        with {:ok, project} <- project_of(payload, issue, config) do
          {:ok, landing(issue, payload["sender"] || issue["user"], project, config)}
        end
    end
  end

  def decode(%{"comment" => _}, _config), do: {:ignore, :comment}
  def decode(%{"pull_request" => _}, _config), do: {:ignore, :pull_request}

  def decode(issue, config) when is_map(issue) and is_map(config) do
    cond do
      pull_request?(issue) ->
        {:ignore, :pull_request}

      is_binary(issue["id"]) or is_integer(issue["id"]) ->
        with {:ok, project} <- project_of(%{}, issue, config) do
          {:ok, landing(issue, issue["user"], project, config, actor?: false)}
        end

      true ->
        {:error, {:payload, :not_an_issue}}
    end
  end

  def decode(_payload, _config), do: {:error, {:payload, :not_a_map}}

  @doc "The default page size: GitHub's maximum of 100."
  def default_per_page, do: @default_per_page

  @doc "The default page cap for a list read."
  def max_pages, do: @max_pages

  @doc """
  GitHub's remaining rate limit when the transport exposes one.

  The pinned transport does not expose rate-limit headers today; this returns
  `nil` rather than adding an upstream hook. A transport that adds
  `rate_limit/0` or `rate_limit/1` is printed by the import command.
  """
  def rate_limit do
    transport = AshOperationsGithub.Transport

    cond do
      Code.ensure_loaded?(transport) and function_exported?(transport, :rate_limit, 0) ->
        apply(transport, :rate_limit, [])

      Code.ensure_loaded?(transport) and function_exported?(transport, :rate_limit, 1) ->
        apply(transport, :rate_limit, [Application.get_env(:ash_operations_github, transport, [])])

      true ->
        nil
    end
  rescue
    _ -> nil
  catch
    _kind, _reason -> nil
  end

  @doc """
  Lists a repository's issues.

  By default entries that are pull requests are dropped. Pass
  `include_pull_requests: true` to keep them so a caller can report why it
  ignored them.
  """
  @spec list_issues(map(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_issues(params, opts \\ []) when is_map(params) do
    with {:ok, entries} <- paged_list(:list_issues, params, opts) do
      if Keyword.get(opts, :include_pull_requests, false),
        do: {:ok, entries},
        else: {:ok, Enum.reject(entries, &pull_request?/1)}
    end
  end

  @doc "Reads one issue."
  @spec get_issue(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_issue(params, opts \\ []) when is_map(params), do: call(:get_issue, params, opts)

  @doc "Lists the comments on an issue or pull request conversation."
  def list_issue_comments(params, opts \\ []) when is_map(params),
    do: paged_list(:list_issue_comments, params, opts)

  @doc "Lists what happened to an issue."
  def list_issue_events(params, opts \\ []) when is_map(params),
    do: paged_list(:list_issue_events, params, opts)

  @doc "Lists a repository's labels."
  def list_labels(params, opts \\ []) when is_map(params),
    do: paged_list(:list_labels, params, opts)

  @doc "Lists a repository's pull requests."
  def list_pull_requests(params, opts \\ []) when is_map(params),
    do: paged_list(:list_pull_requests, params, opts)

  @doc "Reads one pull request."
  @spec get_pull_request(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_pull_request(params, opts \\ []) when is_map(params),
    do: call(:get_pull_request, params, opts)

  @doc "Lists the files a pull request changes, paged; GitHub stops at 3,000 files."
  def list_pull_request_files(params, opts \\ []) when is_map(params),
    do: paged_list(:list_pull_request_files, params, opts)

  @doc "Reads one repository, including its default branch."
  def get_repository(params, opts \\ []) when is_map(params),
    do: call(:get_repository, params, opts)

  @doc "Reads one branch, including the checks classic protection requires."
  def get_branch(params, opts \\ []) when is_map(params),
    do: call(:get_branch, params, opts)

  @doc "Reads every page of the rules every ruleset applies to one branch."
  def list_branch_rules(params, opts \\ []) when is_map(params) do
    with {:ok, per_page} <- per_page(params, opts) do
      collect_rules(params, opts, per_page, max_pages(opts), 1, [])
    end
  end

  @doc "Lists the reviews of a pull request."
  def list_pull_request_reviews(params, opts \\ []) when is_map(params),
    do: paged_list(:list_pull_request_reviews, params, opts)

  @doc "Lists the line comments of a pull request."
  def list_pull_request_review_comments(params, opts \\ []) when is_map(params),
    do: paged_list(:list_pull_request_review_comments, params, opts)

  @doc "Reads a ref's check runs as GitHub's `total_count`/`check_runs` map, accumulated across pages."
  @spec list_check_runs_for_ref(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_check_runs_for_ref(params, opts \\ []) when is_map(params),
    do: paged_map(:list_check_runs_for_ref, params, opts, "check_runs")

  @doc """
  Reads GitHub's combined commit-status map, accumulated across pages.
  A `"pending"` state with `"total_count"` 0 means there are no statuses.
  """
  @spec get_combined_status_for_ref(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_combined_status_for_ref(params, opts \\ []) when is_map(params),
    do: paged_map(:get_combined_status_for_ref, params, opts, "statuses")

  # -- paging -----------------------------------------------------------------

  defp paged_list(operation, params, opts) do
    with {:ok, per_page} <- per_page(params, opts) do
      cap = max_pages(opts)

      collect(operation, params, opts, per_page, cap, 1, [], fn
        page when is_list(page) -> {:ok, page}
        _other -> {:error, {:bad_response, operation}}
      end)
    end
  end

  defp paged_map(operation, params, opts, key) do
    with {:ok, per_page} <- per_page(params, opts) do
      cap = max_pages(opts)

      collect_map(operation, params, opts, per_page, cap, 1, nil, [], key)
    end
  end

  defp collect(operation, params, opts, per_page, cap, page, acc, extract) do
    case call(operation, page_params(params, per_page, page), opts) do
      {:ok, body} ->
        with {:ok, entries} <- extract.(body) do
          acc = acc ++ entries

          cond do
            length(entries) < per_page ->
              {:ok, acc}

            page >= cap ->
              {:error, {:page_cap, operation, cap}}

            true ->
              collect(operation, params, opts, per_page, cap, page + 1, acc, extract)
          end
        end

      {:error, _} = error ->
        error
    end
  end

  defp collect_map(operation, params, opts, per_page, cap, page, base, acc, key) do
    case call(operation, page_params(params, per_page, page), opts) do
      {:ok, %{} = body} ->
        case Map.get(body, key) do
          entries when is_list(entries) ->
            acc = acc ++ entries
            base = base || body

            cond do
              length(entries) < per_page ->
                {:ok, Map.put(base, key, acc)}

              page >= cap ->
                {:error, {:page_cap, operation, cap}}

              true ->
                collect_map(operation, params, opts, per_page, cap, page + 1, base, acc, key)
            end

          _other ->
            {:error, {:bad_response, operation}}
        end

      {:ok, _other} ->
        {:error, {:bad_response, operation}}

      {:error, _} = error ->
        error
    end
  end

  # GitHub's page size is an integer 1..100. A text form is cast before
  # paging so the comparison with a page's length is numeric, never a binary
  # (in Elixir a number sorts before a binary, which would stop at page one).
  defp per_page(params, opts) do
    raw =
      Keyword.get(opts, :per_page) || Map.get(params, :per_page) || Map.get(params, "per_page") ||
        @default_per_page

    case raw do
      n when is_integer(n) and n >= 1 and n <= 100 ->
        {:ok, n}

      s when is_binary(s) ->
        case Integer.parse(String.trim(s)) do
          {n, ""} when n >= 1 and n <= 100 -> {:ok, n}
          _ -> {:error, {:invalid_per_page, s}}
        end

      other ->
        {:error, {:invalid_per_page, other}}
    end
  end

  defp max_pages(opts) do
    case Keyword.get(opts, :max_pages, @max_pages) do
      cap when is_integer(cap) and cap > 0 -> cap
      _ -> @max_pages
    end
  end

  defp collect_rules(params, opts, per_page, cap, page, acc) do
    call_opts = Keyword.take(opts, [:actor, :context, :tenant])

    case RulesApi.list_branch_rules_page(page_params(params, per_page, page), call_opts) do
      {:ok, rules} when is_list(rules) ->
        acc = acc ++ rules

        cond do
          length(rules) < per_page ->
            {:ok, acc}

          page >= cap ->
            {:error, {:page_cap, :list_branch_rules, cap}}

          true ->
            collect_rules(params, opts, per_page, cap, page + 1, acc)
        end

      {:ok, _other} ->
        {:error, {:bad_response, :list_branch_rules}}

      {:error, _} = error ->
        error
    end
  end

  defp page_params(params, per_page, page) do
    params
    |> Map.drop([:per_page, "per_page", :page, "page"])
    |> Map.put(:per_page, per_page)
    |> Map.put(:page, page)
  end

  defp call(operation, params, opts) do
    call_opts = Keyword.take(opts, [:actor, :context, :tenant])
    apply(Api, operation, [params, call_opts])
  end

  defp pull_request?(entry), do: is_map(entry) and Map.has_key?(entry, "pull_request")

  defp landing(issue, actor, project, config, opts \\ []) do
    state = issue_state(issue, config)
    updated_at = Adapter.time(issue["updated_at"]) || Adapter.time(issue["created_at"])
    {origin, who, echo} = spoke(actor, config, Keyword.get(opts, :actor?, true))

    attributes =
      %{"title" => text(issue["title"]), "description" => text(issue["body"])}
      |> maybe("state", state && Atom.to_string(state))

    [
      system: "github",
      project: project,
      external_id: text_id(issue["id"]),
      external_key: external_key(issue, project),
      url: text(issue["html_url"]),
      version: text(issue["updated_at"]),
      observed_at: updated_at,
      origin: origin,
      actor: who,
      echo: echo,
      attributes: Enum.reject(attributes, fn {_k, v} -> is_nil(v) end) |> Map.new()
    ]
  end

  defp issue_state(issue, config) do
    overrides = config[:overrides] || %{}

    case issue["state"] do
      "open" ->
        label = label_override_name(issue["labels"], overrides)
        Adapter.state("open", label, groups(), overrides)

      "closed" ->
        # Labels stay after closing; they can override an open issue's state
        # only, never turn closed work back into active work.
        group =
          case issue["state_reason"] do
            reason when reason in [nil, "", "completed"] -> "completed"
            "not_planned" -> "not_planned"
            "duplicate" -> "duplicate"
            _unknown -> "closed_unknown"
          end

        Adapter.state(group, nil, groups(), %{})

      _ ->
        nil
    end
  end

  defp label_override_name(labels, overrides) when is_map(overrides) do
    Enum.find_value(List.wrap(labels), fn
      %{"name" => name} when is_binary(name) ->
        if Map.has_key?(overrides, name), do: name

      _ ->
        nil
    end)
  end

  defp label_override_name(_labels, _overrides), do: nil

  defp spoke(actor, config, keep_actor?) when is_map(actor) do
    login = text(actor["login"])
    type = actor["type"]
    self = config[:self_actor_id] || config[:self_login] || config[:self_actor]
    actor_value = if keep_actor?, do: login, else: nil

    cond do
      keep_actor? and is_binary(self) and is_binary(login) and login == self ->
        {:import, nil, true}

      type in ["Bot", "App"] ->
        {:import, nil, nil}

      type == "User" ->
        {:human, actor_value, nil}

      type == nil and is_binary(login) ->
        {:human, actor_value, nil}

      is_binary(login) ->
        {:import, nil, nil}

      true ->
        {:import, nil, nil}
    end
  end

  defp spoke(_actor, _config, _keep_actor?), do: {:import, nil, nil}

  defp project_of(payload, issue, config) do
    candidates = [
      get_in(payload, ["repository", "full_name"]),
      get_in(issue, ["repository", "full_name"]),
      config[:project],
      config[:repository],
      config[:repo],
      repo_from_url(issue["repository_url"]),
      repo_from_html_url(issue["html_url"])
    ]

    case Enum.find(candidates, &(is_binary(&1) and String.trim(&1) != "")) do
      nil -> {:error, {:project, :missing}}
      project -> {:ok, project}
    end
  end

  defp repo_from_url(url) when is_binary(url) do
    case Regex.run(~r{/repos/([^/]+/[^/]+)/?$}, url) do
      [_, project] -> project
      _ -> nil
    end
  end

  defp repo_from_url(_url), do: nil

  defp repo_from_html_url(url) when is_binary(url) do
    case Regex.run(~r{github\.com/([^/]+/[^/]+)/issues/\d+}, url) do
      [_, project] -> project
      _ -> nil
    end
  end

  defp repo_from_html_url(_url), do: nil

  defp external_key(issue, project) do
    number = issue["number"]

    cond do
      is_binary(project) and (is_integer(number) or is_binary(number)) ->
        text("#{project}##{number}")

      is_integer(number) or is_binary(number) ->
        text(to_string(number))

      true ->
        nil
    end
  end

  defp text_id(id) when is_binary(id) or is_integer(id), do: text(to_string(id))
  defp text_id(_id), do: nil

  defp text(nil), do: nil
  defp text(""), do: nil

  defp text(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp text(_), do: nil

  defp maybe(map, _key, nil), do: map
  defp maybe(map, key, value), do: Map.put(map, key, value)

  defp header(headers, name) do
    Enum.find_value(headers, fn
      {key, value} when is_binary(key) and is_binary(value) ->
        if String.downcase(key) == name, do: value

      _ ->
        nil
    end)
  end
end
