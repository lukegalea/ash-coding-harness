defmodule Harness.Work.PlaneImportTest do
  @moduledoc """
  `work import plane`: preview by default, apply stays idempotent with an
  untrimmed description, a failed page lands nothing and leaks no token, and
  archived, draft and deleted issues are ignored.
  """

  use ExUnit.Case, async: false

  alias Harness.Drive.CLI
  alias Harness.Repo
  alias Harness.Work.Item

  @token "plane-token-MARKER-4d1e"
  @p_path "/api/v1/workspaces/ws1/projects/"
  @s_path "/api/v1/workspaces/ws1/projects/proj-1/states/"
  @i_path "/api/v1/workspaces/ws1/projects/proj-1/issues/"

  setup do
    {:ok, _} = Application.ensure_all_started(:harness)
    clean()

    env_names = [
      "HARNESS_PLANE_URL",
      "HARNESS_PLANE_WORKSPACES",
      "HARNESS_PLANE_TOKEN",
      "PLANE_API_TOKEN"
    ]

    old_env = for name <- env_names, do: {name, System.get_env(name)}
    old_req = Application.get_env(:req, :default_options)

    on_exit(fn ->
      for {name, old} <- old_env do
        if old, do: System.put_env(name, old), else: System.delete_env(name)
      end

      if old_req,
        do: Application.put_env(:req, :default_options, old_req),
        else: Application.delete_env(:req, :default_options)

      clean()
    end)

    :ok
  end

  defp clean do
    for table <- ~w(work_assertions work_outbound work_refs work_items) do
      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM #{table}", [])
    end
  end

  defp configure!(opts \\ []) do
    System.put_env("HARNESS_PLANE_URL", Keyword.get(opts, :url, "https://plane.test"))
    System.put_env("HARNESS_PLANE_WORKSPACES", Keyword.get(opts, :workspaces, "ws1"))
    System.put_env("HARNESS_PLANE_TOKEN", Keyword.get(opts, :token, @token))
    System.delete_env("PLANE_API_TOKEN")

    Req.default_options(plug: {Req.Test, __MODULE__}, retry: false)
    :ok
  end

  defp stub_plane(pages) do
    Req.Test.stub(__MODULE__, fn conn ->
      path = conn.request_path
      query = URI.decode_query(conn.query_string)
      send(self(), {:plane_request, path, query})
      cursor = query["cursor"] || "1"

      case Map.get(pages, {path, cursor}) || Map.get(pages, path) do
        {:error, status, body} ->
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)

        body when is_map(body) ->
          Req.Test.json(conn, body)

        _ ->
          conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "not found"})
      end
    end)
  end

  defp project do
    %{"id" => "proj-1", "identifier" => "PLN", "name" => "Project One"}
  end

  defp state do
    %{"id" => "state-1", "group" => "started", "name" => "In Progress"}
  end

  defp issue(id, sequence_id, opts \\ []) do
    %{
      "id" => id,
      "sequence_id" => sequence_id,
      "name" => Keyword.get(opts, :name, "Issue #{sequence_id}"),
      "description_html" => Keyword.get(opts, :description, "Body #{sequence_id}"),
      "state" => "state-1",
      "updated_at" => "2027-01-01T00:00:00Z",
      "archived_at" => Keyword.get(opts, :archived_at),
      "deleted_at" => Keyword.get(opts, :deleted_at),
      "is_draft" => Keyword.get(opts, :draft, false)
    }
  end

  defp pages(issues, opts \\ []) do
    i_path = Keyword.get(opts, :issues_path, @i_path)

    base = %{
      @p_path => %{"results" => [project()]},
      @s_path => %{"results" => [state()]}
    }

    if Keyword.get(opts, :next_page, false) do
      Map.put(base, {i_path, "1"}, %{
        "results" => issues,
        "next_page_results" => true,
        "next_cursor" => "c2"
      })
    else
      Map.put(base, {i_path, "1"}, %{
        "results" => issues,
        "next_page_results" => false,
        "next_cursor" => nil
      })
    end
  end

  defp count(table) do
    %{rows: [[n]]} = Ecto.Adapters.SQL.query!(Repo, "SELECT count(*) FROM #{table}", [])
    n
  end

  defp cli!(argv) do
    assert {0, json} = CLI.run(argv)
    refute String.contains?(json, @token)
    Jason.decode!(json)
  end

  test "preview writes nothing, and apply is idempotent with a trailing newline" do
    configure!()
    stub_plane(pages([issue("issue-1", 1, description: "Line one\n")]))

    preview = cli!(["work", "import", "plane"])
    assert preview["mode"] == "preview"
    assert preview["opened"] == 1
    assert preview["changed"] == 0
    assert preview["left_alone"] == 0
    assert count("work_items") == 0
    assert count("work_refs") == 0
    assert count("work_assertions") == 0

    applied = cli!(["work", "import", "plane", "--apply"])
    assert applied["mode"] == "apply"
    assert applied["opened"] == 1
    assert count("work_items") == 1
    assert [%{description: "Line one"}] = Ash.read!(Item, authorize?: false)
    assertions = count("work_assertions")

    again = cli!(["work", "import", "plane"])
    assert again["opened"] == 0
    assert again["changed"] == 0
    assert again["left_alone"] == 1

    applied_again = cli!(["work", "import", "plane", "--apply"])
    assert applied_again["opened"] == 0
    assert applied_again["changed"] == 0
    assert applied_again["left_alone"] == 1
    assert count("work_assertions") == assertions
  end

  test "a failed page lands nothing and never puts the token in the error" do
    configure!()

    pages =
      pages([issue("issue-1", 1)], next_page: true)
      |> Map.put({@i_path, "c2"}, {:error, 500, %{"message" => "failed with #{@token}"}})

    stub_plane(pages)

    assert {1, json} = CLI.run(["work", "import", "plane", "--apply"])
    refute String.contains?(json, @token)
    assert Jason.decode!(json)["error"] =~ "Plane issues read failed"
    assert count("work_items") == 0
    assert count("work_refs") == 0
    assert count("work_assertions") == 0
  end

  test "a next page without a cursor fails the read and lands nothing" do
    configure!()

    page =
      %{"results" => [issue("issue-1", 1)], "next_page_results" => true, "next_cursor" => nil}

    stub_plane(pages([issue("issue-1", 1)]) |> Map.put({@i_path, "1"}, page))

    assert {1, json} = CLI.run(["work", "import", "plane", "--apply"])
    refute String.contains?(json, @token)
    assert Jason.decode!(json)["error"] =~ "next page without a cursor"
    assert count("work_items") == 0
    assert count("work_refs") == 0
    assert count("work_assertions") == 0
  end

  test "archived, draft and deleted issues are ignored" do
    configure!()

    stub_plane(
      pages([
        issue("issue-1", 1),
        issue("issue-2", 2, archived_at: "2027-01-01T00:00:00Z"),
        issue("issue-3", 3, draft: true),
        issue("issue-4", 4, deleted_at: "2027-01-01T00:00:00Z")
      ])
    )

    result = cli!(["work", "import", "plane", "--apply"])
    assert result["opened"] == 1
    assert result["ignored"] == 3

    assert result["ignored_reasons"] == [
             %{"reason" => "archived", "count" => 1},
             %{"reason" => "deleted", "count" => 1},
             %{"reason" => "draft", "count" => 1}
           ]

    assert count("work_items") == 1
  end

  test "requires HARNESS_PLANE_URL and a token" do
    configure!()

    System.delete_env("HARNESS_PLANE_URL")
    assert {1, json} = CLI.run(["work", "import", "plane"])
    assert Jason.decode!(json)["error"] == "not configured: no HARNESS_PLANE_URL"
    refute String.contains?(json, @token)

    System.put_env("HARNESS_PLANE_URL", "https://plane.test")
    System.delete_env("HARNESS_PLANE_TOKEN")
    System.delete_env("PLANE_API_TOKEN")
    assert {1, json} = CLI.run(["work", "import", "plane"])

    assert Jason.decode!(json)["error"] ==
             "not configured: no HARNESS_PLANE_TOKEN or PLANE_API_TOKEN"

    refute_received {:plane_request, _, _}
  end
end
