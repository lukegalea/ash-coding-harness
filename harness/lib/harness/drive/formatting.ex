# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Drive.Formatting do
  @moduledoc """
  Formatting information for a finished run: when the run ends, check the
  Elixir files it changed with `mix format --check-formatted` and store the
  result on the run. `Drive.verdict/1` reads that stored result and never
  starts a command.

  `mix format` runs only in the closed child view, in a throwaway copy made by
  `Harness.Drive.ThrowawayCopy`; it never runs in the workspace. The changed
  file list comes from the command's own output. This is information only and
  never changes a verdict. A formatter that cannot run (no Mix project owns a
  file, the run is not under the closed view, a copy cannot be made, a timeout,
  or a format error that is not a formatting difference) is `"not_known"`,
  never `"formatted"`. With no changed Elixir files the result is
  `"nothing_to_check"`.

  The result has `unformatted` and `unchecked` lists: `unchecked` names every
  changed Elixir file whose project could not be checked.
  """

  alias Harness.Drive.{Diff, ThrowawayCopy}
  alias Harness.Edit.Validate
  alias Harness.Execution.{ClosedChildView, Identity, Run}
  alias Harness.Mission.Workspace
  alias Harness.Mission.WorkspaceOps

  @key "_harness_formatting"
  @default_timeout_ms 60_000
  @unformatted_marker "The following files are not formatted:"

  @doc "The variables key the result is stored under."
  @spec key() :: String.t()
  def key, do: @key

  @doc "The timeout for one format check, in milliseconds."
  @spec timeout_ms() :: pos_integer()
  def timeout_ms do
    case Application.get_env(:harness, :format_timeout_ms) do
      ms when is_integer(ms) and ms > 0 ->
        ms

      _ ->
        case System.get_env("HARNESS_FORMAT_TIMEOUT_MS") do
          value when is_binary(value) ->
            case Integer.parse(value) do
              {ms, ""} when ms > 0 -> ms
              _ -> @default_timeout_ms
            end

          _ ->
            @default_timeout_ms
        end
    end
  end

  @doc """
  Check the Elixir files changed in `workspace` since its base. Returns
  `%{result: "formatted" | "not_formatted" | "not_known" | "nothing_to_check",
  unformatted: [path], unchecked: [path], reason: String.t() | nil}`. Never
  raises.
  """
  @spec check(map() | nil, keyword()) :: map()
  def check(workspace, opts \\ []) do
    try do
      do_check(workspace, opts)
    rescue
      error -> not_known("the format check raised: #{Exception.message(error)}")
    catch
      kind, reason -> not_known("the format check failed: #{kind} #{inspect(reason)}")
    end
  end

  @doc "A `not_known` result for callers that cannot run the check."
  @spec not_known(String.t()) :: map()
  def not_known(reason) do
    %{result: "not_known", unformatted: [], unchecked: [], reason: reason}
  end

  @doc "Whether `run` already has a stored formatting result."
  @spec stored?(map() | nil) :: boolean()
  def stored?(run) do
    variables = variables_of(run)
    Map.has_key?(variables, @key) or Map.has_key?(variables, String.to_atom(@key))
  end

  @doc """
  The stored view of a run's formatting result for `Drive.verdict/1`. A run
  with nothing stored answers `not_known` with "this run was not checked".
  """
  @spec view(map() | nil) :: map()
  def view(run) do
    variables = variables_of(run)

    case Map.get(variables, @key) || Map.get(variables, String.to_atom(@key)) do
      result when is_map(result) -> atomize(result)
      _ -> not_known("this run was not checked")
    end
  end

  @doc """
  Check and store the formatting result for a run that has just ended. Does
  nothing when a result is already stored or the run is missing. Never raises
  and never changes the run's status, verdict or decision.
  """
  @spec record_run(String.t() | nil) :: :ok
  def record_run(run_id) when is_binary(run_id) do
    try do
      actor = Identity.owner_actor()

      case Ash.get(Run, run_id, actor: actor) do
        {:ok, run} ->
          if not stored?(run) do
            result = check_run(run)

            _ =
              Ash.update(run, %{formatting: stringify(result)},
                action: :record_formatting,
                actor: actor
              )
          end

          :ok

        _ ->
          :ok
      end
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end
  end

  def record_run(_run_id), do: :ok

  defp check_run(run) do
    actor = Identity.owner_actor()

    case workspace(run, actor) do
      {:ok, workspace} ->
        check(workspace, closed_view: ClosedChildView.view(run) == "closed")

      _ ->
        not_known("the run has no workspace to check")
    end
  end

  defp workspace(%{subject_type: "Harness.Mission.Workspace", subject_id: id}, actor) do
    Ash.get(Workspace, id, actor: actor)
  end

  defp workspace(_run, _actor), do: {:error, :no_workspace}

  defp do_check(workspace, opts) do
    path = map_get(workspace, :path)
    base = map_get(workspace, :base)
    warm_exclude = map_get(workspace, :warm_exclude) || []
    closed? = Keyword.get(opts, :closed_view, false) in [true, "closed", :closed]
    timeout = Keyword.get(opts, :timeout_ms) || timeout_ms()

    cond do
      not closed? ->
        not_known("the formatter only runs in the closed child view")

      not is_binary(path) or not is_binary(base) ->
        not_known("the run has no workspace to check")

      true ->
        # Copy before reading the diff or running anything: the original
        # workspace is never touched by the formatter or its build.
        case ThrowawayCopy.with_copy(path, fn copy ->
               check_copy(copy, base, warm_exclude, closed?, timeout)
             end) do
          %{} = result -> result
          {:error, reason} -> not_known("the workspace could not be copied: #{reason}")
        end
    end
  end

  defp check_copy(copy, base, warm_exclude, closed?, timeout) do
    case Diff.read(copy, base, warm_exclude: warm_exclude) do
      {:ok, %{files: files}} ->
        elixir =
          for %{"path" => file, "op" => op} <- files, op != "delete", elixir?(file), do: file

        if elixir == [] do
          %{result: "nothing_to_check", unformatted: [], unchecked: [], reason: nil}
        else
          projects = Enum.group_by(elixir, &Validate.project_of(copy, &1))
          summarize(Enum.map(projects, &check_project(copy, &1, closed?, timeout)))
        end

      {:error, reason} ->
        not_known("the changed files could not be read: #{inspect(reason)}")
    end
  end

  defp check_project(_copy, {nil, files}, _closed?, _timeout) do
    {:unknown, files, Enum.map(files, &"no Mix project owns #{&1}")}
  end

  defp check_project(copy, {project, files}, closed?, timeout) do
    rels = Enum.map(files, &Path.relative_to(&1, project))

    command =
      "cd #{quote_shell(project)} && timeout -k 1 #{timeout_arg(timeout)} " <>
        "mix format --check-formatted -- " <> Enum.map_join(rels, " ", &quote_shell/1)

    :telemetry.execute([:harness, :drive, :formatting], %{checks: 1}, %{project: project})

    case WorkspaceOps.run_command(copy, command, closed_view: closed?) do
      {:ok, 0, _out} ->
        :formatted

      {:ok, code, _out} when code in [124, 137] ->
        {:unknown, files, ["the formatter timed out after #{timeout} ms"]}

      {:ok, code, out} ->
        cond do
          String.contains?(out, "mix format failed for file:") ->
            {:unknown, files, ["mix format could not run: #{tail(out)}"]}

          String.contains?(out, @unformatted_marker) ->
            case unformatted_from_output(out, copy, project, files) do
              [] ->
                {:unknown, files, ["mix format reported no unformatted files: #{tail(out)}"]}

              listed ->
                {:unformatted, listed, files -- listed}
            end

          format_error?(out) ->
            {:unknown, files, ["mix format could not run: #{tail(out)}"]}

          true ->
            {:unknown, files, ["mix format exited #{code}: #{tail(out)}"]}
        end

      {:error, reason} ->
        {:unknown, files, ["mix format could not run: #{inspect(reason)}"]}
    end
  end

  # `mix format` prints absolute paths in its list; map them back to the
  # repo-relative changed files. The lines after the marker are the complete
  # list, followed by a blank line and a diff.
  defp unformatted_from_output(out, copy, project, files) do
    lines = String.split(out, "\n")
    index = Enum.find_index(lines, &String.contains?(&1, @unformatted_marker))

    if is_nil(index) do
      []
    else
      project_dir = Path.expand(Path.join(copy, project))

      by_abs =
        Map.new(files, fn file ->
          rel = Path.relative_to(file, project)
          {Path.expand(Path.join(project_dir, rel)), file}
        end)

      lines
      |> Enum.drop(index + 1)
      |> Enum.drop_while(&(String.trim(&1) == ""))
      |> Enum.take_while(&(String.trim(&1) != ""))
      |> Enum.map(fn line ->
        line |> strip_ansi() |> String.trim() |> String.trim_leading("* ")
      end)
      |> Enum.flat_map(fn listed ->
        case Map.get(by_abs, Path.expand(listed, project_dir)) do
          nil -> []
          file -> [file]
        end
      end)
    end
  end

  defp format_error?(out) do
    String.contains?(out, "** (") or String.contains?(out, "mix format failed for file:")
  end

  defp strip_ansi(text), do: Regex.replace(~r/\e\[[0-9;]*[A-Za-z]/, text, "")

  defp summarize(results) do
    unformatted =
      results
      |> Enum.flat_map(fn
        {:unformatted, files, _checked} -> files
        _ -> []
      end)
      |> Enum.uniq()

    unchecked =
      results
      |> Enum.flat_map(fn
        {:unknown, files, _reasons} -> files
        _ -> []
      end)
      |> Enum.uniq()

    unknown =
      results
      |> Enum.flat_map(fn
        {:unknown, _files, reasons} -> List.wrap(reasons)
        _ -> []
      end)
      |> Enum.uniq()

    cond do
      unknown != [] ->
        %{
          result: "not_known",
          unformatted: unformatted,
          unchecked: unchecked,
          reason: Enum.join(unknown, "; ")
        }

      unformatted != [] ->
        %{result: "not_formatted", unformatted: unformatted, unchecked: unchecked, reason: nil}

      true ->
        %{result: "formatted", unformatted: [], unchecked: unchecked, reason: nil}
    end
  end

  defp elixir?(file), do: Path.extname(file) in [".ex", ".exs"]

  defp map_get(value, key) when is_map(value),
    do: Map.get(value, key) || Map.get(value, to_string(key))

  defp map_get(_value, _key), do: nil

  defp variables_of(nil), do: %{}

  defp variables_of(run) when is_map(run),
    do: Map.get(run, :variables) || Map.get(run, "variables") || %{}

  defp variables_of(_run), do: %{}

  defp stringify(result) do
    %{
      "result" => result.result,
      "unformatted" => result.unformatted,
      "unchecked" => result.unchecked,
      "reason" => result.reason
    }
  end

  defp atomize(result) do
    %{
      result: Map.get(result, "result") || Map.get(result, :result) || "not_known",
      unformatted: Map.get(result, "unformatted") || Map.get(result, :unformatted) || [],
      unchecked: Map.get(result, "unchecked") || Map.get(result, :unchecked) || [],
      reason: Map.get(result, "reason") || Map.get(result, :reason)
    }
  end

  defp timeout_arg(ms) when is_integer(ms) and ms >= 1000, do: "#{div(ms, 1000)}s"
  defp timeout_arg(ms) when is_integer(ms) and ms > 0, do: "#{Float.to_string(ms / 1000)}s"
  defp timeout_arg(_ms), do: "60s"

  defp quote_shell(word), do: "'" <> String.replace(word, "'", "'\\''") <> "'"

  defp tail(out) do
    out |> String.split("\n") |> Enum.take(-8) |> Enum.join("\n") |> String.trim()
  end
end
