defmodule Harness.Tools.Local do
  @moduledoc """
  The workspace-local tools: `read_file`, `list_files` and `run_tests`.
  These run in the harness itself against the worktree (the
  `Harness.Mission.WorkspaceOps` API); they never touch the daemon.
  """

  alias Harness.Mission.WorkspaceOps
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
  output tail. `target` and `tag` are `mix test` arguments and do not apply to it.
  """
  def run_tests(workspace_path, %{"__task_test" => command}) when is_binary(command) do
    case WorkspaceOps.run_command(workspace_path, command) do
      {:ok, exit, output} -> {:ok, %{exit_status: exit, command: command, tail: output}}
      {:error, reason} -> {:error, {:run_tests, reason}}
    end
  end

  def run_tests(workspace_path, args) do
    with {:ok, argv} <- test_argv(args || %{}) do
      case WorkspaceOps.run_tests(workspace_path, argv) do
        {:ok, exit, output} ->
          {:ok, Map.put(TestReport.parse(output), :exit_status, exit)}

        {:error, reason} ->
          {:error, {:run_tests, reason}}
      end
    end
  end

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
