defmodule Harness.Drive.Diff do
  @moduledoc """
  What a run changed in its worktree since the workspace's base: the files (read through
  `Harness.Mission.Checks.changes/2`, which sees changes a run tried to hide from git), a patch
  of them, and a digest over both. The digest is what a person's acceptance binds
  (`Harness.Drive.decide/3`): it moves when any change moves.
  """

  alias Harness.Mission.Checks

  @doc """
  The diff of `worktree` since `base` (`nil` for HEAD): `{:ok, %{files:, patch:, digest:}}`.

  The digest is computed **from trees**: the worktree's current state is written to a tree
  through a temporary index, and the patch is `diff-tree --no-renames --binary` between the
  base tree and it. Trees are order-stable and rename-blind, so the digest is identical
  before and after the change is committed (the same rule the sandbox candidate commit
  uses), a rename reads as delete plus add consistently, and a path with spaces or
  non-ASCII characters cannot be lost to git's quoting — the patch is the whole tree diff,
  never a per-file lookup by a quoted name.
  """
  @spec read(String.t(), String.t() | nil, keyword()) :: {:ok, map()} | {:error, term()}
  def read(worktree, base, opts \\ []) do
    # The file list comes from the SAME tree diff as the patch: one source, so
    # the list cannot change shape when the change is committed (a rename read
    # as rename before and delete-plus-add after was the landing re-test's
    # finding 3, and a quoted non-ASCII name the finding 1). Tamper entries —
    # the changes a run tried to hide from git — are Checks' synthetic rows and
    # stay in the digest; test-runner caches are excluded by the same rule the
    # worktree footprint applies.
    base_ref = if base in [nil, :no_base], do: "HEAD", else: base
    candidate_result = candidate_tree(worktree, base)

    sub_changes =
      case Harness.Mission.SubmoduleChanges.changed(
             worktree,
             base_ref,
             case candidate_result do
               {:ok, tree} -> tree
               {:error, _} -> nil
             end
           ) do
        {:ok, changes} -> changes
        {:error, _} -> []
      end

    if match?({:error, _}, candidate_result) and sub_changes == [] do
      {:error, reason} = candidate_result
      IO.warn("the diff could not be read from trees: " <> reason_text(reason))
      {:error, reason}
    else
      with {:ok, base_tree} <- tree_of(worktree, base_ref) do
        case candidate_result do
          {:ok, candidate} ->
            with {:ok, patch} <- tree_patch(worktree, base_tree, candidate),
                 {:ok, entries} <- tree_entries(worktree, base_tree, candidate) do
              result(worktree, entries, sub_changes, patch, candidate, base_tree, opts)
            end

          {:error, _reason} ->
            # The candidate tree cannot be built (for example a nested
            # repository with no commit yet), but the submodule change must
            # still be named in the diff.
            result(worktree, [], sub_changes, "", nil, base_tree, opts)
        end
      else
        {:error, reason} = error ->
          IO.warn("the diff could not be read from trees: " <> reason_text(reason))
          error
      end
    end
  end

  defp result(worktree, entries, sub_changes, patch, candidate, base_tree, opts) do
    files =
      entries
      |> Enum.map(fn {path, op} -> %{"path" => path, "op" => op} end)
      |> then(fn rows ->
        Map.new(rows, fn row -> {row["path"], row["op"]} end)
        |> then(fn map ->
          Enum.reduce(sub_changes, map, fn change, acc ->
            Map.put_new(acc, change["path"], change["op"])
          end)
        end)
        |> Enum.sort()
        |> Enum.map(fn {path, op} -> %{"path" => path, "op" => op} end)
      end)
      |> Enum.concat(Checks.tamper_entries(worktree, opts))
      |> Enum.sort_by(& &1["path"])

    patch = patch <> submodule_patch(sub_changes)

    digest =
      :sha256
      |> :crypto.hash(Jason.encode!(files) <> <<0>> <> patch)
      |> Base.encode16(case: :lower)

    {:ok, %{files: files, patch: patch, digest: digest, tree: candidate, base_tree: base_tree}}
  end

  defp submodule_patch([]), do: ""

  defp submodule_patch(changes) do
    Enum.map_join(changes, "", fn %{"path" => path} ->
      "diff --git a/#{path} b/#{path}\nchanges to a submodule are not supported: #{path}\n"
    end)
  end

  @doc "The changed paths of `files` that no glob of `scope` covers (`*` within a segment, `**` across)."
  @spec outside_scope([map()], [String.t()]) :: [String.t()]
  def outside_scope(files, scope) do
    regexes = Enum.map(scope, &glob/1)

    for %{"path" => path} <- files, not Enum.any?(regexes, &Regex.match?(&1, path)), do: path
  end

  # The worktree's full state as a tree: a temporary index (`GIT_INDEX_FILE`), `add -A`
  # (the worktree's content, gitignored files out), `write-tree`. The agent's own index
  # is untouched. `core.quotePath=false` keeps git's patch text readable for names with
  # non-ASCII characters; `-z` reads keep raw paths everywhere.
  # The candidate tree. Starts from a COPY of the agent's own index when there
  # is one, so a file the agent force-added at an ignored path (staged but not
  # committed) is in the reviewed diff instead of refusing at land (landing
  # review, point 14); falls back to HEAD's tree when the index is unreadable.
  # The test-runner caches (Checks.cache_pathspecs/0) are removed from the
  # cached entries, so they are never in the tree, the patch, the list or the
  # digest — they are never committed either (Checkout.commit_all).
  @doc """
  The worktree's candidate tree for `base` (nil for HEAD): the tree `read/2`'s
  digest and patch cover, built on a private index — a copy of the agent's own
  index when there is one, plus `add -A`, with test-runner caches not in the
  base tree removed. ONE function for both the reviewed diff and the sandbox
  candidate commit, so the tree the sandbox tests is the tree that lands.
  """
  @spec candidate_tree(String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, :git_unreadable}
  def candidate_tree(worktree, base \\ nil) do
    base_ref = if base == :no_base, do: :no_base, else: base || "HEAD"

    case worktree_tree(worktree, base_ref) do
      {:ok, tree} -> {:ok, String.trim(tree)}
      _ -> {:error, :git_unreadable}
    end
  end

  defp worktree_tree(worktree, base_ref) do
    index = Path.join(System.tmp_dir!(), "diff-index-" <> random_hex(8))
    env = %{"GIT_INDEX_FILE" => index}

    copied =
      case git_out(worktree, ["rev-parse", "--git-path", "index"]) do
        {:ok, path} ->
          source = Path.expand(String.trim(path), worktree)
          File.exists?(source) and File.cp(source, index) == :ok

        _ ->
          false
      end

    base =
      if copied, do: {:ok, nil}, else: git_env(worktree, env, ["read-tree", "HEAD"])

    with {:ok, _} <- base,
         {:ok, add_args} <- Harness.Execution.WorkspaceGit.add_all_args(worktree),
         {:ok, _} <- git_env(worktree, env, add_args),
         :ok <- drop_new_caches(worktree, env, base_ref),
         tree = git_env_out(worktree, env, ["write-tree"]) do
      File.rm(index)
      tree
    else
      _ ->
        File.rm(index)
        nil
    end
  end

  # Cache paths that are NOT already in the base tree are dropped from the
  # candidate index: a fixture the repository tracks under a cache name (a
  # __pycache__/fixture.txt, a legacy .pyc) stays exactly as tracked, and only
  # the caches the run itself produced are kept out (landing review, D).
  defp drop_new_caches(worktree, env, base_ref) do
    base_tree =
      if base_ref == :no_base,
        do: {:ok, ""},
        else: git_out(worktree, ["ls-tree", "-r", "-z", "--name-only", base_ref])

    with {:ok, tracked} <- base_tree,
         {:ok, listed} <-
           git_env_out(worktree, env, ["ls-files", "-z", "--" | Checks.cache_pathspecs()]) do
      base = tracked |> String.split("\0", trim: true) |> MapSet.new()

      drop =
        listed
        |> String.split("\0", trim: true)
        |> Checks.new_cache_paths(base)

      case drop do
        [] ->
          :ok

        paths ->
          case git_env(worktree, env, ["rm", "--cached", "--ignore-unmatch", "-q", "--" | paths]) do
            {:ok, _} -> :ok
            {:error, reason} -> {:error, reason}
          end
      end
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp tree_of(worktree, commit) do
    case git_out(worktree, ["rev-parse", commit <> "^{tree}"]) do
      {:ok, tree} -> {:ok, tree}
      {:error, reason} -> {:error, "cannot read the base tree of " <> commit <> ": " <> reason}
    end
  end

  defp tree_patch(worktree, base_tree, candidate_tree) do
    args = [
      "-c",
      "core.quotePath=false",
      "diff-tree",
      "-r",
      "--no-renames",
      "--binary",
      base_tree,
      candidate_tree
    ]

    case git_out(worktree, args) do
      {:ok, patch} -> {:ok, patch}
      {:error, reason} -> {:error, "cannot diff the trees: " <> reason}
    end
  end

  # The same diff as the patch, as name-status pairs over NUL-separated raw
  # paths: the file list the digest and the scope check read, identical before
  # and after the change is committed.
  defp tree_entries(worktree, base_tree, candidate_tree) do
    args = [
      "-c",
      "core.quotePath=false",
      "diff-tree",
      "-r",
      "--no-renames",
      "--name-status",
      "-z",
      base_tree,
      candidate_tree
    ]

    case git_out(worktree, args) do
      {:ok, out} -> parse_name_status(String.split(out, "\0", trim: true), [])
      {:error, reason} -> {:error, "cannot list the tree diff's paths: " <> reason}
    end
  end

  defp parse_name_status([], acc), do: {:ok, Enum.reverse(acc)}

  defp parse_name_status([code, path | rest], acc) do
    op =
      case String.first(code) do
        "A" -> "add"
        "D" -> "delete"
        _ -> "modify"
      end

    parse_name_status(rest, [{path, op} | acc])
  end

  defp parse_name_status(_tokens, _acc), do: {:error, "git's -z name-status output is malformed"}

  defp git_env(worktree, env, args) do
    case Harness.Execution.WorkspaceGit.run_env(worktree, args, env) do
      {:ok, _} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end

  defp git_env_out(worktree, env, args) do
    case Harness.Execution.WorkspaceGit.run_env(worktree, args, env) do
      {:ok, out} -> {:ok, String.trim(out)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp git_out(worktree, args) do
    case Harness.Execution.WorkspaceGit.run(worktree, args) do
      {:ok, out} -> {:ok, String.trim(out)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp random_hex(bytes), do: Base.encode16(:crypto.strong_rand_bytes(bytes), case: :lower)

  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(reason), do: inspect(reason)

  defp glob(pattern) do
    source =
      pattern
      |> String.graphemes()
      |> glob_source([])

    Regex.compile!("\\A" <> source <> "\\z")
  end

  defp glob_source(["*", "*", "/" | rest], acc), do: glob_source(rest, ["(?:.*/)?" | acc])
  defp glob_source(["*", "*" | rest], acc), do: glob_source(rest, [".*" | acc])
  defp glob_source(["*" | rest], acc), do: glob_source(rest, ["[^/]*" | acc])
  defp glob_source([c | rest], acc), do: glob_source(rest, [Regex.escape(c) | acc])
  defp glob_source([], acc), do: acc |> Enum.reverse() |> Enum.join()
end
