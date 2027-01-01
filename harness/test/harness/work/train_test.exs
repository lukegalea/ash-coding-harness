defmodule Harness.Work.TrainTest do
  @moduledoc """
  The read-only `train OWNER/REPO` plan over recorded GitHub responses.

  The review condition is intentionally "not recorded here" until a trusted
  review source exists: no pull request is ready, and every other condition
  keeps its own reason.
  """

  use ExUnit.Case, async: false

  alias Harness.Drive.CLI
  alias Harness.Work.Adapter.GitHub.RulesApi
  alias Harness.Work.GitHubAccess

  @allowed "example/repo"
  @marker "github-token-MARKER-train-7c2e"

  setup do
    {:ok, _} = Application.ensure_all_started(:harness)

    old_work = Application.get_env(:harness, :github_work)
    old_adapters = Application.get_env(:harness, :work_adapters)
    old_transport = Application.get_env(:ash_operations_github, AshOperationsGithub.Transport)

    on_exit(fn ->
      restore(:harness, :github_work, old_work)
      restore(:harness, :work_adapters, old_adapters)
      restore(:ash_operations_github, AshOperationsGithub.Transport, old_transport)
    end)

    :ok
  end

  defp restore(app, key, nil), do: Application.delete_env(app, key)
  defp restore(app, key, value), do: Application.put_env(app, key, value)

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

  defp stub_github(fixtures) do
    Req.Test.stub(__MODULE__, fn conn ->
      query = URI.decode_query(conn.query_string)
      send(self(), {:request, conn.request_path, query})

      case route(fixtures, conn.request_path, query) do
        {:ok, body} ->
          Req.Test.json(conn, body)

        {:error, status} ->
          conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"message" => "failed"})
      end
    end)
  end

  defp route(fixtures, path, query) do
    cond do
      path == "/repos/example/repo" ->
        wrap(Map.get(fixtures, :repository, %{"default_branch" => "main"}))

      path == "/repos/example/repo/pulls" ->
        {:ok, Map.get(fixtures, :pull_requests, [])}

      match = Regex.run(~r/^\/repos\/example\/repo\/pulls\/(\d+)$/, path) ->
        [_, number] = match
        wrap(Map.get(fixtures.details, String.to_integer(number), {:error, 500}))

      match = Regex.run(~r/^\/repos\/example\/repo\/pulls\/(\d+)\/files$/, path) ->
        [_, number] = match
        wrap(Map.get(fixtures.files, String.to_integer(number), {:error, 500}))

      match = Regex.run(~r/^\/repos\/example\/repo\/branches\/(.+)$/, path) ->
        [_, branch] = match
        wrap(Map.get(fixtures.branches, URI.decode(branch), {:error, 500}))

      match = Regex.run(~r/^\/repos\/example\/repo\/rules\/branches\/(.+)$/, path) ->
        [_, branch] = match
        branch = URI.decode(branch)
        rules = Map.get(fixtures.rules, branch, [])

        cond do
          is_tuple(rules) and elem(rules, 0) == :error ->
            rules

          is_map(rules) ->
            page = query["page"] || "1"
            wrap(Map.get(rules, page, []))

          true ->
            wrap(rules)
        end

      match = Regex.run(~r/^\/repos\/example\/repo\/commits\/([^\/]+)\/check-runs$/, path) ->
        [_, sha] = match
        runs = Map.get(fixtures.check_runs, sha, [])

        case runs do
          {:error, status} -> {:error, status}
          list when is_list(list) -> {:ok, %{"total_count" => length(list), "check_runs" => list}}
        end

      match = Regex.run(~r/^\/repos\/example\/repo\/commits\/([^\/]+)\/status$/, path) ->
        [_, sha] = match
        statuses = Map.get(fixtures.statuses, sha, [])
        top = Map.get(Map.get(fixtures, :status_sha, %{}), sha, sha)

        case statuses do
          {:error, status} ->
            {:error, status}

          list when is_list(list) ->
            {:ok,
             %{
               "sha" => top,
               "state" => "success",
               "total_count" => length(list),
               "statuses" => list
             }}
        end

      true ->
        {:error, 404}
    end
  end

  defp wrap({:error, _status} = error), do: error
  defp wrap(body), do: {:ok, body}

  defp pr(number, sha, opts \\ []) do
    base = Keyword.get(opts, :base, "main")

    base_sha =
      Keyword.get(opts, :base_sha, if(base == "main", do: "base-main", else: "base-release"))

    %{
      "number" => number,
      "title" => "Pull request #{number}",
      "draft" => Keyword.get(opts, :draft, false),
      "changed_files" => Keyword.get(opts, :changed_files, 1),
      "mergeable" => Keyword.get(opts, :mergeable, true),
      "mergeable_state" => Keyword.get(opts, :mergeable_state, "clean"),
      "head" => %{"sha" => sha, "ref" => "branch-#{number}"},
      "base" => %{"ref" => base, "sha" => base_sha}
    }
  end

  defp main_branch(opts \\ []) do
    %{
      "name" => "main",
      "protected" => Keyword.get(opts, :protected, true),
      "commit" => %{"sha" => Keyword.get(opts, :base_sha, "base-main")},
      "protection" => %{
        "required_status_checks" => %{
          "contexts" => Keyword.get(opts, :contexts, ["ci"]),
          "checks" => Keyword.get(opts, :checks, [])
        }
      }
    }
  end

  defp unprotected_branch(name, base_sha) do
    %{"name" => name, "protected" => false, "commit" => %{"sha" => base_sha}}
  end

  defp main_rules do
    [
      %{
        "type" => "required_status_checks",
        "parameters" => %{
          "required_status_checks" => [%{"context" => "rules-check", "integration_id" => 99}]
        }
      }
    ]
  end

  defp status(context, state, extra \\ %{}),
    do: Map.merge(%{"context" => context, "state" => state}, extra)

  defp run(name, sha, status, conclusion, app_id \\ nil, extra \\ %{}) do
    base = %{
      "name" => name,
      "head_sha" => sha,
      "status" => status,
      "conclusion" => conclusion,
      "id" => System.unique_integer([:positive]),
      "started_at" => "2027-01-01T00:00:00Z"
    }

    base =
      if is_nil(app_id) do
        base
      else
        Map.put(base, "app", %{"id" => app_id})
      end

    Map.merge(base, extra)
  end

  defp one_fixture(detail, opts \\ []) do
    number = detail["number"]
    sha = get_in(detail, ["head", "sha"])

    %{
      pull_requests: [detail],
      details: %{number => detail},
      files: Keyword.get(opts, :files, %{number => [%{"filename" => "lib/a.ex"}]}),
      branches:
        Keyword.get(opts, :branches, %{"main" => unprotected_branch("main", "base-main")}),
      rules: Keyword.get(opts, :rules, %{}),
      check_runs:
        Keyword.get(opts, :check_runs, %{sha => [run("build", sha, "completed", "success")]}),
      statuses: Keyword.get(opts, :statuses, %{sha => []}),
      status_sha: Keyword.get(opts, :status_sha, %{})
    }
  end

  defp cli!(argv) do
    assert {0, json} = CLI.run(argv)
    refute String.contains?(json, @marker)
    Jason.decode!(json)
  end

  defp by_number(report), do: Map.new(report["pull_requests"], &{&1["number"], &1})

  test "all conditions met except the review: not recorded here, never ready" do
    configure!()
    detail = pr(1, "sha-1")
    stub_github(one_fixture(detail))

    report = cli!(["train", @allowed])
    pr = by_number(report)[1]

    assert report["default_branch"] == "main"
    assert pr["next_step"] == "needs a person"
    assert pr["reason"] =~ "not recorded here"
    assert pr["adversarial_review"]["status"] == "not_recorded_here"
    assert pr["adversarial_review"]["present"] == false
    assert pr["adversarial_review"]["passed"] == false
    assert pr["review_passed"] == false
    assert pr["checks"]["passed"] == []
    assert pr["checks"]["all_check_runs_passed"] == true
    assert pr["overlaps"] == []
    assert pr["overlaps_known"] == true
    assert pr["tested_against_current_base"] == true
    assert report["proposed_order"] == [1]
    assert Enum.count(report["pull_requests"], &(&1["next_step"] == "ready")) == 0
  end

  test "combined statuses use the top-level sha and required checks come from classic and rulesets" do
    configure!()
    detail = pr(1, "sha-1")

    fixture =
      one_fixture(detail,
        branches: %{
          "main" =>
            main_branch(
              contexts: ["ci"],
              checks: [%{"context" => "unit", "app_id" => 15_368}]
            )
        },
        rules: %{"main" => main_rules()},
        check_runs: %{
          "sha-1" => [
            run("unit", "sha-1", "completed", "success", 15_368),
            run("rules-check", "sha-1", "completed", "success", 99)
          ]
        },
        statuses: %{"sha-1" => [status("ci", "success")]}
      )

    stub_github(fixture)
    pr = by_number(cli!(["train", @allowed]))[1]

    assert pr["required_checks"] == ["ci", "rules-check", "unit"]
    assert pr["checks"]["passed"] == ["ci", "rules-check", "unit"]
    assert pr["checks"]["missing"] == []
    assert pr["next_step"] == "needs a person"
    assert pr["reason"] =~ "not recorded here"

    mismatch = pr(2, "sha-2")

    fixture2 =
      one_fixture(mismatch,
        branches: %{"main" => main_branch(contexts: ["ci"], checks: [])},
        check_runs: %{"sha-2" => []},
        statuses: %{"sha-2" => [status("ci", "success")]},
        status_sha: %{"sha-2" => "older-sha"}
      )

    stub_github(fixture2)
    pr2 = by_number(cli!(["train", @allowed]))[2]

    assert pr2["checks"]["missing"] == ["ci"]
    assert pr2["next_step"] == "wait for checks"
    assert pr2["reason"] =~ "required checks missing"
  end

  test "skipped and neutral never count as success; other skips are listed and do not block" do
    configure!()

    branch = main_branch(contexts: ["ci"], checks: [])

    skipped_detail = pr(1, "sha-1")

    skipped_runs = [
      run("ci", "sha-1", "completed", "skipped", nil, %{"check_suite" => %{"id" => 1}})
    ]

    stub_github(
      one_fixture(skipped_detail,
        branches: %{"main" => branch},
        check_runs: %{"sha-1" => skipped_runs}
      )
    )

    skipped = by_number(cli!(["train", @allowed]))[1]
    assert skipped["checks"]["skipped"] == ["ci"]
    assert skipped["checks"]["passed"] == []
    assert skipped["checks"]["missing"] == ["ci"]
    assert skipped["next_step"] == "wait for checks"

    neutral_detail = pr(2, "sha-2")

    neutral_runs = [
      run("ci", "sha-2", "completed", "neutral", nil, %{"check_suite" => %{"id" => 1}})
    ]

    stub_github(
      one_fixture(neutral_detail,
        branches: %{"main" => branch},
        check_runs: %{"sha-2" => neutral_runs}
      )
    )

    neutral = by_number(cli!(["train", @allowed]))[2]
    assert neutral["checks"]["skipped"] == ["ci"]
    assert neutral["checks"]["passed"] == []
    assert neutral["checks"]["missing"] == ["ci"]

    both_detail = pr(3, "sha-3")

    both_runs = [
      run("ci", "sha-3", "completed", "success", nil, %{"id" => 1, "check_suite" => %{"id" => 1}}),
      run("ci", "sha-3", "completed", "skipped", nil, %{"id" => 2, "check_suite" => %{"id" => 2}})
    ]

    stub_github(
      one_fixture(both_detail,
        branches: %{"main" => branch},
        check_runs: %{"sha-3" => both_runs}
      )
    )

    both = by_number(cli!(["train", @allowed]))[3]
    assert both["checks"]["passed"] == ["ci"]
    assert both["checks"]["skipped"] == ["ci"]
    assert both["next_step"] == "needs a person"

    other_detail = pr(4, "sha-4")

    other_runs = [
      run("build", "sha-4", "completed", "success", nil, %{
        "id" => 1,
        "check_suite" => %{"id" => 1}
      }),
      run("extra", "sha-4", "completed", "skipped", nil, %{
        "id" => 2,
        "check_suite" => %{"id" => 2}
      })
    ]

    stub_github(
      one_fixture(other_detail,
        check_runs: %{"sha-4" => other_runs}
      )
    )

    other = by_number(cli!(["train", @allowed]))[4]
    assert other["checks"]["skipped"] == ["extra"]
    assert other["checks"]["all_check_runs_passed"] == true
    assert other["next_step"] == "needs a person"
    assert other["reason"] =~ "not recorded here"
  end

  test "failed conclusions are failures and unknown conclusions are unknown" do
    configure!()

    branch = main_branch(contexts: ["ci"], checks: [])

    for {conclusion, index} <-
          Enum.with_index([
            "failure",
            "cancelled",
            "timed_out",
            "stale",
            "action_required",
            "startup_failure"
          ]) do
      sha = "sha-f-#{index}"
      detail = pr(1, sha)

      stub_github(
        one_fixture(detail,
          branches: %{"main" => branch},
          check_runs: %{sha => [run("ci", sha, "completed", conclusion)]}
        )
      )

      plan = by_number(cli!(["train", @allowed]))[1]
      assert plan["checks"]["failed"] == ["ci"], "conclusion #{conclusion}"
      assert plan["next_step"] == "needs fix", "conclusion #{conclusion}"
    end

    sha = "sha-unknown"
    detail = pr(1, sha)

    stub_github(
      one_fixture(detail,
        branches: %{"main" => branch},
        check_runs: %{sha => [run("ci", sha, "completed", "mystery")]}
      )
    )

    unknown = by_number(cli!(["train", @allowed]))[1]
    assert unknown["checks"]["unknown"] == ["ci"]
    assert unknown["next_step"] == "needs a person"
    assert unknown["reason"] =~ "unknown state"
  end

  test "two workflows with one job name are judged separately" do
    configure!()
    detail = pr(1, "sha-1")

    runs = [
      run("ci", "sha-1", "completed", "failure", nil, %{"id" => 1, "check_suite" => %{"id" => 10}}),
      run("ci", "sha-1", "completed", "success", nil, %{"id" => 2, "check_suite" => %{"id" => 20}})
    ]

    stub_github(
      one_fixture(detail,
        branches: %{"main" => main_branch(contexts: ["ci"], checks: [])},
        check_runs: %{"sha-1" => runs}
      )
    )

    pr = by_number(cli!(["train", @allowed]))[1]
    assert pr["checks"]["failed"] == ["ci"]
    assert pr["next_step"] == "needs fix"
  end

  test "runs and statuses without ids or timestamps become unknown instead of losing to an older success" do
    configure!()

    branch = main_branch(contexts: ["ci"], checks: [])
    detail = pr(1, "sha-1")

    runs = [
      run("ci", "sha-1", "completed", "success", nil, %{
        "id" => 1,
        "started_at" => "2027-01-01T00:00:00Z",
        "check_suite" => %{"id" => 1}
      }),
      run("ci", "sha-1", "completed", "failure", nil, %{
        "id" => nil,
        "started_at" => nil,
        "check_suite" => %{"id" => 1}
      })
    ]

    stub_github(
      one_fixture(detail,
        branches: %{"main" => branch},
        check_runs: %{"sha-1" => runs}
      )
    )

    pr = by_number(cli!(["train", @allowed]))[1]
    assert pr["checks"]["unknown"] == ["ci"]
    assert pr["next_step"] == "needs a person"
    assert pr["reason"] =~ "unknown state"

    detail2 = pr(2, "sha-2")

    statuses = [
      status("ci", "success", %{"id" => 1, "updated_at" => "2027-01-01T00:00:00Z"}),
      status("ci", "failure")
    ]

    stub_github(
      one_fixture(detail2,
        branches: %{"main" => branch},
        statuses: %{"sha-2" => statuses}
      )
    )

    pr2 = by_number(cli!(["train", @allowed]))[2]
    assert pr2["checks"]["unknown"] == ["ci"]
    assert pr2["next_step"] == "needs a person"
  end

  test "mergeable state, conflicts, draft and stacked base keep their own reasons" do
    configure!()

    details = %{
      1 => pr(1, "sha-1", mergeable_state: "blocked"),
      2 => pr(2, "sha-2", mergeable_state: "behind"),
      3 => pr(3, "sha-3", mergeable: nil, mergeable_state: "unknown"),
      4 => pr(4, "sha-4", mergeable: false, mergeable_state: "dirty"),
      5 => pr(5, "sha-5", draft: true),
      6 => pr(6, "sha-6", base: "release/1"),
      7 => pr(7, "sha-7"),
      8 => pr(8, "sha-8")
    }

    files =
      Map.new(1..8, fn n ->
        {n, [%{"filename" => if(n in [7, 8], do: "lib/shared.ex", else: "lib/#{n}.ex")}]}
      end)

    check_runs =
      Map.new(1..8, fn n -> {"sha-#{n}", [run("build", "sha-#{n}", "completed", "success")]} end)

    branches = %{
      "main" => unprotected_branch("main", "base-main"),
      "release/1" => unprotected_branch("release/1", "base-release")
    }

    stub_github(%{
      pull_requests: Map.values(details),
      details: details,
      files: files,
      branches: branches,
      rules: %{"main" => [], "release/1" => []},
      check_runs: check_runs,
      statuses: Map.new(1..8, fn n -> {"sha-#{n}", []} end)
    })

    report = cli!(["train", @allowed])
    by = by_number(report)

    assert by[1]["reason"] =~ "mergeable_state is \"blocked\""
    assert by[2]["reason"] =~ "mergeable_state is \"behind\""
    assert by[3]["conflicts"] == nil
    assert by[3]["reason"] =~ "mergeability is unknown"
    assert by[4]["next_step"] == "needs update"
    assert by[4]["conflicts"] == true
    assert by[5]["reason"] =~ "draft"
    assert by[6]["next_step"] == "wait for checks"
    assert by[6]["reason"] =~ "stacked on base release/1"
    assert by[7]["overlaps"] == [%{"number" => 8, "paths" => ["lib/shared.ex"]}]
    assert by[8]["overlaps"] == [%{"number" => 7, "paths" => ["lib/shared.ex"]}]
    assert by[7]["next_step"] == "needs a person"
    assert by[8]["next_step"] == "needs a person"
  end

  test "unreadable or malformed responses never become ready or crash" do
    configure!()

    details = %{
      1 => pr(1, "sha-1"),
      2 => pr(2, "sha-2"),
      3 => pr(3, "sha-3", base: "missing"),
      4 => pr(4, "sha-4", base: "rules-broken"),
      5 => pr(5, "sha-5"),
      6 => %{
        "number" => 6,
        "title" => %{},
        "draft" => false,
        "changed_files" => 1,
        "mergeable" => true,
        "mergeable_state" => "clean",
        "head" => "not-a-map",
        "base" => []
      }
    }

    files =
      Map.new(1..6, fn n -> {n, [%{"filename" => "lib/#{n}.ex"}]} end)
      |> Map.put(5, {:error, 500})

    check_runs = %{
      "sha-1" => [run("build", "sha-1", "completed", "success")],
      "sha-2" => {:error, 500},
      "sha-3" => [run("build", "sha-3", "completed", "success")],
      "sha-4" => [run("build", "sha-4", "completed", "success")],
      "sha-5" => [run("build", "sha-5", "completed", "success")],
      "sha-6" => []
    }

    branches = %{
      "main" => unprotected_branch("main", "base-main"),
      "rules-broken" => unprotected_branch("rules-broken", "base-broken")
    }

    stub_github(%{
      pull_requests: Map.values(details),
      details: Map.put(details, 1, {:error, 500}),
      files: files,
      branches: branches,
      rules: %{"main" => [], "rules-broken" => {:error, 500}},
      check_runs: check_runs,
      statuses: Map.new(1..6, fn n -> {"sha-#{n}", []} end)
    })

    report = cli!(["train", @allowed])
    by = by_number(report)

    assert by[1]["next_step"] == "needs a person"
    assert by[1]["reason"] =~ "could not read pull request"
    assert by[2]["next_step"] == "needs a person"
    assert by[2]["reason"] =~ "could not read checks"
    assert by[3]["next_step"] == "needs a person"
    assert by[3]["reason"] =~ "could not read branch missing"
    assert by[4]["next_step"] == "needs a person"
    assert by[4]["reason"] =~ "could not read required checks for branch rules-broken"
    refute by[4]["reason"] =~ "%{"
    refute by[4]["reason"] =~ "AshOperations"
    assert by[5]["next_step"] == "needs a person"
    assert by[5]["reason"] =~ "changed files list"
    assert by[6]["next_step"] == "needs a person"
    assert by[6]["reason"] =~ "unknown"
    assert Enum.count(report["pull_requests"], &(&1["next_step"] == "ready")) == 0
  end

  test "branch rules beyond the first page supply required checks" do
    configure!()

    detail = pr(1, "sha-1")
    flow = List.duplicate(%{"type" => "deletion", "parameters" => %{}}, 100)

    rules = %{
      "1" => flow,
      "2" => [
        %{
          "type" => "required_status_checks",
          "parameters" => %{
            "required_status_checks" => [%{"context" => "rules-check", "integration_id" => 99}]
          }
        }
      ]
    }

    stub_github(
      one_fixture(detail,
        branches: %{"main" => main_branch(contexts: [], checks: [])},
        rules: %{"main" => rules},
        check_runs: %{"sha-1" => [run("rules-check", "sha-1", "completed", "success", 99)]}
      )
    )

    report = cli!(["train", @allowed])
    pr = by_number(report)[1]

    assert report["branches"]["main"]["known"] == true
    assert pr["required_checks"] == ["rules-check"]
    assert pr["checks"]["passed"] == ["rules-check"]
  end

  test "oldest id, app match, head sha and running checks are enforced" do
    configure!()

    branch = %{
      "main" =>
        main_branch(
          contexts: ["ci"],
          checks: [%{"context" => "unit", "app_id" => 15_368}]
        )
    }

    details = %{
      1 => pr(1, "sha-1"),
      2 => pr(2, "sha-2"),
      3 => pr(3, "sha-3"),
      4 => pr(4, "sha-4"),
      5 => pr(5, "sha-5")
    }

    files = Map.new(1..5, fn n -> {n, [%{"filename" => "lib/#{n}.ex"}]} end)

    check_runs = %{
      "sha-1" => [
        run("ci", "sha-1", "completed", "failure", nil, %{
          "id" => 1,
          "check_suite" => %{"id" => 1}
        }),
        run("ci", "sha-1", "completed", "success", nil, %{
          "id" => 2,
          "check_suite" => %{"id" => 1}
        }),
        run("unit", "sha-1", "completed", "success", 15_368)
      ],
      "sha-2" => [
        run("ci", "sha-2", "completed", "success", nil, %{
          "id" => 1,
          "check_suite" => %{"id" => 1}
        }),
        run("unit", "sha-2", "completed", "success", 999)
      ],
      "sha-3" => [
        run("ci", "other-sha", "completed", "success", nil, %{
          "id" => 1,
          "check_suite" => %{"id" => 1}
        }),
        run("unit", "sha-3", "completed", "success", 15_368)
      ],
      "sha-4" => [
        run("ci", "sha-4", "in_progress", nil, %{"id" => 1, "check_suite" => %{"id" => 1}}),
        run("unit", "sha-4", "completed", "success", 15_368)
      ],
      "sha-5" => [
        run("build", "sha-5", "in_progress", nil, %{"id" => 1, "check_suite" => %{"id" => 1}})
      ]
    }

    stub_github(%{
      pull_requests: Map.values(details),
      details: details,
      files: files,
      branches: branch,
      rules: %{"main" => []},
      check_runs: check_runs,
      statuses: Map.new(1..5, fn n -> {"sha-#{n}", []} end)
    })

    by = by_number(cli!(["train", @allowed]))
    assert by[1]["checks"]["failed"] == []
    assert by[1]["checks"]["passed"] == ["ci", "unit"]
    assert by[2]["checks"]["missing"] == ["unit"]
    assert by[2]["next_step"] == "wait for checks"
    assert by[3]["checks"]["missing"] == ["ci"]
    assert by[3]["next_step"] == "wait for checks"
    assert by[4]["checks"]["running"] == ["ci"]
    assert by[4]["next_step"] == "wait for checks"
    assert by[5]["checks"]["running"] == ["build"]
    assert by[5]["next_step"] == "wait for checks"
  end

  test "rules page cap fails instead of returning a short list" do
    configure!()
    detail = pr(1, "sha-1")

    pages =
      Map.new(1..20, fn page ->
        {Integer.to_string(page),
         List.duplicate(%{"type" => "deletion", "parameters" => %{}}, 100)}
      end)

    stub_github(
      one_fixture(detail,
        branches: %{"main" => main_branch(contexts: ["ci"], checks: [])},
        rules: %{"main" => pages}
      )
    )

    report = cli!(["train", @allowed])
    pr = by_number(report)[1]
    assert pr["required_checks_known"] == false
    assert pr["reason"] =~ "page cap reached for list_branch_rules"
    assert Enum.any?(report["warnings"], &(&1 =~ "page cap reached for list_branch_rules"))
  end

  test "the branch rules operation refuses a non-owner actor" do
    configure!()

    result =
      RulesApi.list_branch_rules_page(
        %{owner: "example", repo: "repo", branch: "main", per_page: 10, page: 1},
        actor: %{id: "not-the-owner", type: :person, roles: []},
        context: %{execution_context: :live}
      )

    assert {:error, _} = result
    refute_received {:request, _, _}
  end

  test "malformed list entries, check runs, rules and files become unknown" do
    configure!()

    bad_detail = pr(4, "sha-4")

    details = %{
      1 => pr(1, "sha-1"),
      4 => bad_detail,
      5 => pr(5, "sha-5"),
      6 => pr(6, "sha-6", base: "rules-bad")
    }

    files = %{
      1 => [%{"filename" => "lib/1.ex"}],
      4 => [%{"filename" => "lib/4.ex"}, "junk"],
      5 => [%{"filename" => "lib/5.ex"}],
      6 => [%{"filename" => "lib/6.ex"}]
    }

    check_runs = %{
      "sha-1" => [
        %{
          "name" => nil,
          "head_sha" => "sha-1",
          "status" => "completed",
          "conclusion" => "failure",
          "id" => 1
        }
      ],
      "sha-4" => [run("build", "sha-4", "completed", "success")],
      "sha-5" => [
        run("ci", "sha-5", "completed", "success", nil, %{
          "id" => nil,
          "started_at" => "2027-01-01T00:00:00Z",
          "check_suite" => %{"id" => 1}
        }),
        run("ci", "sha-5", "completed", "failure", nil, %{
          "id" => nil,
          "started_at" => "2027-01-01T00:00:00Z",
          "check_suite" => %{"id" => 1}
        })
      ],
      "sha-6" => [run("build", "sha-6", "completed", "success")]
    }

    branches = %{
      "main" => %{
        "name" => "main",
        "protected" => false,
        "commit" => %{"sha" => "base-main"}
      },
      "rules-bad" => unprotected_branch("rules-bad", "base-rules")
    }

    stub_github(%{
      pull_requests: Map.values(details) ++ [%{"title" => "missing number"}],
      details: details,
      files: files,
      branches: branches,
      rules: %{
        "main" => [],
        "rules-bad" => [
          %{"type" => "required_status_checks", "parameters" => "not-a-map"}
        ]
      },
      check_runs: check_runs,
      statuses: %{},
      status_sha: %{}
    })

    report = cli!(["train", @allowed])
    by = by_number(report)

    assert Enum.any?(report["warnings"], &(&1 =~ "had no number"))

    assert Enum.any?(
             report["pull_requests"],
             &(&1["number"] == nil and &1["next_step"] == "needs a person")
           )

    assert by[1]["checks"]["unknown"] == ["(unnamed check run)"]
    assert by[1]["next_step"] == "needs a person"

    assert by[4]["next_step"] == "needs a person"
    assert by[4]["reason"] =~ "changed files list"

    assert by[5]["next_step"] == "needs a person"
    assert by[5]["checks"]["unknown"] == ["ci"]

    assert by[6]["next_step"] == "needs a person"
    assert by[6]["reason"] =~ "unreadable parameters"
  end

  test "a pending non-required commit status still waits" do
    configure!()
    detail = pr(1, "sha-1")

    stub_github(
      one_fixture(detail,
        check_runs: %{"sha-1" => [run("build", "sha-1", "completed", "success")]},
        statuses: %{"sha-1" => [status("extra", "pending")]}
      )
    )

    pr = by_number(cli!(["train", @allowed]))[1]
    assert pr["checks"]["passed"] == []
    assert pr["checks"]["running"] == ["extra"]
    assert pr["next_step"] == "wait for checks"
    assert pr["reason"] =~ "checks still running"
  end

  test "wrapped live read errors unwrap to rate limited and forbidden" do
    assert GitHubAccess.error_reason(%{
             errors: [%AshOperations.Error{reason: :rate_limited}]
           }) == "GitHub rate limited"

    assert GitHubAccess.error_reason(%{
             errors: [%AshOperations.Error{reason: :forbidden}]
           }) == "GitHub forbidden"

    assert GitHubAccess.error_reason(%{
             errors: [%AshOperations.Error{reason: :server_error}]
           }) == "GitHub read failed: server_error"
  end

  test "malformed check runs, statuses, rules and classic protection are unknown" do
    configure!()

    details = %{
      1 => pr(1, "sha-1"),
      2 => pr(2, "sha-2"),
      3 => pr(3, "sha-3", base: "rules-bad"),
      4 => pr(4, "sha-4", base: "classic-bad"),
      5 => pr(5, "sha-5")
    }

    files = Map.new(1..5, fn n -> {n, [%{"filename" => "lib/#{n}.ex"}]} end)

    check_runs = %{
      "sha-1" => ["junk", %{"name" => "build"}],
      "sha-2" => [run("build", "sha-2", "completed", "success")],
      "sha-3" => [run("build", "sha-3", "completed", "success")],
      "sha-4" => [run("build", "sha-4", "completed", "success")],
      "sha-5" => [
        run("build", "sha-5", "completed", "success", nil, %{
          "id" => 77,
          "check_suite" => %{"id" => 1}
        }),
        run("build", "sha-5", "completed", "success", nil, %{
          "id" => 77,
          "check_suite" => %{"id" => 1}
        })
      ]
    }

    branches = %{
      "main" => unprotected_branch("main", "base-main"),
      "rules-bad" => unprotected_branch("rules-bad", "base-rules"),
      "classic-bad" => %{
        "name" => "classic-bad",
        "protected" => false,
        "commit" => %{"sha" => "base-classic"},
        "protection" => %{"required_status_checks" => "junk"}
      }
    }

    stub_github(%{
      pull_requests: Map.values(details),
      details: details,
      files: files,
      branches: branches,
      rules: %{"main" => [], "rules-bad" => ["not-an-object"], "classic-bad" => []},
      check_runs: check_runs,
      statuses: %{
        "sha-1" => [],
        "sha-2" => [%{"context" => nil, "state" => "failure"}],
        "sha-3" => [],
        "sha-4" => [],
        "sha-5" => []
      }
    })

    by = by_number(cli!(["train", @allowed]))

    assert "(malformed check run)" in by[1]["checks"]["unknown"]
    assert "(check run without head sha)" in by[1]["checks"]["unknown"]
    assert by[1]["next_step"] == "needs a person"

    assert by[2]["checks"]["unknown"] == ["(unnamed commit status)"]
    assert by[2]["next_step"] == "needs a person"

    assert by[3]["reason"] =~ "a rule entry was not an object"
    assert by[3]["next_step"] == "needs a person"

    assert by[4]["reason"] =~ "classic required_status_checks was unreadable"
    assert by[4]["next_step"] == "needs a person"

    assert by[5]["checks"]["unknown"] == []
    assert by[5]["checks"]["all_check_runs_passed"] == true
    assert by[5]["next_step"] == "needs a person"
    assert by[5]["reason"] =~ "not recorded here"
  end

  test "two different results under one check run id are unknown" do
    configure!()
    detail = pr(1, "sha-1")

    runs = [
      run("build", "sha-1", "completed", "success", nil, %{
        "id" => 5,
        "check_suite" => %{"id" => 1}
      }),
      run("build", "sha-1", "completed", "failure", nil, %{
        "id" => 5,
        "check_suite" => %{"id" => 1}
      })
    ]

    stub_github(
      one_fixture(detail,
        check_runs: %{"sha-1" => runs}
      )
    )

    pr = by_number(cli!(["train", @allowed]))[1]
    assert pr["checks"]["unknown"] == ["build"]
    assert pr["next_step"] == "needs a person"
    assert pr["reason"] =~ "unknown state"
  end

  test "a protected base with no named checks and unconfigured access are refused" do
    configure!()
    detail = pr(1, "sha-1")

    stub_github(
      one_fixture(detail,
        branches: %{
          "main" => %{
            "name" => "main",
            "protected" => true,
            "commit" => %{"sha" => "base-main"},
            "protection" => %{}
          }
        }
      )
    )

    report = cli!(["train", @allowed])
    pr = by_number(report)[1]
    assert pr["required_checks_known"] == false
    assert pr["reason"] =~ "protected but neither branch protection nor rulesets"

    assert Enum.any?(
             report["warnings"],
             &(&1 =~ "protected but neither branch protection nor rulesets")
           )

    assert Enum.count(report["pull_requests"], &(&1["next_step"] == "ready")) == 0

    Application.delete_env(:harness, :github_work)
    Application.delete_env(:ash_operations_github, AshOperationsGithub.Transport)
    assert {1, json} = CLI.run(["train", @allowed])
    assert Jason.decode!(json)["error"] == "not configured"

    configure!(repos: [])
    assert {1, json} = CLI.run(["train", @allowed])
    assert Jason.decode!(json)["error"] =~ "not allowed"
  end
end
