# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Mission.SubmoduleChanges do
  @moduledoc """
  Detect changes to gitlinks (submodules) that are not supported by the
  superproject's review and landing.

  A gitlink (mode 160000) records a submodule commit in the superproject. The
  harness does not support landing submodule changes: the reviewed tree, the
  committed tree and the checks must name the same tree. Running git inside a
  submodule is also untrusted code (its config can name filters), so state is
  read from the superproject only: the base tree's gitlinks, the index, the
  candidate tree and `git status --ignore-submodules=dirty` (which reports a
  changed submodule commit, a deletion or a replacement without entering it).

  A gitlink that is in the base and whose index entry still equals the base
  is untouched when the worktree path is:
    * a populated submodule directory (a `.git` entry) with no status change;
    * an empty directory (a linked worktree's uninitialised submodule).
  A symlink, a file, a missing directory, a non-empty directory without `.git`
  (an uninitialised directory that now holds files), a changed submodule commit,
  or any gitlink in the candidate tree/index that is not in the base is a
  change, named by its path.

  `changed/2` returns `{:ok, [%{"path" => path, "op" => op}]}` sorted by path,
  `[]` when everything is untouched, or `{:error, reason}` when state cannot
  be read.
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
  The gitlinks that differ from `base` (default `HEAD`), as `%{"path", "op"}`
  rows. `candidate` is `:compute` (build the candidate tree), `nil` (the
  candidate tree could not be built) or an existing candidate tree id.
  """
  @spec changed(String.t(), String.t() | nil, :compute | nil | String.t()) ::
          {:ok, [map()]} | {:error, term()}
  def changed(worktree, base \\ nil, candidate \\ :compute) do
    base_ref = base || "HEAD"

    with {:ok, recorded} <- base_gitlinks(worktree, base_ref),
         {:ok, index} <- index_entries(worktree),
         {:ok, status} <- status_entries(worktree) do
      {candidate_links, failed_add} = candidate_state(worktree, base_ref, candidate)

      from_base =
        Enum.flat_map(recorded, fn {path, oid} ->
          case difference(worktree, path, oid, index, status) do
            nil -> []
            op -> [%{"path" => path, "op" => op}]
          end
        end)

      new_gitlinks =
        (Map.keys(candidate_links) ++ index_gitlinks(index) ++ failed_add)
        |> Enum.uniq()
        |> Enum.reject(&Map.has_key?(recorded, &1))
        |> Enum.map(&%{"path" => &1, "op" => "modify"})

      nested =
        Enum.flat_map(status, fn raw ->
          path = String.trim_trailing(raw, "/")

          case nested_repo_path(worktree, path, recorded) do
            nil -> []
            rel -> [%{"path" => rel, "op" => "modify"}]
          end
        end)

      changes =
        (from_base ++ new_gitlinks ++ nested)
        |> Enum.reduce(%{}, fn row, acc ->
          Map.put_new(acc, row["path"], row)
        end)
        |> Map.values()
        |> Enum.sort_by(& &1["path"])

      {:ok, changes}
    end
  end

  defp base_gitlinks(worktree, base_ref) do
    case WorkspaceGit.run(worktree, ["ls-tree", "-r", "-z", base_ref]) do
      {:ok, out} ->
        {:ok, gitlinks_in_output(out)}

      {:error, reason} ->
        {:error, "cannot read the base tree's gitlinks: #{reason}"}
    end
  end

  defp candidate_state(worktree, base_ref, candidate) do
    case candidate do
      tree when is_binary(tree) ->
        {gitlinks_in_tree(worktree, tree), []}

      :compute ->
        case Harness.Drive.Diff.candidate_tree(worktree, base_ref) do
          {:ok, tree} -> {gitlinks_in_tree(worktree, tree), []}
          {:error, _} -> {Map.new(), failed_add_paths(worktree)}
        end

      nil ->
        {Map.new(), failed_add_paths(worktree)}
    end
  end

  defp gitlinks_in_tree(worktree, tree) do
    case WorkspaceGit.run(worktree, ["ls-tree", "-r", "-z", tree]) do
      {:ok, out} -> gitlinks_in_output(out)
      {:error, _} -> Map.new()
    end
  end

  defp gitlinks_in_output(out) do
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
  end

  # `git add -A` fails on a nested repository with no commit yet ("does not
  # have a commit checked out"), naming the path. The candidate tree cannot be
  # built then, but the refusal must still name that path.
  defp failed_add_paths(worktree) do
    index = Path.join(System.tmp_dir!(), "submodule-add-index-" <> random_hex(8))
    env = %{"GIT_INDEX_FILE" => index}

    try do
      case WorkspaceGit.run_env(worktree, ["add", "-A"], env) do
        {:error, reason} ->
          Regex.scan(~r/'([^']+)' does not have a commit checked out/, reason)
          |> Enum.map(fn [_, path] -> String.trim_trailing(path, "/") end)

        _ ->
          []
      end
    after
      File.rm(index)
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

  defp index_gitlinks(index) do
    for {path, {mode, _oid}} <- index, mode == "160000", do: path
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

      index_entry == nil ->
        if File.exists?(abs), do: "modify", else: "delete"

      true ->
        worktree_state(abs, path, status)
    end
  end

  defp worktree_state(abs, path, status) do
    case File.lstat(abs) do
      {:ok, %{type: :directory}} ->
        cond do
          File.exists?(Path.join(abs, ".git")) ->
            if status_changed?(status, path), do: "modify", else: nil

          empty_dir?(abs) ->
            # git worktree add leaves a recorded submodule as an empty
            # directory until it is initialised; it is untouched.
            nil

          true ->
            # An uninitialised directory that now holds files is a change,
            # whether or not git status names it.
            "modify"
        end

      {:ok, _other} ->
        "modify"

      {:error, _} ->
        "delete"
    end
  end

  defp empty_dir?(path) do
    case File.ls(path) do
      {:ok, []} -> true
      _ -> false
    end
  end

  defp status_changed?(status, path) do
    Enum.any?(status, fn entry ->
      entry == path or String.starts_with?(entry, path <> "/") or
        String.starts_with?(path, entry <> "/")
    end)
  end

  # A nested git repository that is not a recorded gitlink. Status reports it
  # (normally `?? nested/`); walk up from each status path to find the
  # repository root (a directory holding `.git`), excluding recorded gitlinks.
  defp nested_repo_path(worktree, path, recorded) do
    parts = path |> String.trim("/") |> String.split("/", trim: true)

    if parts == [] do
      nil
    else
      parts
      |> Enum.scan([], fn part, acc -> acc ++ [part] end)
      |> Enum.reverse()
      |> Enum.find_value(fn parts ->
        rel = Enum.join(parts, "/")
        abs = Path.join(worktree, rel)

        if not Map.has_key?(recorded, rel) and File.dir?(abs) and
             File.exists?(Path.join(abs, ".git")),
           do: rel
      end)
    end
  end

  defp random_hex(bytes), do: Base.encode16(:crypto.strong_rand_bytes(bytes), case: :lower)
end
