defmodule Harness.Drive.Diff do
  @moduledoc """
  What a run changed in its worktree since the workspace's base: the files (read through
  `Harness.Mission.Checks.changes/2`, which sees changes a run tried to hide from git), a patch
  of them, and a digest over both. The digest is what a person's acceptance binds
  (`Harness.Drive.decide/3`): it moves when any change moves.
  """

  alias Harness.Mission.Checks

  @doc "The diff of `worktree` since `base` (`nil` for HEAD): `{:ok, %{files:, patch:, digest:}}`."
  @spec read(String.t(), String.t() | nil) :: {:ok, map()} | {:error, :git_unreadable}
  def read(worktree, base) do
    case Checks.changes(worktree, base) do
      nil ->
        {:error, :git_unreadable}

      files ->
        files = Enum.sort_by(files, & &1["path"])
        patch = tracked(worktree, base) <> untracked(worktree)

        digest =
          :sha256
          |> :crypto.hash(Jason.encode!(files) <> <<0>> <> patch)
          |> Base.encode16(case: :lower)

        {:ok, %{files: files, patch: patch, digest: digest}}
    end
  end

  @doc "The changed paths of `files` that no glob of `scope` covers (`*` within a segment, `**` across)."
  @spec outside_scope([map()], [String.t()]) :: [String.t()]
  def outside_scope(files, scope) do
    regexes = Enum.map(scope, &glob/1)

    for %{"path" => path} <- files, not Enum.any?(regexes, &Regex.match?(&1, path)), do: path
  end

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

  defp tracked(worktree, base) do
    git(worktree, ["diff", "--no-ext-diff", "--binary", base || "HEAD", "--"])
  end

  defp untracked(worktree) do
    worktree
    |> git(["ls-files", "--others", "--exclude-standard", "-z"])
    |> String.split(<<0>>, trim: true)
    |> Enum.sort()
    |> Enum.map_join(fn path ->
      git(worktree, ["diff", "--no-ext-diff", "--binary", "--no-index", "--", "/dev/null", path])
    end)
  end

  defp git(worktree, args) do
    case System.cmd("git", ["-C", worktree] ++ args, stderr_to_stdout: true) do
      {out, code} when code in [0, 1] -> out
      {_out, _code} -> ""
    end
  rescue
    _ -> ""
  end
end
