defmodule Harness.Work.GitHubImportTest do
  @moduledoc """
  The `work import github OWNER/REPO` command: preview by default, apply,
  allow-list, token handling, page failure, idempotence and egress-free
  read-only landing. Recorded responses only.
  """

  use ExUnit.Case, async: false

  alias Harness.Drive.CLI
  alias Harness.Repo
  alias Harness.Work

  @marker "github-token-MARKER-6f1c9e"
  @allowed "example/repo"

  setup do
    {:ok, _} = Application.ensure_all_started(:harness)
    clean()

    old_work = Application.get_env(:harness, :github_work)
    old_adapters = Application.get_env(:harness, :work_adapters)
    old_transport = Application.get_env(:ash_operations_github, AshOperationsGithub.Transport)

    on_exit(fn ->
      restore(:harness, :github_work, old_work)
      restore(:harness, :work_adapters, old_adapters)
      restore(:ash_operations_github, AshOperationsGithub.Transport, old_transport)
      clean()
    end)

    :ok
  end

  defp restore(app, key, nil), do: Application.delete_env(app, key)
  defp restore(app, key, value), do: Application.put_env(app, key, value)

  defp clean do
    for table <- ~w(work_assertions work_outbound work_refs work_items) do
      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM #{table}", [])
    end
  end

  defp configure!(opts \\ []) do
    Application.put_env(:harness, :github_work, %{
      repos: Keyword.get(opts, :repos, [@allowed]),
      token: Keyword.get(opts, :token, @marker),
      overrides: Keyword.get(opts, :overrides, %{})
    })

    Application.put_env(:ash_operations_github, AshOperationsGithub.Transport,
      api: "https://api.github.test",
      token: Keyword.get(opts, :token, @marker),
      req_options: [plug: {Req.Test, __MODULE__}, retry: false],
      max_attempts: 1,
      sleep: fn _ -> :ok end
    )
  end

  defp issue(number, opts) do
    %{
      "id" => 1000 + number,
      "number" => number,
      "title" => "Issue #{number}",
      "body" => "Body #{number}",
      "state" => "open",
      "state_reason" => nil,
      "labels" => [],
      "user" => %{"login" => "alice", "type" => "User"},
      "html_url" => "https://github.com/#{@allowed}/issues/#{number}",
      "repository_url" => "https://api.github.com/repos/#{@allowed}",
      "created_at" => "2026-01-01T00:00:00Z",
      "updated_at" => "2026-01-02T00:00:00Z"
    }
    |> Map.merge(Map.new(opts, fn {key, value} -> {to_string(key), value} end))
  end

  defp stub_pages(pages) do
    Req.Test.stub(__MODULE__, fn conn ->
      query = URI.decode_query(conn.query_string)
      send(self(), {:request, conn.request_path, query})
      page = query["page"] || "1"

      case Map.get(pages, page) do
        {:error, status} ->
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"message" => "page failed"})

        body when is_list(body) ->
          state = query["state"] || "open"
          body = if state == "all", do: body, else: Enum.filter(body, &(&1["state"] == state))
          Req.Test.json(conn, body)
      end
    end)
  end

  defp count(table) do
    %{rows: [[n]]} = Ecto.Adapters.SQL.query!(Repo, "SELECT count(*) FROM #{table}", [])
    n
  end

  defp cli!(argv) do
    assert {0, json} = CLI.run(argv)
    refute String.contains?(json, @marker)
    Jason.decode!(json)
  end

  test "preview reads, classifies and writes nothing" do
    configure!()

    stub_pages(%{
      "1" => [
        issue(1, title: "One"),
        issue(2, title: "Two"),
        Map.put(issue(3, title: "A pull request"), "pull_request", %{"url" => "x"})
      ]
    })

    result = cli!(["work", "import", "github", @allowed])

    assert result["mode"] == "preview"
    assert result["repository"] == @allowed
    assert result["opened"] == 2
    assert result["changed"] == 0
    assert result["left_alone"] == 0
    assert result["ignored"] == 1
    assert result["ignored_reasons"] == [%{"reason" => "pull_request", "count" => 1}]

    assert count("work_items") == 0
    assert count("work_refs") == 0
    assert count("work_assertions") == 0
    assert_received {:request, "/repos/example/repo/issues", %{"page" => "1", "state" => "all"}}
  end

  test "apply lands, a second preview leaves them alone, and a second apply changes nothing" do
    configure!()
    pages = %{"1" => [issue(1, title: "One"), issue(2, title: "Two")]}
    stub_pages(pages)

    result = cli!(["work", "import", "github", @allowed, "--apply"])
    assert result["mode"] == "apply"
    assert result["opened"] == 2
    assert count("work_items") == 2
    first_assertions = count("work_assertions")

    preview = cli!(["work", "import", "github", @allowed])
    assert preview["opened"] == 0
    assert preview["changed"] == 0
    assert preview["left_alone"] == 2
    assert count("work_items") == 2
    assert count("work_assertions") == first_assertions

    applied_again = cli!(["work", "import", "github", @allowed, "--apply"])
    assert applied_again["opened"] == 0
    assert applied_again["changed"] == 0
    assert applied_again["left_alone"] == 2
    assert count("work_assertions") == first_assertions

    stub_pages(%{"1" => [issue(1, title: "One edited"), issue(2, title: "Two")]})

    changed = cli!(["work", "import", "github", @allowed])
    assert changed["changed"] == 1
    assert changed["left_alone"] == 1
  end

  test "a trailing newline in a body settles after one landing" do
    configure!()
    stub_pages(%{"1" => [issue(1, title: "Trailing newline", body: "Line one\n")]})

    applied = cli!(["work", "import", "github", @allowed, "--apply"])
    assert applied["opened"] == 1
    assert [%{title: "Trailing newline", description: "Line one"}] = Work.backlog_next()
    first_assertions = count("work_assertions")

    preview = cli!(["work", "import", "github", @allowed])
    assert preview["opened"] == 0
    assert preview["changed"] == 0
    assert preview["left_alone"] == 1

    applied_again = cli!(["work", "import", "github", @allowed, "--apply"])
    assert applied_again["opened"] == 0
    assert applied_again["changed"] == 0
    assert applied_again["left_alone"] == 1
    assert count("work_assertions") == first_assertions
  end

  test "closed issues are read with state=all; closing one is a change and leaves the open backlog" do
    configure!()
    stub_pages(%{"1" => [issue(1, title: "Stays open"), issue(2, title: "Will close")]})
    assert cli!(["work", "import", "github", @allowed, "--apply"])["opened"] == 2

    stub_pages(%{
      "1" => [
        issue(1, title: "Stays open"),
        issue(2,
          title: "Will close",
          state: "closed",
          state_reason: "completed",
          updated_at: "2026-01-03T00:00:00Z"
        )
      ]
    })

    preview = cli!(["work", "import", "github", @allowed])
    assert preview["opened"] == 0
    assert preview["changed"] == 1
    assert preview["left_alone"] == 1
    assert_received {:request, "/repos/example/repo/issues", %{"state" => "all"}}

    applied = cli!(["work", "import", "github", @allowed, "--apply"])
    assert applied["changed"] == 1
    assert applied["left_alone"] == 1
    assert [%{title: "Stays open", state: :open}] = Work.backlog_next()
    assert [%{title: "Will close", state: :done}] = Work.backlog_next(states: [:done])
  end

  test "a claimed item is left alone by preview and apply twice" do
    configure!()
    stub_pages(%{"1" => [issue(1, title: "Claimed")]})
    assert cli!(["work", "import", "github", @allowed, "--apply"])["opened"] == 1

    [item] = Work.backlog_next()
    assert {:ok, %{state: :active}} = Work.claim(item.id, nil)
    after_claim = count("work_assertions")

    preview = cli!(["work", "import", "github", @allowed])
    assert preview["changed"] == 0
    assert preview["left_alone"] == 1

    first_apply = cli!(["work", "import", "github", @allowed, "--apply"])
    assert first_apply["changed"] == 0
    assert first_apply["left_alone"] == 1

    second_apply = cli!(["work", "import", "github", @allowed, "--apply"])
    assert second_apply["changed"] == 0
    assert second_apply["left_alone"] == 1
    assert count("work_assertions") == after_claim
    assert [%{title: "Claimed", state: :active}] = Work.backlog_next(states: [:active])
  end

  test "a landing failure says how many issues already landed" do
    configure!()
    bad = Map.put(issue(2, title: "Broken"), "title", nil)
    stub_pages(%{"1" => [issue(1, title: "Good"), bad]})

    assert {1, json} = CLI.run(["work", "import", "github", @allowed, "--apply"])
    assert Jason.decode!(json)["error"] =~ "after 1 issues landed"
    assert count("work_items") == 1
    assert count("work_refs") == 1
  end

  test "only allow-listed repositories may be read; an empty list allows none" do
    configure!()
    assert {1, json} = CLI.run(["work", "import", "github", "other/repo"])
    assert Jason.decode!(json)["error"] =~ "not allowed"
    refute_received {:request, _, _}

    configure!(repos: [])
    assert {1, json} = CLI.run(["work", "import", "github", @allowed])
    assert Jason.decode!(json)["error"] =~ "not allowed"
    refute_received {:request, _, _}
  end

  test "an unset token says not configured and exits non-zero without a read" do
    configure!(token: nil)
    Application.delete_env(:ash_operations_github, AshOperationsGithub.Transport)

    assert {1, json} = CLI.run(["work", "import", "github", @allowed])
    assert Jason.decode!(json)["error"] == "not configured"
    refute_received {:request, _, _}
  end

  test "a page failure lands nothing and the token marker never appears in the error" do
    configure!()
    page_one = for n <- 1..100, do: issue(n, title: "Page one #{n}")
    stub_pages(%{"1" => page_one, "2" => {:error, 500}})

    assert {1, json} = CLI.run(["work", "import", "github", @allowed, "--apply"])
    refute String.contains?(json, @marker)
    assert Jason.decode!(json)["error"] =~ "GitHub read failed"
    assert count("work_items") == 0
    assert count("work_refs") == 0
    assert count("work_assertions") == 0
    assert_received {:request, "/repos/example/repo/issues", %{"page" => "1"}}
    assert_received {:request, "/repos/example/repo/issues", %{"page" => "2"}}
  end

  test "two pages land completely when both pages succeed" do
    configure!()
    page_one = for n <- 1..100, do: issue(n, title: "Page one #{n}")
    page_two = [issue(101, title: "Page two")]
    stub_pages(%{"1" => page_one, "2" => page_two})

    result = cli!(["work", "import", "github", @allowed, "--apply"])
    assert result["opened"] == 101
    assert count("work_items") == 101
    assert_received {:request, "/repos/example/repo/issues", %{"page" => "1", "state" => "all"}}
    assert_received {:request, "/repos/example/repo/issues", %{"page" => "2", "state" => "all"}}
  end

  test "the GitHub work label override comes from config and applies to open issues only" do
    configure!(overrides: %{"blocked" => :blocked})

    stub_pages(%{
      "1" => [
        issue(1, title: "Open blocked", labels: [%{"name" => "blocked"}]),
        issue(2,
          title: "Closed blocked",
          state: "closed",
          state_reason: "completed",
          labels: [%{"name" => "blocked"}]
        )
      ]
    })

    result = cli!(["work", "import", "github", @allowed, "--apply"])
    assert result["opened"] == 2

    assert [%{title: "Closed blocked", state: :done}, %{title: "Open blocked", state: :blocked}] =
             Work.backlog_next(states: [:blocked, :done]) |> Enum.sort_by(& &1.title)
  end
end
