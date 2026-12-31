defmodule Harness.Tools.Local do
  @moduledoc """
  The workspace-local tools: `read_file`, `list_files` and `run_tests`.
  These run in the harness itself against the worktree (the
  `Harness.Mission.WorkspaceOps` API); they never touch the daemon.
  """

  alias Harness.Mission.{ExUnitCheck, WorkspaceOps}
  alias Harness.Tools.TestReport

  @doc "Read one worktree file (path-traversal-guarded)."
  def read_file(workspace_path, args) do
    path = args["path"] || args[:path] || ""

    case WorkspaceOps.read_file(workspace_path, path) do
      {:ok, text} ->
        {:ok, %{path: path, size: byte_size(text), content: text}}

      {:error, reason} ->
        {:error, {:read_file, reason}}
    end
  end

  @list_cap 500

  @doc """
  List the worktree's files under a prefix (default: all), capped at
  #{@list_cap} paths. A capped result says how many matched and asks for a
  narrower prefix instead of shipping the whole tree.
  """
  def list_files(workspace_path, args) do
    prefix = args["prefix"] || args[:prefix] || ""

    case WorkspaceOps.list_files(workspace_path, prefix) do
      list when is_list(list) ->
        total = length(list)

        if total > @list_cap do
          {:ok,
           %{
             count: total,
             files: Enum.take(list, @list_cap),
             truncated: true,
             hint:
               "#{total} files match; showing the first #{@list_cap}. " <>
                 "Narrow the prefix (e.g. a directory such as \"harness/lib/\")."
           }}
        else
          {:ok, %{count: total, files: list}}
        end

      {:error, reason} ->
        {:error, {:list_files, reason}}
    end
  end

  @doc """
  Run `mix test` in the worktree's `harness/` project (15-minute cap),
  optionally narrowed by `target` (test paths, `path:line`, space-separated)
  and `tag` (`--only tag`). Returns the parsed report
  (`Harness.Tools.TestReport`): the summary counts and each failure's
  test, location and message, never the raw output tail.

  A driven task's mission may declare its own test command (`Harness.Mission.TaskTest`, passed as
  `"__task_test"`): that runs instead, at the workspace root, and answers with its exit status and
  output tail. When it declares an ExUnit check (`"__task_exunit"`, the same spec and base as the
  done-condition), that check runs instead and returns the parsed report, the named test's status
  and its failure text. `target` and `tag` are `mix test` arguments and do not apply to either.
  """
  def run_tests(workspace_path, %{"__task_test" => command} = args) when is_binary(command) do
    case WorkspaceOps.run_command(workspace_path, command, closed_opts(workspace_path, args)) do
      {:ok, exit, output} -> {:ok, %{exit_status: exit, command: command, tail: output}}
      {:error, reason} -> {:error, {:run_tests, reason}}
    end
  end

  def run_tests(workspace_path, %{"__task_exunit" => spec} = args) when is_map(spec) do
    spec =
      if args["__closed_view"] in [true, "closed", :closed],
        do: Map.put(spec, "__closed_view", "closed"),
        else: spec

    {:ok, exunit_result(workspace_path, spec)}
  end

  def run_tests(workspace_path, args) do
    with {:ok, argv} <- test_argv(args || %{}) do
      case WorkspaceOps.run_tests(workspace_path, argv, closed_opts(workspace_path, args)) do
        {:ok, exit, output} ->
          {:ok, Map.put(TestReport.parse(output), :exit_status, exit)}

        {:error, reason} ->
          {:error, {:run_tests, reason}}
      end
    end
  end

  defp closed_opts(workspace_path, args) do
    if is_map(args) and args["__closed_view"] in [true, "closed", :closed],
      do: [closed_view: true, worktree: workspace_path],
      else: []
  end

  defp exunit_result(workspace_path, spec) do
    check = ExUnitCheck.run(workspace_path, spec)
    report = TestReport.parse(check["output"] || "")
    {matching, reasons, status} = exunit_status(spec, check)
    failure = exunit_failure(status, matching, reasons, report, check["output"] || "")

    named = %{
      test: spec["test"] || "ac:#{spec["ac"]}",
      suite: spec["suite"],
      status: status,
      failure: failure,
      reasons: reasons,
      results: matching
    }

    report
    |> Map.put(:exit_status, check["exit"])
    |> Map.put(:command, check["command"])
    |> Map.put(:check, check["id"])
    |> Map.put(:test, named.test)
    |> Map.put(:named_test, named)
    |> Map.put(:failure, failure)
  end

  defp exunit_status(spec, check) do
    if is_map(check["results"]) do
      with %{"suite" => suite} = observation when is_binary(suite) <-
             exunit_observation(spec),
           %{"checks" => matching} = found <-
             AshAcceptance.Checks.verdict(
               %{
                 "id" => observation["ac"] || :none,
                 "check" => Map.take(observation, ["suite", "test"])
               },
               check["results"]
             ) do
        status =
          cond do
            matching == [] -> "missing"
            Enum.any?(matching, &(&1["status"] == "failed")) -> "failed"
            Enum.any?(matching, &(&1["status"] == "skipped")) -> "skipped"
            Enum.all?(matching, &(&1["status"] == "passed")) -> "passed"
            true -> "unknown"
          end

        {matching, found["reasons"] || [], status}
      else
        _no_results ->
          reason = String.trim(check["output"] || "")

          {[],
           [
             if(reason == "",
               do: "no result was recorded for the ExUnit check",
               else: reason
             )
           ], "unknown"}
      end
    else
      reason = String.trim(check["output"] || "")

      {[], [if(reason == "", do: "no result was recorded for the ExUnit check", else: reason)],
       "unknown"}
    end
  end

  defp exunit_observation(%{"suite" => suite} = spec) when is_binary(suite) do
    cond do
      is_binary(spec["test"]) ->
        %{"type" => "exunit", "suite" => suite, "test" => spec["test"], "check" => spec["id"]}

      is_binary(spec["ac"]) ->
        %{"type" => "exunit", "suite" => suite, "ac" => spec["ac"], "check" => spec["id"]}

      true ->
        %{"type" => "exunit", "suite" => suite, "check" => spec["id"]}
    end
  end

  defp exunit_observation(_spec), do: nil

  defp exunit_failure(status, matching, reasons, report, output) do
    names =
      matching
      |> Enum.map(&normalize_name(&1["name"]))
      |> MapSet.new()

    matched =
      report.failures
      |> Enum.filter(&MapSet.member?(names, normalize_name(&1.test)))
      |> Enum.map_join("\n\n", & &1.message)

    output = String.trim(output)

    cond do
      status == "passed" -> nil
      status == "failed" and matched != "" -> matched
      status in ["skipped", "missing"] and reasons != [] -> Enum.join(reasons, "; ")
      output != "" -> output
      reasons != [] -> Enum.join(reasons, "; ")
      true -> nil
    end
  end

  defp normalize_name(name) when is_binary(name), do: String.replace_prefix(name, "test ", "")
  defp normalize_name(_name), do: nil

  @safe ~r/\A[A-Za-z0-9_.\/:-]+\z/

  @doc false
  # Public for tests: the `mix test` arguments a tool call asks for.
  def test_argv(args) do
    target = args["target"] || args[:target] || ""
    tag = args["tag"] || args[:tag]

    paths =
      target
      |> String.split(~r/[\s,]+/, trim: true)
      |> Enum.map(&String.replace_prefix(&1, "harness/", ""))

    tag_args = if tag in [nil, ""], do: [], else: ["--only", tag]
    words = paths ++ tag_args

    cond do
      Enum.any?(paths, &String.contains?(&1, "..")) ->
        {:error, {:run_tests, {:invalid_target, target}}}

      not Enum.all?(words, &Regex.match?(@safe, &1)) ->
        {:error, {:run_tests, {:invalid_target, target <> " " <> to_string(tag)}}}

      true ->
        {:ok, words}
    end
  end
end
