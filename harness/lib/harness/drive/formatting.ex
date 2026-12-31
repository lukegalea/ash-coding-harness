# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Drive.Formatting do
  @moduledoc """
  Formatting information for a finished run: check the Elixir files the run
  changed with `mix format --check-formatted` and list the ones that are not
  formatted.

  `mix format` runs only in the closed child view, in a throwaway copy made by
  `Harness.Drive.ThrowawayCopy`; it never runs in the workspace. The changed
  file list comes from the command's own output. This is information only and
  never changes a verdict. A formatter that cannot run (no Mix project owns a
  file, the run is not under the closed view, a copy cannot be made, or a
  format error that is not a formatting difference) is `"not_known"`, never
  `"formatted"`.
  """

  alias Harness.Drive.{Diff, ThrowawayCopy}
  alias Harness.Edit.Validate
  alias Harness.Mission.WorkspaceOps

  @unformatted_marker "The following files are not formatted:"

  @doc """
  Check the Elixir files changed in `workspace` since its base. Returns
  `%{result: "formatted" | "not_formatted" | "not_known", unformatted: [path],
  reason: String.t() | nil}`. Never raises.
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
    %{result: "not_known", unformatted: [], reason: reason}
  end

  defp do_check(workspace, opts) do
    path = map_get(workspace, :path)
    base = map_get(workspace, :base)
    warm_exclude = map_get(workspace, :warm_exclude) || []
    closed? = Keyword.get(opts, :closed_view, false) in [true, "closed", :closed]

    cond do
      not closed? ->
        not_known("the formatter only runs in the closed child view")

      not is_binary(path) or not is_binary(base) ->
        not_known("the run has no workspace to check")

      true ->
        # Copy before reading the diff or running anything: the original
        # workspace is never touched by the formatter or its build.
        case ThrowawayCopy.with_copy(path, fn copy ->
               check_copy(copy, base, warm_exclude, closed?)
             end) do
          %{} = result -> result
          {:error, reason} -> not_known("the workspace could not be copied: #{reason}")
        end
    end
  end

  defp check_copy(copy, base, warm_exclude, closed?) do
    case Diff.read(copy, base, warm_exclude: warm_exclude) do
      {:ok, %{files: files}} ->
        elixir =
          for %{"path" => file, "op" => op} <- files, op != "delete", elixir?(file), do: file

        if elixir == [] do
          not_known("no Elixir files changed")
        else
          projects = Enum.group_by(elixir, &Validate.project_of(copy, &1))
          summarize(Enum.map(projects, &check_project(copy, &1, closed?)))
        end

      {:error, reason} ->
        not_known("the changed files could not be read: #{inspect(reason)}")
    end
  end

  defp check_project(_copy, {nil, files}, _closed?) do
    {:unknown, Enum.map(files, &"no Mix project owns #{&1}")}
  end

  defp check_project(copy, {project, files}, closed?) do
    rels = Enum.map(files, &Path.relative_to(&1, project))

    command =
      "cd #{quote_shell(project)} && mix format --check-formatted -- " <>
        Enum.map_join(rels, " ", &quote_shell/1)

    case WorkspaceOps.run_command(copy, command, closed_view: closed?) do
      {:ok, 0, _out} ->
        :formatted

      {:ok, code, out} ->
        cond do
          String.contains?(out, "mix format failed for file:") ->
            {:unknown, ["mix format could not run: #{tail(out)}"]}

          String.contains?(out, @unformatted_marker) ->
            case unformatted_from_output(out, copy, project, files) do
              [] -> {:unknown, ["mix format reported no unformatted files: #{tail(out)}"]}
              listed -> {:unformatted, listed}
            end

          format_error?(out) ->
            {:unknown, ["mix format could not run: #{tail(out)}"]}

          true ->
            {:unknown, ["mix format exited #{code}: #{tail(out)}"]}
        end

      {:error, reason} ->
        {:unknown, ["mix format could not run: #{inspect(reason)}"]}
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
        {:unformatted, files} -> files
        _ -> []
      end)
      |> Enum.uniq()

    unknown =
      results
      |> Enum.flat_map(fn
        {:unknown, reasons} -> List.wrap(reasons)
        _ -> []
      end)
      |> Enum.uniq()

    cond do
      unknown != [] ->
        %{result: "not_known", unformatted: unformatted, reason: Enum.join(unknown, "; ")}

      unformatted != [] ->
        %{result: "not_formatted", unformatted: unformatted, reason: nil}

      true ->
        %{result: "formatted", unformatted: [], reason: nil}
    end
  end

  defp elixir?(file), do: Path.extname(file) in [".ex", ".exs"]

  defp map_get(value, key) when is_map(value),
    do: Map.get(value, key) || Map.get(value, to_string(key))

  defp map_get(_value, _key), do: nil

  defp quote_shell(word), do: "'" <> String.replace(word, "'", "'\\''") <> "'"

  defp tail(out) do
    out |> String.split("\n") |> Enum.take(-8) |> Enum.join("\n") |> String.trim()
  end
end
