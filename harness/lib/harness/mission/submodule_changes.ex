# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Mission.SubmoduleChanges do
  @moduledoc """
  Detect changes to gitlinks that were recorded in a workspace's base commit.

  A gitlink (mode 160000) records a submodule commit in the superproject. The
  harness does not support landing changes to a submodule: the reviewed tree,
  the committed tree and the checks must name the same tree, and a submodule
  change is not represented by files in the superproject. Running git inside a
  submodule is also untrusted code (its config can name filters), so the state
  is read from the superproject only: the base tree's gitlinks, the index and
  `git status --ignore-submodules=dirty` (which reports a changed submodule
  commit, a deletion or a replacement without entering it).

  `changed/2` returns `{:ok, [%{"path" => path, "op" => op}]}` sorted by path,
  `[]` when every recorded gitlink is untouched, or `{:error, reason}` when
  the state cannot be read.
  """

  alias Harness.Execution.WorkspaceGit

  @refusal "changes to a submodule are not supported"

  @doc "The refusal sentence naming every changed gitlink path."
  @spec message([map()]) :: String.t()
  def message(changes) do
    paths =
      changes
      |> Enum.map(&(&1["path"] || &1[:path]))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.sort()

    @refusal <> ": " <> Enum.join(paths, ", ")
  end

  @doc "Whether `changes` is a non-empty list produced by `changed/2`."
  @spec any?(term()) :: boolean()
  def any?(changes), do: is_list(changes) and changes != []

  @doc """
  The recorded gitlinks that differ from `base` (default `HEAD`), as
  `%{"path", "op"}` rows. An untouched submodule, including one with dirty
  working files but the recorded commit, is not a change.
  """
  @spec changed(String.t(), String.t() | nil) :: {:ok, [map()]} | {:error, term()}
  def changed(worktree, base \\ nil) do
    base_ref = base || "HEAD"

    with {:ok, recorded} <- base_gitlinks(worktree, base_ref) do
      if map_size(recorded) == 0 do
        {:ok, []}
      else
        with {:ok, index} <- index_entries(worktree),
             {:ok, status} <- status_entries(worktree) do
          changed =
            recorded
            |> Enum.flat_map(fn {path, oid} ->
              case difference(worktree, path, oid, index, status) do
                nil -> []
                op -> [%{"path" => path, "op" => op}]
              end
            end)
            |> Enum.sort_by(& &1["path"])

          {:ok, changed}
        end
      end
    end
  end

  defp base_gitlinks(worktree, base_ref) do
    case WorkspaceGit.run(worktree, ["ls-tree", "-r", "-z", base_ref]) do
      {:ok, out} ->
        links =
          out
          |> String.split(<<0>>, trim: true)
          |> Enum.flat_map(fn entry ->
            case String.split(entry, "\t", parts: 2) do
              [meta, path] ->
                case String.split(meta, " ", trim: true) do
                  ["160000", _type, oid] -> [{path, oid}]
                  _ -> []
                end

              _ ->
                []
            end
          end)
          |> Map.new()

        {:ok, links}

      {:error, reason} ->
        {:error, "cannot read the base tree's gitlinks: #{reason}"}
    end
  end

  defp index_entries(worktree) do
    case WorkspaceGit.run(worktree, ["ls-files", "-s", "-z"]) do
      {:ok, out} ->
        entries =
          out
          |> String.split(<<0>>, trim: true)
          |> Enum.reduce(%{}, fn entry, acc ->
            case String.split(entry, "\t", parts: 2) do
              [meta, path] ->
                case String.split(meta, " ", trim: true) do
                  [mode, oid, _stage] -> Map.put(acc, path, {mode, oid})
                  _ -> acc
                end

              _ ->
                acc
            end
          end)

        {:ok, entries}

      {:error, reason} ->
        {:error, "cannot read the index: #{reason}"}
    end
  end

  defp status_entries(worktree) do
    case WorkspaceGit.run(worktree, [
           "status",
           "--porcelain=v1",
           "-z",
           "--untracked-files=all"
         ]) do
      {:ok, out} ->
        {:ok, parse_status(String.split(out, <<0>>, trim: false), MapSet.new())}

      {:error, reason} ->
        {:error, "cannot read git status: #{reason}"}
    end
  end

  defp parse_status([], acc), do: acc
  defp parse_status(["" | rest], acc), do: parse_status(rest, acc)

  defp parse_status([entry | rest], acc) do
    if byte_size(entry) >= 4 do
      code = binary_part(entry, 0, 2)
      path = binary_part(entry, 3, byte_size(entry) - 3)

      {paths, rest} =
        if String.contains?(code, "R") or String.contains?(code, "C") do
          case rest do
            [from | tail] -> {[path, from], tail}
            [] -> {[path], []}
          end
        else
          {[path], rest}
        end

      acc = Enum.reduce(paths, acc, fn p, set -> MapSet.put(set, p) end)
      parse_status(rest, acc)
    else
      parse_status(rest, acc)
    end
  end

  defp difference(worktree, path, oid, index, status) do
    abs = Path.join(worktree, path)
    index_entry = Map.get(index, path)

    cond do
      index_entry != nil and index_entry != {"160000", oid} ->
        "modify"

      not File.exists?(abs) ->
        "delete"

      index_entry == nil ->
        "modify"

      status_changed?(status, path) ->
        "modify"

      not worktree_gitlink?(abs) ->
        "modify"

      true ->
        nil
    end
  end

  defp status_changed?(status, path) do
    Enum.any?(status, fn entry ->
      entry == path or String.starts_with?(entry, path <> "/") or
        String.starts_with?(path, entry <> "/")
    end)
  end

  defp worktree_gitlink?(path) do
    case File.lstat(path) do
      {:ok, %{type: :directory}} -> File.exists?(Path.join(path, ".git"))
      _ -> false
    end
  end
end
