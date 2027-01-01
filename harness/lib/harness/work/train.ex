defmodule Harness.Work.Train do
  @moduledoc """
  Read-only merge-train plan for a repository's open pull requests.

  It uses the same allow-list and read-only token as `Harness.Work.Import` and only calls
  GitHub's read operations. For each open pull request it reads the pull request, the
  current default branch and its required checks (classic branch protection plus rulesets),
  the head-sha check runs and combined commit statuses, the changed files, and the current
  base sha.

  A pull request is `ready` only when every condition holds for its exact head sha:
  every required check has a real success and no failure; no other check failed; at least
  one check run exists for the head sha; the pull request is not a draft and does not
  conflict with its base; `mergeable_state` is `clean`; changed files are complete and
  overlap only an earlier ready pull request (which it then waits for); the base is the
  repository's default branch; and an independent adversarial review is recorded for this
  head sha. Until a trusted review source exists, the plan shows the review as
  "not recorded here" and never reports `ready`.

  A failed check run in a new check suite is still judged: a later success in another suite
  does not erase a failed suite for the same head sha.

  Missing, unknown, or unreadable information never becomes `ready`.
  """

  alias Harness.Work.GitHubAccess
  alias Harness.Work.Adapter.GitHub

  @ready "ready"
  @wait "wait for checks"
  @update "needs update"
  @fix "needs fix"
  @person "needs a person"

  @ranks %{@ready => 0, @wait => 1, @update => 2, @fix => 3, @person => 4}

  @doc """
  Builds the read-only train plan for `OWNER/REPO`.

  Returns `{:ok, report}` with `:repository`, `:default_branch`, `:branches`,
  `:pull_requests`, `:proposed_order` and `:warnings`, or `{:error, reason}`.
  """
  @spec plan(String.t()) :: {:ok, map()} | {:error, String.t()}
  def plan(repo) when is_binary(repo) do
    with {:ok, owner, name} <- GitHubAccess.prepare(repo) do
      opts = GitHubAccess.read_opts(per_page: 100, max_pages: GitHub.max_pages())

      case GitHub.list_pull_requests(%{owner: owner, repo: name, state: "open"}, opts) do
        {:ok, entries} when is_list(entries) ->
          {:ok, build_report(repo, owner, name, entries, opts)}

        {:ok, _other} ->
          {:error, "GitHub read failed: bad pull request list"}

        {:error, reason} ->
          {:error, GitHubAccess.error_reason(reason)}
      end
    end
  end

  defp build_report(repo, owner, name, entries, opts) do
    repo_info = repository_info(owner, name, opts)

    {details, list_warnings} =
      entries
      |> Enum.reduce({[], []}, fn entry, {details, warnings} ->
        if is_map(entry) and is_integer(entry["number"]) do
          {[load_detail(entry, owner, name, opts) | details], warnings}
        else
          {[detail_error(entry, "pull request list entry had no number") | details],
           ["a pull request list entry had no number" | warnings]}
        end
      end)

    details = Enum.reverse(details)

    branches =
      details
      |> Enum.map(& &1.base_ref)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Map.new(fn branch -> {branch, branch_requirements(owner, name, branch, opts)} end)

    files =
      Map.new(details, fn detail ->
        changed_files = first_int(detail.pr["changed_files"], detail.entry["changed_files"])
        {detail.number, load_files(detail.number, owner, name, opts, changed_files)}
      end)

    checks =
      Map.new(details, fn detail -> {detail.number, load_checks(detail, owner, name, opts)} end)

    all_files_known? = Enum.all?(files, fn {_number, file} -> file.known end)
    unknown_file_prs = for {number, file} <- files, not file.known, do: number

    known_paths =
      for {number, file} <- files, file.known, into: %{} do
        {number, MapSet.new(file.paths)}
      end

    prs =
      details
      |> Enum.map(
        &build_pr(
          &1,
          repo_info,
          branches,
          files,
          checks,
          known_paths,
          all_files_known?,
          unknown_file_prs
        )
      )
      |> Enum.sort_by(& &1.number)
      |> apply_overlap_order()

    warnings =
      [
        repo_info.warning,
        branch_warnings(branches),
        file_warnings(files),
        check_warnings(details, checks),
        list_warnings
      ]
      |> List.flatten()
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    report_branches =
      Map.new(branches, fn {branch, info} ->
        {branch,
         %{
           protected: info.protected,
           base_sha: info.base_sha,
           required_checks: info.required,
           known: info.known,
           warning: info.warning
         }}
      end)

    %{
      repository: repo,
      default_branch: repo_info.default_branch,
      branches: report_branches,
      pull_requests: Enum.map(prs, &Map.delete(&1, :review_state)),
      proposed_order: proposed_order(prs),
      warnings: warnings
    }
    |> put_rate_limit()
  end

  defp repository_info(owner, name, opts) do
    case GitHub.get_repository(%{owner: owner, repo: name}, opts) do
      {:ok, %{} = repo} ->
        default = repo["default_branch"]

        if is_binary(default) and default != "" do
          %{default_branch: default, known: true, warning: nil}
        else
          %{
            default_branch: nil,
            known: false,
            warning: "could not read the repository's default branch"
          }
        end

      {:ok, _other} ->
        %{
          default_branch: nil,
          known: false,
          warning: "could not read the repository's default branch"
        }

      {:error, reason} ->
        %{
          default_branch: nil,
          known: false,
          warning:
            "could not read the repository's default branch: #{GitHubAccess.error_reason(reason)}"
        }
    end
  end

  defp load_detail(entry, owner, name, opts) do
    entry = if is_map(entry), do: entry, else: %{}
    number = entry["number"]

    case GitHub.get_pull_request(%{owner: owner, repo: name, pull_number: number}, opts) do
      {:ok, pr} when is_map(pr) ->
        %{
          number: number,
          pr: pr,
          entry: entry,
          error: nil,
          title: first_text(pr["title"], entry["title"]),
          head_sha: first_sha(pr, entry),
          base_ref: first_base_ref(pr, entry),
          base_sha: first_base_sha(pr, entry),
          draft: pr["draft"] == true or entry["draft"] == true
        }

      {:ok, _other} ->
        detail_error(entry, "GitHub returned a bad pull request")

      {:error, reason} ->
        detail_error(entry, GitHubAccess.error_reason(reason))
    end
  end

  defp detail_error(entry, reason) do
    entry = if is_map(entry), do: entry, else: %{}

    %{
      number: entry["number"],
      pr: entry,
      entry: entry,
      error: reason,
      title: entry["title"],
      head_sha: first_sha(entry, %{}),
      base_ref: first_base_ref(entry, %{}),
      base_sha: first_base_sha(entry, %{}),
      draft: entry["draft"] == true
    }
  end

  defp branch_requirements(owner, name, branch, opts) do
    repo_opts = opts

    case GitHub.get_branch(%{owner: owner, repo: name, branch: branch}, repo_opts) do
      {:ok, %{} = body} ->
        case GitHub.list_branch_rules(%{owner: owner, repo: name, branch: branch}, repo_opts) do
          {:ok, rules} when is_list(rules) ->
            protected = body["protected"] == true
            base_sha = nested(body, ["commit", "sha"])

            case {classic_required(body), rules_required(rules)} do
              {{:ok, classic}, {:ok, rule_required}} ->
                required = unique_required(classic ++ rule_required)

                cond do
                  protected and required == [] ->
                    %{
                      protected: true,
                      base_sha: base_sha,
                      required: [],
                      known: false,
                      warning:
                        "branch #{branch} is protected but neither branch protection nor rulesets name any required checks"
                    }

                  true ->
                    %{
                      protected: protected,
                      base_sha: base_sha,
                      required: required,
                      known: true,
                      warning: nil
                    }
                end

              {{:error, reason}, _} ->
                %{
                  protected: protected,
                  base_sha: base_sha,
                  required: [],
                  known: false,
                  warning: "could not read required checks for branch #{branch}: #{reason}"
                }

              {_, {:error, reason}} ->
                %{
                  protected: protected,
                  base_sha: base_sha,
                  required: [],
                  known: false,
                  warning: "could not read required checks for branch #{branch}: #{reason}"
                }
            end

          {:ok, _other} ->
            %{
              protected: body["protected"] == true,
              base_sha: nested(body, ["commit", "sha"]),
              required: [],
              known: false,
              warning: "could not read required checks for branch #{branch}: bad ruleset response"
            }

          {:error, reason} ->
            %{
              protected: body["protected"] == true,
              base_sha: nested(body, ["commit", "sha"]),
              required: [],
              known: false,
              warning:
                "could not read required checks for branch #{branch}: #{GitHubAccess.error_reason(reason)}"
            }
        end

      {:ok, _other} ->
        %{
          protected: nil,
          base_sha: nil,
          required: [],
          known: false,
          warning: "could not read branch #{branch}: bad branch response"
        }

      {:error, reason} ->
        %{
          protected: nil,
          base_sha: nil,
          required: [],
          known: false,
          warning: "could not read branch #{branch}: #{GitHubAccess.error_reason(reason)}"
        }
    end
  end

  defp classic_required(body) do
    case body["protection"] do
      nil ->
        {:ok, []}

      %{} = protection ->
        case protection["required_status_checks"] do
          nil ->
            {:ok, []}

          %{} = rsc ->
            with {:ok, contexts} <- classic_contexts(rsc["contexts"]),
                 {:ok, checks} <- classic_checks(rsc["checks"]) do
              {:ok, contexts ++ checks}
            end

          _ ->
            {:error, "classic required_status_checks was unreadable"}
        end

      _ ->
        {:error, "classic protection was not an object"}
    end
  end

  defp classic_contexts(nil), do: {:ok, []}

  defp classic_contexts(contexts) when is_list(contexts) do
    contexts
    |> Enum.reduce_while({:ok, []}, fn
      context, {:ok, acc} when is_binary(context) and context != "" ->
        {:cont, {:ok, [%{name: context, app_id: nil} | acc]}}

      _other, _acc ->
        {:halt, {:error, "a classic required context was unreadable"}}
    end)
    |> reverse_ok()
  end

  defp classic_contexts(_other), do: {:error, "classic required contexts were unreadable"}

  defp classic_checks(nil), do: {:ok, []}

  defp classic_checks(checks) when is_list(checks) do
    checks
    |> Enum.reduce_while({:ok, []}, fn
      %{"context" => context} = check, {:ok, acc}
      when is_binary(context) and context != "" ->
        case check["app_id"] do
          nil ->
            {:cont, {:ok, [%{name: context, app_id: nil} | acc]}}

          app when is_integer(app) or is_binary(app) ->
            {:cont, {:ok, [%{name: context, app_id: app} | acc]}}

          _ ->
            {:halt, {:error, "a classic required check id was unreadable"}}
        end

      _other, _acc ->
        {:halt, {:error, "a classic required check was unreadable"}}
    end)
    |> reverse_ok()
  end

  defp classic_checks(_other), do: {:error, "classic required checks were unreadable"}

  defp reverse_ok({:ok, entries}), do: {:ok, Enum.reverse(entries)}
  defp reverse_ok(error), do: error

  defp rules_required(rules) when is_list(rules) do
    Enum.reduce_while(rules, {:ok, []}, fn
      rule, _acc when not is_map(rule) ->
        {:halt, {:error, "a rule entry was not an object"}}

      %{"type" => "required_status_checks"} = rule, {:ok, acc} ->
        with %{} = parameters <- rule["parameters"],
             checks when is_list(checks) <- parameters["required_status_checks"],
             {:ok, entries} <- parse_rule_checks(checks) do
          {:cont, {:ok, acc ++ entries}}
        else
          _ ->
            {:halt, {:error, "a required-checks rule had unreadable parameters"}}
        end

      _other, {:ok, acc} ->
        {:cont, {:ok, acc}}
    end)
  end

  defp rules_required(_rules), do: {:error, "rules response was not a list"}

  defp parse_rule_checks(checks) do
    checks
    |> Enum.reduce_while({:ok, []}, fn
      %{"context" => context} = check, {:ok, acc}
      when is_binary(context) and context != "" ->
        case check["integration_id"] || check["app_id"] do
          nil ->
            {:cont, {:ok, [%{name: context, app_id: nil} | acc]}}

          app when is_integer(app) or is_binary(app) ->
            {:cont, {:ok, [%{name: context, app_id: app} | acc]}}

          _other ->
            {:halt, {:error, "a required-checks rule had an unreadable app id"}}
        end

      _other, _acc ->
        {:halt, {:error, "a required-checks rule had an unreadable check"}}
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  defp unique_required(entries) do
    entries
    |> Enum.filter(fn %{name: name} -> is_binary(name) and name != "" end)
    |> Enum.uniq_by(fn %{name: name, app_id: app_id} -> {name, app_id} end)
    |> Enum.sort_by(fn %{name: name, app_id: app_id} -> {name, app_id || -1} end)
  end

  defp load_files(number, owner, name, opts, changed_files) do
    case GitHub.list_pull_request_files(
           %{owner: owner, repo: name, pull_number: number},
           Keyword.put(opts, :max_pages, 31)
         ) do
      {:ok, files} when is_list(files) ->
        count = length(files)

        if Enum.all?(files, &valid_file_entry?/1) do
          paths =
            files
            |> Enum.flat_map(fn file ->
              [file["filename"], file["previous_filename"]]
            end)
            |> Enum.filter(&is_binary/1)
            |> Enum.uniq()
            |> Enum.sort()

          known = is_integer(changed_files) and count >= changed_files

          reason =
            cond do
              known -> nil
              is_integer(changed_files) -> "returned #{count} of #{changed_files} changed files"
              true -> "GitHub did not report changed_files"
            end

          %{
            paths: paths,
            known: known,
            count: count,
            changed_files: changed_files,
            reason: reason
          }
        else
          %{
            paths: nil,
            known: false,
            count: count,
            changed_files: changed_files,
            reason: "a changed-file entry was malformed"
          }
        end

      {:ok, _other} ->
        %{
          paths: nil,
          known: false,
          count: 0,
          changed_files: changed_files,
          reason: "bad changed-files response"
        }

      {:error, reason} ->
        %{
          paths: nil,
          known: false,
          count: 0,
          changed_files: changed_files,
          reason: GitHubAccess.error_reason(reason)
        }
    end
  end

  defp valid_file_entry?(file) do
    is_map(file) and is_binary(file["filename"]) and file["filename"] != "" and
      (is_nil(file["previous_filename"]) or
         (is_binary(file["previous_filename"]) and file["previous_filename"] != ""))
  end

  defp load_checks(detail, owner, name, opts) do
    sha = detail.head_sha

    if is_binary(sha) and sha != "" do
      with {:ok, check_map} when is_map(check_map) <-
             GitHub.list_check_runs_for_ref(%{owner: owner, repo: name, ref: sha}, opts),
           {:ok, status_map} when is_map(status_map) <-
             GitHub.get_combined_status_for_ref(%{owner: owner, repo: name, ref: sha}, opts) do
        %{
          readable: true,
          error: nil,
          check_runs: raw_list(check_map["check_runs"]),
          statuses: raw_list(status_map["statuses"]),
          status_sha: status_map["sha"]
        }
      else
        {:error, reason} ->
          %{
            readable: false,
            error: GitHubAccess.error_reason(reason),
            check_runs: [],
            statuses: [],
            status_sha: nil
          }

        _other ->
          %{
            readable: false,
            error: "bad checks response",
            check_runs: [],
            statuses: [],
            status_sha: nil
          }
      end
    else
      %{
        readable: false,
        error: "pull request has no head sha",
        check_runs: [],
        statuses: [],
        status_sha: nil
      }
    end
  end

  defp build_pr(
         detail,
         repo_info,
         branches,
         files,
         checks,
         known_paths,
         all_files_known?,
         unknown_file_prs
       ) do
    number = detail.number
    branch = Map.get(branches, detail.base_ref, unknown_branch(detail.base_ref))
    file = Map.get(files, number, %{paths: nil, known: false, reason: "files not read"})
    check = Map.get(checks, number, unreadable_checks("checks not read"))
    conflicts = conflict_state(detail.pr, detail.entry)
    mergeable_state = detail.pr["mergeable_state"] || detail.entry["mergeable_state"]

    checks_result =
      if branch.known and check.readable do
        evaluate_checks(branch.required, check, detail.head_sha)
      else
        %{
          passed: [],
          failed: [],
          running: [],
          skipped: [],
          missing: [],
          unknown: [],
          check_run_count: 0,
          all_check_runs_passed: false
        }
      end

    review = review_info(detail, number)

    overlap_known =
      all_files_known? and file.known and Enum.all?(files, fn {_n, f} -> f.known end)

    {overlaps, overlaps_known} =
      if overlap_known do
        own_paths = Map.get(known_paths, number, MapSet.new())

        peers =
          known_paths
          |> Enum.reject(fn {other, _paths} -> other == number end)
          |> Enum.flat_map(fn {other, other_paths} ->
            common = MapSet.intersection(own_paths, other_paths) |> Enum.sort()

            if common == [] do
              []
            else
              [%{number: other, paths: common}]
            end
          end)
          |> Enum.sort_by(& &1.number)

        {peers, true}
      else
        {nil, false}
      end

    tested =
      tested_against_current_base(detail.base_sha, branch.base_sha)

    context = %{
      detail: detail,
      repo_info: repo_info,
      branch: branch,
      file: file,
      checks: checks_result,
      checks_error: check.error,
      checks_readable: check.readable,
      review: review,
      conflicts: conflicts,
      mergeable_state: mergeable_state,
      overlaps: overlaps,
      overlaps_known: overlaps_known,
      all_files_known?: all_files_known?,
      unknown_file_prs: unknown_file_prs,
      tested: tested
    }

    {next_step, reason} = base_next_step(context)

    %{
      number: number,
      title: detail.title,
      head_sha: detail.head_sha,
      base_ref: detail.base_ref,
      base_sha: detail.base_sha,
      draft: detail.draft,
      required_checks: Enum.map(branch.required, & &1.name) |> Enum.uniq() |> Enum.sort(),
      required_checks_known: branch.known,
      checks: checks_result,
      conflicts: conflicts,
      mergeable_state: mergeable_state,
      changed_paths: if(file.known, do: file.paths, else: nil),
      overlaps: overlaps,
      overlaps_known: overlaps_known,
      overlap_unknown_peers: unknown_file_prs,
      adversarial_review: review_public(review),
      review_passed: review.passed,
      tested_against_current_base: tested,
      current_base_sha: branch.base_sha,
      next_step: next_step,
      reason: reason,
      review_state: review.status
    }
  end

  defp unknown_branch(branch) do
    %{
      protected: nil,
      base_sha: nil,
      required: [],
      known: false,
      warning: "required checks are unknown for base #{branch || "(unknown)"}"
    }
  end

  defp unreadable_checks(reason) do
    %{readable: false, error: reason, check_runs: [], statuses: [], status_sha: nil}
  end

  defp evaluate_checks(required, check, head_sha) do
    groups = latest_check_groups(check.check_runs, head_sha)
    status_groups = latest_status_groups(check.statuses, check.status_sha, head_sha)

    required_states =
      Enum.map(required, fn req ->
        {req.name, required_state_from(matching_outcomes(req, groups, status_groups))}
      end)

    run_outcomes = Enum.map(groups, fn group -> {group.name, group.outcome} end)

    status_outcomes =
      Enum.map(status_groups, fn group -> {group.name, group.outcome} end)

    all_outcomes = run_outcomes ++ status_outcomes

    failed =
      all_outcomes
      |> Enum.filter(fn {_name, outcome} -> outcome == :failed end)
      |> Enum.map(&elem(&1, 0))
      |> Kernel.++(for {name, state} <- required_states, state == :failed, do: name)
      |> names()

    running =
      all_outcomes
      |> Enum.filter(fn {_name, outcome} -> outcome == :running end)
      |> Enum.map(&elem(&1, 0))
      |> Kernel.++(for {name, state} <- required_states, state == :running, do: name)
      |> names()

    unknown =
      all_outcomes
      |> Enum.filter(fn {_name, outcome} -> outcome == :unknown end)
      |> Enum.map(&elem(&1, 0))
      |> Kernel.++(for {name, state} <- required_states, state == :unknown, do: name)
      |> names()

    skipped =
      all_outcomes
      |> Enum.filter(fn {_name, outcome} -> outcome in [:skipped, :neutral] end)
      |> Enum.map(&elem(&1, 0))
      |> names()

    missing =
      required_states
      |> Enum.filter(fn {_name, state} -> state == :missing end)
      |> Enum.map(&elem(&1, 0))
      |> names()

    passed =
      required_states
      |> Enum.filter(fn {_name, state} -> state == :passed end)
      |> Enum.map(&elem(&1, 0))
      |> names()

    all_check_runs_passed =
      groups != [] and
        Enum.any?(run_outcomes, fn {_name, outcome} -> outcome == :passed end) and
        Enum.all?(run_outcomes, fn {_name, outcome} ->
          outcome in [:passed, :skipped, :neutral]
        end)

    %{
      passed: passed,
      failed: failed,
      running: running,
      skipped: skipped,
      missing: missing,
      unknown: unknown,
      check_run_count: length(groups),
      all_check_runs_passed: all_check_runs_passed
    }
  end

  defp latest_check_groups(runs, head_sha) do
    {maps, malformed} = Enum.split_with(runs, &is_map/1)

    {on_head, off_head} =
      maps
      |> Enum.with_index()
      |> Enum.split_with(fn {run, _index} -> run["head_sha"] == head_sha end)

    _ = off_head

    malformed_runs =
      malformed ++
        for({run, _index} <- maps |> Enum.with_index(), not is_binary(run["head_sha"]), do: run)

    groups =
      on_head
      |> Enum.map(&elem(&1, 0))
      |> Enum.group_by(fn run -> {check_name(run), app_id(run), suite_key(run)} end)
      |> Enum.map(fn {{raw_name, app_id, suite}, group} ->
        name = raw_name || "(unnamed check run)"

        outcome =
          if is_nil(raw_name) do
            :unknown
          else
            case newest(group, &run_time/1) do
              {:ok, run} -> check_run_outcome(run)
              :unknown -> :unknown
            end
          end

        %{name: name, app_id: app_id, suite: suite, outcome: outcome}
      end)

    unknown_groups =
      malformed_runs
      |> Enum.uniq()
      |> Enum.map(fn run ->
        name =
          if is_map(run) and is_nil(run["head_sha"]),
            do: "(check run without head sha)",
            else: "(malformed check run)"

        %{name: name, app_id: nil, suite: nil, outcome: :unknown}
      end)

    groups ++ unknown_groups
  end

  defp latest_status_groups(statuses, status_sha, head_sha) do
    if is_binary(status_sha) and status_sha == head_sha do
      {named, malformed} =
        Enum.split_with(statuses, fn status ->
          is_map(status) and is_binary(status["context"]) and status["context"] != ""
        end)

      groups =
        named
        |> Enum.group_by(fn status -> status["context"] end)
        |> Enum.map(fn {context, group} ->
          case newest(group, &status_time/1) do
            {:ok, status} -> %{name: context, outcome: status_outcome(status)}
            :unknown -> %{name: context, outcome: :unknown}
          end
        end)

      unknown_groups =
        malformed
        |> Enum.uniq()
        |> Enum.map(fn status ->
          name =
            if is_map(status) and (not is_binary(status["context"]) or status["context"] == ""),
              do: "(unnamed commit status)",
              else: "(malformed commit status)"

          %{name: name, outcome: :unknown}
        end)

      groups ++ unknown_groups
    else
      []
    end
  end

  # Two workflows can share a job name; each check suite (or workflow) is
  # judged on its own. A group whose runs cannot be ordered by id or timestamp
  # is unknown rather than letting an older success stand.
  defp newest(group, time_fun) do
    group = Enum.uniq(group)

    case group do
      [single] ->
        {:ok, single}

      _ ->
        ids = Enum.map(group, & &1["id"])

        cond do
          Enum.all?(ids, &is_integer/1) ->
            if length(Enum.uniq(ids)) == length(ids) do
              {:ok, Enum.max_by(group, & &1["id"])}
            else
              :unknown
            end

          Enum.all?(group, fn item -> is_binary(time_fun.(item)) end) ->
            pairs = Enum.map(group, fn item -> {item, time_fun.(item)} end)
            max_time = pairs |> Enum.map(&elem(&1, 1)) |> Enum.max()
            top = Enum.filter(pairs, fn {_item, time} -> time == max_time end)

            if length(top) == 1 do
              {:ok, top |> hd() |> elem(0)}
            else
              :unknown
            end

          true ->
            :unknown
        end
    end
  end

  defp matching_outcomes(req, groups, status_groups) do
    run_outcomes =
      for group <- groups,
          group.name == req.name,
          is_nil(req.app_id) or group.app_id == req.app_id,
          do: group.outcome

    status_outcomes =
      if is_nil(req.app_id) do
        for group <- status_groups, group.name == req.name, do: group.outcome
      else
        []
      end

    run_outcomes ++ status_outcomes
  end

  defp required_state_from(outcomes) do
    cond do
      :failed in outcomes -> :failed
      :running in outcomes -> :running
      :unknown in outcomes -> :unknown
      :passed in outcomes -> :passed
      true -> :missing
    end
  end

  defp check_run_outcome(run) do
    case run["status"] do
      "completed" ->
        case run["conclusion"] do
          "success" ->
            :passed

          "skipped" ->
            :skipped

          "neutral" ->
            :neutral

          conclusion
          when conclusion in [
                 "failure",
                 "cancelled",
                 "timed_out",
                 "action_required",
                 "stale",
                 "startup_failure"
               ] ->
            :failed

          _ ->
            :unknown
        end

      status when status in ["queued", "in_progress", "waiting", "requested", "pending"] ->
        :running

      _ ->
        :unknown
    end
  end

  defp status_outcome(status) do
    case status["state"] do
      "success" -> :passed
      state when state in ["failure", "error"] -> :failed
      "pending" -> :running
      _ -> :unknown
    end
  end

  defp check_name(run) do
    case run["name"] do
      name when is_binary(name) and name != "" -> name
      _ -> nil
    end
  end

  defp app_id(%{"app" => %{"id" => id}}) when not is_nil(id), do: id
  defp app_id(_run), do: nil

  defp suite_key(%{"check_suite" => %{"id" => id}}) when not is_nil(id), do: id
  defp suite_key(%{"check_suite_id" => id}) when not is_nil(id), do: id
  defp suite_key(%{"workflow_run_id" => id}) when not is_nil(id), do: id

  defp suite_key(%{"check_suite" => %{"workflow_run_id" => id}}) when not is_nil(id), do: id
  defp suite_key(_run), do: nil

  defp run_time(run) do
    ["started_at", "completed_at", "updated_at"]
    |> Enum.find_value(fn key ->
      value = run[key]
      if is_binary(value), do: value
    end)
  end

  defp status_time(status) do
    ["updated_at", "created_at"]
    |> Enum.find_value(fn key ->
      value = status[key]
      if is_binary(value), do: value
    end)
  end

  defp conflict_state(pr, _entry) do
    mergeable = pr["mergeable"]
    state = pr["mergeable_state"]

    cond do
      state == "dirty" -> true
      mergeable == false -> true
      mergeable == true -> false
      true -> nil
    end
  end

  defp review_info(detail, _number) do
    %{
      status: :not_recorded_here,
      present: false,
      passed: false,
      verdict: nil,
      evidence: nil,
      head_sha: nil,
      reviewer_run_id: nil,
      reviewer: nil,
      author_run_id: nil,
      recorded_at: nil,
      reason: "adversarial review is not recorded here for head sha #{short_sha(detail.head_sha)}"
    }
  end

  defp review_public(review) do
    %{
      status: "not_recorded_here",
      present: review.present,
      passed: review.passed,
      verdict: review.verdict,
      evidence: review.evidence,
      head_sha: review.head_sha,
      reviewer_run_id: review.reviewer_run_id,
      reviewer: review.reviewer,
      author_run_id: review.author_run_id,
      recorded_at: review.recorded_at,
      reason: review.reason
    }
  end

  defp tested_against_current_base(base_sha, current_base_sha)
       when is_binary(base_sha) and is_binary(current_base_sha),
       do: base_sha == current_base_sha

  defp tested_against_current_base(_base_sha, _current_base_sha), do: nil

  defp base_next_step(ctx) do
    detail = ctx.detail
    branch = ctx.branch
    review = ctx.review
    checks = ctx.checks
    file = ctx.file

    cond do
      is_binary(detail.error) ->
        {@person, "could not read pull request: #{detail.error}"}

      not ctx.repo_info.known ->
        {@person, ctx.repo_info.warning}

      not branch.known ->
        {@person, branch.warning}

      not is_binary(detail.head_sha) or detail.head_sha == "" ->
        {@person, "pull request has no head sha"}

      not ctx.checks_readable ->
        {@person,
         "could not read checks for head #{short_sha(detail.head_sha)}: #{ctx.checks_error}"}

      detail.draft ->
        {@person, "pull request is a draft"}

      ctx.conflicts == true ->
        {@update, "conflicts with base #{detail.base_ref}"}

      is_nil(ctx.conflicts) ->
        {@person,
         "mergeability is unknown; GitHub has not computed whether it conflicts with #{detail.base_ref}"}

      is_binary(ctx.repo_info.default_branch) and detail.base_ref != ctx.repo_info.default_branch ->
        {@wait,
         "stacked on base #{detail.base_ref}, not the default branch #{ctx.repo_info.default_branch}; wait for its parent"}

      checks.failed != [] ->
        {@fix, "failed checks: #{Enum.join(checks.failed, ", ")}"}

      checks.unknown != [] ->
        {@person, "checks have unknown state: #{Enum.join(checks.unknown, ", ")}"}

      checks.running != [] ->
        {@wait,
         "checks still running for #{short_sha(detail.head_sha)}: #{Enum.join(checks.running, ", ")}"}

      checks.missing != [] ->
        {@wait,
         "required checks missing for #{short_sha(detail.head_sha)}: #{Enum.join(checks.missing, ", ")}"}

      checks.check_run_count == 0 ->
        {@wait, "no check run for head #{short_sha(detail.head_sha)}"}

      not checks.all_check_runs_passed ->
        {@wait, "not every check run for head #{short_sha(detail.head_sha)} passed"}

      not file.known or not ctx.all_files_known? or not ctx.overlaps_known ->
        {@person, overlap_unknown_reason(ctx)}

      ctx.mergeable_state != "clean" ->
        {@person,
         "mergeable_state is #{inspect(ctx.mergeable_state)}; GitHub may require a rule we do not read"}

      review.status != :passed ->
        {@person, review.reason}

      true ->
        {@ready, ready_reason(ctx)}
    end
  end

  defp overlap_unknown_reason(ctx) do
    detail = ctx.detail
    file = ctx.file

    cond do
      not file.known ->
        "changed files list for PR ##{detail.number} is incomplete (#{file.reason}); overlap is unknown"

      ctx.unknown_file_prs != [] ->
        "overlap is unknown because changed files list is incomplete for PR #{Enum.map_join(ctx.unknown_file_prs, ", ", &"##{&1}")}"

      true ->
        "overlap is unknown"
    end
  end

  defp ready_reason(ctx) do
    checks_note =
      if ctx.branch.required == [] do
        "no required checks; at least one check run passed and every check run passed"
      else
        "required checks passed (#{Enum.join(ctx.checks.passed, ", ")}) and every check run passed"
      end

    base_note =
      case ctx.tested do
        false -> "; checks were not run against the current base"
        _ -> ""
      end

    "#{checks_note}; mergeable_state clean; adversarial review passed for head #{short_sha(ctx.detail.head_sha)}#{base_note}"
  end

  defp apply_overlap_order(prs) do
    ready = prs |> Enum.filter(&(&1.next_step == @ready)) |> Enum.sort_by(& &1.number)

    {updated, _chosen} =
      Enum.map_reduce(ready, [], fn pr, chosen ->
        blocker =
          Enum.find(chosen, fn earlier ->
            Enum.any?(pr.overlaps || [], fn overlap -> overlap.number == earlier.number end)
          end)

        if blocker do
          updated = %{
            pr
            | next_step: @wait,
              reason:
                "overlaps PR ##{blocker.number}; wait for ##{blocker.number}, then check again"
          }

          {updated, chosen}
        else
          {pr, chosen ++ [pr]}
        end
      end)

    updated_by = Map.new(updated, &{&1.number, &1})

    Enum.map(prs, fn pr ->
      if pr.next_step == @ready do
        Map.fetch!(updated_by, pr.number)
      else
        pr
      end
    end)
  end

  defp proposed_order(prs) do
    prs
    |> Enum.sort_by(fn pr -> {Map.get(@ranks, pr.next_step, 9), pr.number} end)
    |> Enum.map(& &1.number)
  end

  defp branch_warnings(branches) do
    branches
    |> Map.values()
    |> Enum.map(& &1.warning)
    |> Enum.reject(&is_nil/1)
  end

  defp file_warnings(files) do
    for {number, file} <- files, not file.known do
      "changed files list for PR ##{number} is incomplete (#{file.reason}); overlap is unknown"
    end
  end

  defp check_warnings(details, checks) do
    for detail <- details,
        check = Map.get(checks, detail.number),
        check != nil and not check.readable do
      "checks for PR ##{detail.number} could not be read: #{check.error}"
    end
  end

  defp put_rate_limit(result) do
    case GitHub.rate_limit() do
      nil -> result
      limit -> Map.put(result, :rate_limit, limit)
    end
  end

  defp raw_list(value) when is_list(value), do: value
  defp raw_list(_value), do: []

  defp names(list) do
    list
    |> Enum.filter(&is_binary/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp integer_or_zero(value) when is_integer(value), do: value
  defp integer_or_zero(_value), do: 0

  defp first_sha(pr, entry) do
    first_text(nested(pr, ["head", "sha"]), nested(entry, ["head", "sha"]))
  end

  defp first_base_ref(pr, entry) do
    first_text(nested(pr, ["base", "ref"]), nested(entry, ["base", "ref"]))
  end

  defp first_base_sha(pr, entry) do
    first_text(nested(pr, ["base", "sha"]), nested(entry, ["base", "sha"]))
  end

  defp nested(value, []), do: value

  defp nested(map, [key | rest]) when is_map(map) do
    map
    |> Map.get(key)
    |> nested(rest)
  end

  defp nested(_value, _path), do: nil

  defp first_int(a, _b) when is_integer(a), do: a
  defp first_int(_a, b) when is_integer(b), do: b
  defp first_int(_a, _b), do: nil

  defp first_text(a, _b) when is_binary(a) and a != "", do: a
  defp first_text(_a, b) when is_binary(b) and b != "", do: b
  defp first_text(_a, _b), do: nil

  defp short_sha(sha) when is_binary(sha), do: String.slice(sha, 0, 12)
  defp short_sha(_sha), do: "unknown"
end
