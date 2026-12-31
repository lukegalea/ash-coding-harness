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
  """

  alias Harness.Work.Adapter.GitHub.Api

  @header "x-hub-signature-256"
  @default_per_page 100
  @max_pages 20

  @doc "The header GitHub signs a webhook delivery with."
  @spec signature_header() :: String.t()
  def signature_header, do: @header

  @doc """
  Verifies a GitHub webhook signature over `raw_body` in constant time.
  Refuses when the secret is unset/empty, the header is missing, it is not
  `sha256=<64 hex>`, or the digest does not match.
  """
  @spec verify(binary(), map(), binary() | nil) :: :ok | {:error, :bad_signature}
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

  @doc "The default page size: GitHub's maximum of 100."
  def default_per_page, do: @default_per_page

  @doc "The default page cap for a list read."
  def max_pages, do: @max_pages

  @doc "Lists a repository's issues, dropping entries that are pull requests."
  @spec list_issues(map(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_issues(params, opts \\ []) when is_map(params) do
    with {:ok, entries} <- paged_list(:list_issues, params, opts) do
      {:ok, Enum.reject(entries, &pull_request?/1)}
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

  defp header(headers, name) do
    Enum.find_value(headers, fn
      {key, value} when is_binary(key) and is_binary(value) ->
        if String.downcase(key) == name, do: value

      _ ->
        nil
    end)
  end
end
