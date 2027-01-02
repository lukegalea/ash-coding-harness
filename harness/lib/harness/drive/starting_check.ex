# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Drive.StartingCheck do
  @moduledoc """
  The task's visible check, run once on the starting tree before the first model
  call and stored on the run as information.

  It answers whether the check the task will later be judged by already passed
  before the agent changed anything. The result is one of:

    * `"passed"` — the check exited 0 on the starting tree; its message is
      "this check already passed before the change, so it cannot show that the change works";
    * `"failed"` — the check ran and did not exit 0;
    * `"not_known"` — the check could not run (it timed out, was refused by a
      closed view, named a missing command, or the task has no visible check);
    * `"not_run"` — the check was not run before the change: the task declares a
      `regression` override (its visible check is the repository's existing
      gate, which passes on the starting tree by design). It runs in full at
      acceptance.

  A result is never a verdict; a passing starting check refuses a submit unless
  the task declares `check_already_passes` for documentation, refactoring or
  regression. A task that declares a `regression` override is not run through
  the check at all: its declaration is recorded as `not_run` with the override
  (documentation and refactoring still run their check).
  The result is a note for the person accepting the run.
  """

  alias Harness.Drive.{Task, ThrowawayCopy}
  alias Harness.Mission.Checks

  @key "_harness_starting_check"

  @passed "this check already passed before the change, so it cannot show that the change works"
  @failed "this check did not pass before the change"
  @not_known "the starting-tree check result is not known"
  @not_run "this check was not run before the change; the task declares that it already passes"

  @doc "The variables key the result is stored under."
  @spec key() :: String.t()
  def key, do: @key

  @doc "The message shown when the starting-tree check already passed."
  @spec passed_message() :: String.t()
  def passed_message, do: @passed

  @doc "The message shown when a declared regression check was not run."
  @spec not_run_message() :: String.t()
  def not_run_message, do: @not_run

  @doc """
  Run the task's visible check against `workspace` (a workspace struct/map with
  `path` and `base`, or a path) and return its plain-data result. Never raises.
  """
  @spec run(map(), map() | String.t(), keyword()) :: map()
  def run(task, workspace, opts \\ []) do
    path = workspace_path(workspace)
    base = workspace_base(workspace)
    closed? = Keyword.get(opts, :closed_view, false) in [true, "closed", :closed]

    result =
      try do
        cond do
          match?(%{"kind" => "regression"}, override(task)) ->
            declared = override(task)

            result(
              "not_run",
              @not_run,
              Map.get(task, :test) || "declared",
              nil,
              "the task declares (regression) that its visible check already passes: #{declared["reason"]}"
            )

          Map.get(task, :read_only, false) ->
            not_known("the task has no visible check")

          is_binary(Map.get(task, :test)) and Map.get(task, :test) != "" ->
            in_copy(path, fn copy -> command_check(task, copy, closed?) end)

          is_map(Map.get(task, :exunit)) ->
            in_copy(path, fn copy -> exunit_check(task, copy, base, closed?) end)

          true ->
            not_known("the task has no visible check")
        end
      rescue
        error -> not_known("the check raised: #{Exception.message(error)}")
      catch
        kind, reason -> not_known("the check failed: #{kind} #{inspect(reason)}")
      end

    Map.put(result, "override", override(task))
  end

  defp override(task) do
    case Map.get(task, :check_already_passes) || Map.get(task, "check_already_passes") do
      %{kind: kind, reason: reason} when is_binary(kind) and is_binary(reason) ->
        %{"kind" => kind, "reason" => reason}

      %{"kind" => kind, "reason" => reason} when is_binary(kind) and is_binary(reason) ->
        %{"kind" => kind, "reason" => reason}

      _ ->
        nil
    end
  end

  @doc "Store `result` on a run's variables map under the starting-check key."
  @spec record(map() | nil, map()) :: map()
  def record(variables, result) when is_map(result) do
    Map.put(variables || %{}, @key, result)
  end

  @doc "The stored result of `run`, or a `not_known` result when none was recorded."
  @spec for_run(map() | nil) :: map()
  def for_run(run) do
    variables =
      Map.get(run || %{}, :variables) || Map.get(run || %{}, "variables") || %{}

    case Map.get(variables, @key) || Map.get(variables, String.to_atom(@key)) do
      result when is_map(result) -> normalize(result)
      _ -> not_known("no starting-tree check was recorded")
    end
  end

  @doc "The plain-data view of a run's starting check for status, runs and verdicts."
  @spec view(map() | nil) :: map()
  def view(run), do: atomize(for_run(run))

  defp in_copy(path, fun) when is_binary(path) do
    case ThrowawayCopy.with_copy(path, fun) do
      %{} = result -> result
      {:error, reason} -> not_known("the workspace could not be copied: #{reason}")
    end
  end

  defp in_copy(_path, _fun), do: not_known("the workspace is not a directory")

  defp command_check(task, path, closed?) do
    command = Map.get(task, :test)

    spec =
      %{"id" => "task-test", "kind" => "command", "command" => command}
      |> put_env(Map.get(task, :env, []))
      |> put_closed(closed?)

    case Checks.run(path, [spec]) do
      [%{"exit" => 0} = record] ->
        passed(command, record["exit"], nil)

      [%{"exit" => code} = record] when is_integer(code) ->
        if code in [124, 126, 127] do
          not_known("the command could not run (exit #{code})", command, code, record["output"])
        else
          failed(command, code, record["output"])
        end

      [] ->
        not_known("the check did not run", command)

      other ->
        not_known("the check returned an unexpected result: #{inspect(other)}", command)
    end
  end

  defp exunit_check(task, path, base, closed?) do
    spec =
      task
      |> Task.exunit_spec()
      |> put_base(base)
      |> put_env(Map.get(task, :env, []))
      |> put_closed(closed?)

    if is_nil(spec) or is_nil(base) do
      not_known("the ExUnit check could not be prepared", "exunit")
    else
      case Checks.run(path, [spec]) do
        [%{} = check] ->
          case exunit_partition(task, check) do
            {:in, reason} ->
              passed("exunit", check["exit"], reason)

            {:out, reason} ->
              failed("exunit", check["exit"], reason)

            {_partition, reason} ->
              not_known(reason || "the ExUnit check did not decide", "exunit", check["exit"])
          end

        [] ->
          not_known("the ExUnit check did not run", "exunit")

        other ->
          not_known("the ExUnit check returned an unexpected result: #{inspect(other)}", "exunit")
      end
    end
  end

  defp exunit_partition(task, check) do
    run =
      AshAcceptance.AgentRun.new!(%{
        "id" => "starting-check",
        "agent" => "coder",
        "version" => "starting",
        "status" => "completed",
        "checks" => [Map.put(check, "environment", "test")]
      })

    fact =
      AshAcceptance.AgentRun.Observe.evaluate(
        "task-exunit",
        0,
        Task.exunit_observation(task),
        run
      )

    {fact.partition, fact.reason}
  end

  defp put_env(spec, [_ | _] = names), do: Map.put(spec, "env", names)
  defp put_env(spec, _), do: spec

  defp put_base(spec, base) when is_map(spec) and is_binary(base),
    do: Map.put(spec, "base", base)

  defp put_base(spec, _base), do: spec

  defp put_closed(spec, true), do: Map.put(spec, "__closed_view", "closed")
  defp put_closed(spec, _), do: spec

  defp passed(command, exit, reason) do
    result("passed", @passed, command, exit, reason)
  end

  defp failed(command, exit, reason) do
    result("failed", @failed, command, exit, reason)
  end

  defp not_known(reason, command \\ nil, exit \\ nil, output \\ nil) do
    result("not_known", @not_known, command, exit, output || reason)
    |> Map.put("reason", reason)
  end

  defp result(result, message, command, exit, reason) do
    %{
      "result" => result,
      "message" => message,
      "command" => command,
      "exit" => exit,
      "reason" => reason
    }
  end

  defp normalize(result) do
    %{
      "result" => to_string(Map.get(result, "result") || Map.get(result, :result) || "not_known"),
      "message" => Map.get(result, "message") || Map.get(result, :message) || @not_known,
      "command" => Map.get(result, "command") || Map.get(result, :command),
      "exit" => Map.get(result, "exit") || Map.get(result, :exit),
      "reason" => Map.get(result, "reason") || Map.get(result, :reason),
      "override" => normalize_override(Map.get(result, "override") || Map.get(result, :override))
    }
  end

  defp normalize_override(%{kind: kind, reason: reason}),
    do: %{"kind" => kind, "reason" => reason}

  defp normalize_override(%{"kind" => kind, "reason" => reason}),
    do: %{"kind" => kind, "reason" => reason}

  defp normalize_override(_), do: nil

  defp atomize(result) do
    %{
      result: result["result"],
      message: result["message"],
      command: result["command"],
      exit: result["exit"],
      reason: result["reason"],
      override: atomize_override(result["override"])
    }
  end

  defp atomize_override(%{"kind" => kind, "reason" => reason}), do: %{kind: kind, reason: reason}
  defp atomize_override(_), do: nil

  defp workspace_path(%{path: path}) when is_binary(path), do: path
  defp workspace_path(%{"path" => path}) when is_binary(path), do: path
  defp workspace_path(path) when is_binary(path), do: path
  defp workspace_path(_), do: nil

  defp workspace_base(%{base: base}) when is_binary(base), do: base
  defp workspace_base(%{"base" => base}) when is_binary(base), do: base
  defp workspace_base(_), do: nil
end
