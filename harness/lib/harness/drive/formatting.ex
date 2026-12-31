# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Drive.Formatting do
  @moduledoc """
  Formatting information for a finished run: check the Elixir files the run
  changed with `mix format --check-formatted` and list the ones that are not
  formatted.

  This is information only and never changes a verdict. A formatter that cannot
  run (no Mix project owns the file, a refused child view, a missing executable
  or a format error that is not a formatting difference) is `"not_known"`,
  never `"formatted"`.
  """

  alias Harness.Drive.Diff
  alias Harness.Edit.Validate
  alias Harness.Mission.WorkspaceOps

  @unformatted_marker "The following files are not formatted"
  @check_marker "mix format failed due to --check-formatted"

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
      not is_binary(path) or not is_binary(base) ->
        not_known("the run has no workspace to check")

      true ->
        case Diff.read(path, base, warm_exclude: warm_exclude) do
          {:ok, %{files: files}} ->
            elixir =
              for %{"path" => file, "op" => op} <- files, op != "delete", elixir?(file), do: file

            if elixir == [] do
              not_known("no Elixir files changed")
            else
              results =
                for file <- elixir do
                  case Validate.project_of(path, file) do
                    nil -> {:unknown, file, "no Mix project owns #{file}"}
                    project -> check_file(path, project, file, closed?)
                  end
                end

              summarize(results)
            end

          {:error, reason} ->
            not_known("the changed files could not be read: #{inspect(reason)}")
        end
    end
  end

  defp check_file(root, project, file, closed?) do
    rel = Path.relative_to(file, project)
    command = "cd #{quote_shell(project)} && mix format --check-formatted #{quote_shell(rel)}"

    case WorkspaceOps.run_command(root, command, closed_view: closed?) do
      {:ok, 0, _out} ->
        :formatted

      {:ok, _code, out} ->
        if String.contains?(out, @unformatted_marker) or String.contains?(out, @check_marker) do
          {:unformatted, file}
        else
          {:unknown, file, "mix format could not run for #{file}: #{tail(out)}"}
        end

      {:error, reason} ->
        {:unknown, file, "mix format could not run for #{file}: #{inspect(reason)}"}
    end
  end

  defp summarize(results) do
    unformatted = for {:unformatted, file} <- results, do: file
    unknown = for {:unknown, _file, reason} <- results, do: reason

    cond do
      unformatted != [] ->
        %{result: "not_formatted", unformatted: unformatted, reason: nil}

      Enum.any?(results, &(&1 == :formatted)) and unknown != [] ->
        not_known(Enum.join(unknown, "; "))

      unknown != [] ->
        not_known(Enum.join(unknown, "; "))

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
