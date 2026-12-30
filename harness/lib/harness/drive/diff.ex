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
  @spec read(String.t(), String.t() | nil) :: {:ok, map()} | {:error, :git_unreadable}
  def read(worktree, base) do
    case Checks.changes(worktree, base) do
      nil ->
        {:error, :git_unreadable}

      files ->
        files = Enum.sort_by(files, & &1["path"])

        with {:ok, candidate} <- worktree_tree(worktree),
             {:ok, base_tree} <- tree_of(worktree, base || "HEAD"),
             {:ok, patch} <- tree_patch(worktree, base_tree, candidate) do
          digest =
            :sha256
            |> :crypto.hash(Jason.encode!(files) <> <<0>> <> patch)
            |> Base.encode16(case: :lower)

          {:ok, %{files: files, patch: patch, digest: digest}}
        else
          {:error, reason} = error ->
            IO.warn("the diff could not be read from trees: " <> reason)
            error
        end
    end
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
  defp worktree_tree(worktree) do
    index = Path.join(System.tmp_dir!(), "diff-index-" <> random_hex(8))
    env = %{"GIT_INDEX_FILE" => index}

    with {:ok, _} <- git_env(worktree, env, ["read-tree", "HEAD"]),
         {:ok, _} <- git_env(worktree, env, ["add", "-A"]),
         tree = git_env_out(worktree, env, ["write-tree"]) do
      File.rm(index)
      tree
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

  defp git_env(worktree, env, args) do
    case System.cmd("git", ["-C", worktree | args], env: env, stderr_to_stdout: true) do
      {_, 0} -> {:ok, nil}
      {out, _} -> {:error, String.trim(out)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp git_env_out(worktree, env, args) do
    case System.cmd("git", ["-C", worktree | args], env: env, stderr_to_stdout: true) do
      {out, 0} -> {:ok, String.trim(out)}
      {out, _} -> {:error, String.trim(out)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp git_out(worktree, args) do
    case System.cmd("git", ["-C", worktree | args], stderr_to_stdout: true) do
      {out, 0} -> {:ok, String.trim(out)}
      {out, _} -> {:error, String.trim(out)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp random_hex(bytes), do: Base.encode16(:crypto.strong_rand_bytes(bytes), case: :lower)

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
