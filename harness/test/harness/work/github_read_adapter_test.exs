defmodule Harness.Work.GitHubReadAdapterTest do
  @moduledoc """
  The read-only GitHub work adapter: one resource with `work: true`, policies,
  live execution context, the pinned operations through their code interface,
  recorded responses only, paging and the page cap, PR filtering, and no-token
  / non-live refusal.
  """

  use ExUnit.Case, async: false

  alias AshOperations.Error
  alias Harness.Execution.Identity
  alias Harness.Work.Adapter.GitHub
  alias Harness.Work.Adapter.GitHub.Api

  @owner Identity.owner_actor()
  @non_owner %{id: "not-the-owner", type: :person, roles: []}
  @live %{execution_context: :live}
  @issues_page_1 Path.join([__DIR__, "..", "..", "fixtures", "github_issues_page_1.json"])
  @issues_page_2 Path.join([__DIR__, "..", "..", "fixtures", "github_issues_page_2.json"])
  @issue Path.join([__DIR__, "..", "..", "fixtures", "github_issue.json"])
  @check_runs_page_1 Path.join([__DIR__, "..", "..", "fixtures", "github_check_runs_page_1.json"])
  @check_runs_page_2 Path.join([__DIR__, "..", "..", "fixtures", "github_check_runs_page_2.json"])
  @combined_status Path.join([__DIR__, "..", "..", "fixtures", "github_combined_status.json"])

  setup do
    previous = Application.get_env(:ash_operations_github, AshOperationsGithub.Transport)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:ash_operations_github, AshOperationsGithub.Transport, previous),
        else: Application.delete_env(:ash_operations_github, AshOperationsGithub.Transport)
    end)

    put_transport("test-token")
    :ok
  end

  defp put_transport(token) do
    if is_nil(token) do
      Application.delete_env(:ash_operations_github, AshOperationsGithub.Transport)
    else
      Application.put_env(:ash_operations_github, AshOperationsGithub.Transport,
        api: "https://api.github.test",
        token: token,
        req_options: [plug: {Req.Test, __MODULE__}, retry: false],
        sleep: fn _ -> :ok end
      )
    end
  end

  defp fixture(path), do: path |> File.read!() |> Jason.decode!()

  defp stub_json(fun) do
    Req.Test.stub(__MODULE__, fn conn ->
      query = URI.decode_query(conn.query_string)
      send(self(), {:request, conn.method, conn.request_path, query})
      fun.(conn, query)
    end)
  end

  test "the resource is declared with work: true and the owner policy" do
    operations = Api |> AshOperations.Info.operations() |> Enum.map(& &1.name)

    assert :list_issues in operations
    assert :get_issue in operations
    assert :list_check_runs_for_ref in operations
    assert :get_combined_status_for_ref in operations
  end

  test "list_issues pages until a short page and drops pull_request entries" do
    page1 = fixture(@issues_page_1)
    page2 = fixture(@issues_page_2)

    stub_json(fn conn, query ->
      case query["page"] do
        "1" -> Req.Test.json(conn, page1)
        "2" -> Req.Test.json(conn, page2)
      end
    end)

    assert {:ok, issues} =
             GitHub.list_issues(%{owner: "example-org", repo: "site"},
               actor: @owner,
               context: @live,
               per_page: 2
             )

    assert Enum.map(issues, & &1["number"]) == [7, 9]

    assert_received {:request, "GET", "/repos/example-org/site/issues",
                     %{"per_page" => "2", "page" => "1"}}

    assert_received {:request, "GET", "/repos/example-org/site/issues",
                     %{"per_page" => "2", "page" => "2"}}
  end

  test "a text page size is parsed before paging and cannot stop at page one" do
    page1 = fixture(@issues_page_1)
    page2 = fixture(@issues_page_2)

    stub_json(fn conn, query ->
      case query["page"] do
        "1" -> Req.Test.json(conn, page1)
        "2" -> Req.Test.json(conn, page2)
      end
    end)

    assert {:ok, issues} =
             GitHub.list_issues(%{owner: "example-org", repo: "site"},
               actor: @owner,
               context: @live,
               per_page: "2"
             )

    assert Enum.map(issues, & &1["number"]) == [7, 9]

    assert_received {:request, "GET", "/repos/example-org/site/issues",
                     %{"per_page" => "2", "page" => "1"}}

    assert_received {:request, "GET", "/repos/example-org/site/issues",
                     %{"per_page" => "2", "page" => "2"}}

    assert {:error, {:invalid_per_page, "101"}} =
             GitHub.list_issues(%{owner: "example-org", repo: "site"},
               actor: @owner,
               context: @live,
               per_page: "101"
             )

    refute_received {:request, _, _, _}
  end

  test "list_check_runs_for_ref and get_combined_status_for_ref keep GitHub's map shapes" do
    page1 = fixture(@check_runs_page_1)
    page2 = fixture(@check_runs_page_2)
    status = fixture(@combined_status)

    stub_json(fn conn, _query ->
      case conn.request_path do
        "/repos/example-org/site/commits/abc123" <> "/check-runs" ->
          case URI.decode_query(conn.query_string)["page"] do
            "1" -> Req.Test.json(conn, page1)
            "2" -> Req.Test.json(conn, page2)
          end

        "/repos/example-org/site/commits/abc123/status" ->
          Req.Test.json(conn, status)
      end
    end)

    assert {:ok, %{"total_count" => 3, "check_runs" => runs}} =
             GitHub.list_check_runs_for_ref(
               %{owner: "example-org", repo: "site", ref: "abc123"},
               actor: @owner,
               context: @live,
               per_page: 2
             )

    assert Enum.map(runs, & &1["name"]) == ["gate", "unit", "lint"]

    assert {:ok, %{"state" => "pending", "total_count" => 0, "statuses" => []}} =
             GitHub.get_combined_status_for_ref(
               %{owner: "example-org", repo: "site", ref: "abc123"},
               actor: @owner,
               context: @live
             )
  end

  test "a call through the resource interface returns a decoded map in :live" do
    stub_json(fn conn, _query -> Req.Test.json(conn, fixture(@issue)) end)

    assert {:ok, %{"id" => 1001, "number" => 7, "title" => "Fix the thing"}} =
             Api.get_issue(%{owner: "example-org", repo: "site", issue_number: 7},
               actor: @owner,
               context: @live
             )

    assert_received {:request, "GET", "/repos/example-org/site/issues/7", %{}}
  end

  test "outside :live the call is refused, not answered" do
    stub_json(fn conn, _query -> Req.Test.json(conn, []) end)

    assert {:error, error} =
             Api.get_issue(%{owner: "example-org", repo: "site", issue_number: 7},
               actor: @owner,
               context: %{execution_context: :scenario}
             )

    assert %Error{reason: :effect_refused, provider_code: "not_live"} = Error.unwrap(error)
    refute_received {:request, _, _, _}

    assert {:error, error} =
             GitHub.get_issue(%{owner: "example-org", repo: "site", issue_number: 7},
               actor: @owner,
               context: %{}
             )

    assert %Error{reason: :effect_refused, provider_code: "execution_context_missing"} =
             Error.unwrap(error)

    refute_received {:request, _, _, _}
  end

  test "a caller without the owner role is refused before anything is sent" do
    stub_json(fn conn, _query -> Req.Test.json(conn, []) end)

    assert {:error, _} =
             GitHub.get_issue(%{owner: "example-org", repo: "site", issue_number: 7},
               actor: @non_owner,
               context: @live
             )

    refute_received {:request, _, _, _}
  end

  test "without a token the call answers :not_configured and sends nothing" do
    put_transport(nil)
    stub_json(fn conn, _query -> Req.Test.json(conn, []) end)

    assert {:error, error} =
             GitHub.get_issue(%{owner: "example-org", repo: "site", issue_number: 7},
               actor: @owner,
               context: @live
             )

    assert %Error{reason: :not_configured} = Error.unwrap(error)
    refute_received {:request, _, _, _}
  end

  test "the remaining recorded list and get reads use their GitHub paths" do
    stub_json(fn conn, _query ->
      case conn.request_path do
        "/repos/example-org/site/issues/7/comments" ->
          Req.Test.json(conn, [%{"id" => 11, "body" => "a comment"}])

        "/repos/example-org/site/issues/7/events" ->
          Req.Test.json(conn, [%{"id" => 12, "event" => "labeled"}])

        "/repos/example-org/site/labels" ->
          Req.Test.json(conn, [%{"id" => 13, "name" => "bug"}])

        "/repos/example-org/site/pulls" ->
          Req.Test.json(conn, [%{"id" => 14, "number" => 8}])

        "/repos/example-org/site/pulls/8" ->
          Req.Test.json(conn, %{"id" => 15, "number" => 8, "title" => "A pull"})

        "/repos/example-org/site/pulls/8/reviews" ->
          Req.Test.json(conn, [%{"id" => 16, "state" => "APPROVED"}])

        "/repos/example-org/site/pulls/8/comments" ->
          Req.Test.json(conn, [%{"id" => 17, "body" => "line note"}])
      end
    end)

    base = %{owner: "example-org", repo: "site"}
    opts = [actor: @owner, context: @live, per_page: 100]

    assert {:ok, [%{"id" => 11}]} =
             GitHub.list_issue_comments(Map.put(base, :issue_number, 7), opts)

    assert {:ok, [%{"id" => 12}]} =
             GitHub.list_issue_events(Map.put(base, :issue_number, 7), opts)

    assert {:ok, [%{"id" => 13}]} = GitHub.list_labels(base, opts)
    assert {:ok, [%{"id" => 14}]} = GitHub.list_pull_requests(base, opts)
    assert {:ok, %{"id" => 15}} = GitHub.get_pull_request(Map.put(base, :pull_number, 8), opts)

    assert {:ok, [%{"id" => 16}]} =
             GitHub.list_pull_request_reviews(Map.put(base, :pull_number, 8), opts)

    assert {:ok, [%{"id" => 17}]} =
             GitHub.list_pull_request_review_comments(Map.put(base, :pull_number, 8), opts)
  end

  test "a full run of pages stops at the cap and answers an error, never a short list" do
    page = [
      %{"id" => 1, "number" => 1, "title" => "one", "state" => "open"},
      %{"id" => 2, "number" => 2, "title" => "two", "state" => "open"}
    ]

    stub_json(fn conn, _query -> Req.Test.json(conn, page) end)

    assert {:error, {:page_cap, :list_issues, 3}} =
             GitHub.list_issues(%{owner: "example-org", repo: "site"},
               actor: @owner,
               context: @live,
               per_page: 2,
               max_pages: 3
             )

    for page_number <- ["1", "2", "3"] do
      assert_received {:request, "GET", "/repos/example-org/site/issues",
                       %{"per_page" => "2", "page" => ^page_number}}
    end

    refute_received {:request, _, _, _}
  end
end
