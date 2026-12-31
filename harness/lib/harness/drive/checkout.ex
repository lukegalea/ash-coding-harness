defmodule Harness.Drive.Checkout do
  @moduledoc """
  A task's own checkout of a repository: a git worktree on a new branch `harness/<key>`, cut from a
  commit of the repository the task names. The repository's own branches and working tree are never
  touched; the worktree lives under `HARNESS_DRIVE_WORKTREES` (default
  `~/.local/share/ash-coding-harness/worktrees`), outside the repository.

  Unlike `Harness.Mission.WorkspaceOps.create_worktree/3`, which makes the harness's own worktree
  (vendor links, a compile), this makes a plain one: whatever the repository is.
  """

  @branch_prefix "harness/"

  @doc "The directory worktrees are made under."
  @spec root() :: String.t()
  def root do
    System.get_env("HARNESS_DRIVE_WORKTREES") ||
      Path.join([System.user_home!(), ".local", "share", "ash-coding-harness", "worktrees"])
  end

  @doc "The branch prefix of a task's checkout."
  @spec branch_prefix() :: String.t()
  def branch_prefix, do: @branch_prefix

  @doc "A name for a task that no earlier task (in this VM or an earlier one) has."
  @spec new_key() :: String.t()
  def new_key, do: "t" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)

  @doc """
  Make the checkout of `repo` (a path to the repository's top level) for task `key`, cut from `base`
  (a commit-ish; default `HEAD`). `{:ok, %{path:, base:, branch:}}` with `base` the commit's sha, or
  `{:error, reason}` with nothing left behind.
  """
  @spec create(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def create(repo, key, opts \\ []) do
    repo = Path.expand(repo)
    dir = Path.join(root(), key)
    branch = @branch_prefix <> key

    with :ok <- top_level(repo),
         {:ok, sha} <- commit(repo, Keyword.get(opts, :base, "HEAD")),
         :ok <- File.mkdir_p(root()) |> mkdir_result(),
         {:ok, _} <- git(repo, ["worktree", "add", "-b", branch, dir, sha]) do
      _ = Harness.Execution.WorkspaceGit.remember(dir)
      {:ok, %{path: dir, base: sha, branch: branch}}
    end
  end

  defp mkdir_result(:ok), do: :ok

  defp mkdir_result({:error, reason}),
    do: {:error, "cannot make #{root()}: #{:file.format_error(reason)}"}

  defp top_level(repo) do
    case git(repo, ["rev-parse", "--show-toplevel"]) do
      {:ok, out} ->
        if Path.expand(String.trim(out)) == repo,
          do: :ok,
          else: {:error, "#{repo} is not the top level of a git repository"}

      {:error, _} ->
        if File.dir?(repo),
          do: {:error, "#{repo} is not the top level of a git repository"},
          else: {:error, "#{repo} is not a git repository"}
    end
  end

  defp commit(repo, ref) do
    case git(repo, ["rev-parse", "--verify", "--quiet", ref <> "^{commit}"]) do
      {:ok, out} -> {:ok, String.trim(out)}
      {:error, _} -> {:error, "#{ref} is not a commit of #{repo}"}
    end
  end

  @doc """
  Commit what the task changed in `path` to its branch: `{:ok, sha}`, or `{:ok, nil}` when nothing
  changed. The commit is the task's (author `Ash Coding Harness`); the repository's own branches are
  not involved.
  """
  @spec commit_all(String.t(), String.t(), String.t()) ::
          {:ok, String.t() | nil} | {:error, String.t()}
  def commit_all(path, message, base_ref) do
    with :ok <- no_submodule_changes(path, base_ref),
         {:ok, base} <- tracked_at(path, base_ref),
         {:ok, add_args} <- Harness.Execution.WorkspaceGit.add_all_args(path),
         {:ok, _} <- git(path, add_args),
         :ok <- drop_new_caches(path, base),
         {:ok, status} <- git(path, ["status", "--porcelain", "--untracked-files=all"]) do
      visible =
        status
        |> String.split("\n", trim: true)
        |> Enum.reject(fn line ->
          Harness.Mission.Checks.cache_untracked?(
            String.slice(line, 0, 2),
            String.slice(line, 3..-1//1)
          )
        end)

      if visible == [] do
        {:ok, nil}
      else
        with {:ok, _} <-
               git(path, committer_args() ++ ["commit", "-q", "-m", message]),
             {:ok, sha} <- git(path, ["rev-parse", "HEAD"]) do
          {:ok, String.trim(sha)}
        end
      end
    end
  end

  defp no_submodule_changes(path, base_ref) do
    case Harness.Mission.SubmoduleChanges.changed(path, base_ref) do
      {:ok, []} ->
        :ok

      {:ok, changes} ->
        {:error, Harness.Mission.SubmoduleChanges.message(changes)}

      {:error, reason} ->
        {:error, "could not check submodule changes: #{inspect(reason)}"}
    end
  end

  defp tracked_at(path, base_ref) do
    case git(path, ["ls-tree", "-r", "-z", "--name-only", base_ref]) do
      {:ok, out} -> {:ok, out |> String.split("\0", trim: true) |> MapSet.new()}
      {:error, reason} -> {:error, reason}
    end
  end

  # Only cache paths that are not already tracked in the base tree are
  # dropped — the same rule the candidate tree applies (Checks.new_cache_paths):
  # why the base is the workspace's base commit, not HEAD, is that the agent's
  # own commits are in HEAD (landing review, point 11 again).
  defp drop_new_caches(path, base) do
    with {:ok, listed} <-
           git(path, ["ls-files", "-z", "--"] ++ Harness.Mission.Checks.cache_pathspecs()) do
      drop =
        listed |> String.split("\0", trim: true) |> Harness.Mission.Checks.new_cache_paths(base)

      case drop do
        [] ->
          :ok

        paths ->
          case git(path, ["rm", "--cached", "--ignore-unmatch", "-q", "--" | paths]) do
            {:ok, _} -> :ok
            {:error, reason} -> {:error, reason}
          end
      end
    end
  end

  @doc """
  The committer identity every git command that writes a commit must carry:
  the harness makes its commits on hosts that have no git user configured, so
  the identity is passed with `-c` (the accept commit and the landing rebase
  both use this one list).
  """
  @spec committer_args() :: [String.t()]
  def committer_args do
    ["-c", "user.name=Ash Coding Harness", "-c", "user.email=harness@localhost"]
  end

  @doc """
  `git status --porcelain` of the checkout at `path`, limited to `pathspec` when one is given:
  `{:ok, ""}` when git sees nothing changed or untracked there.
  """
  @spec status(String.t(), String.t() | nil) :: {:ok, String.t()} | {:error, String.t()}
  def status(path, pathspec) do
    args = ["status", "--porcelain", "--untracked-files=all"]
    args = if pathspec, do: args ++ ["--", pathspec], else: args

    with {:ok, out} <- git(path, args), do: {:ok, String.trim(out)}
  end

  @doc """
  Remove the checkout at `path`, staged data included. Its branch is deleted unless it holds a commit past `base` (an
  accepted task's work), which is kept for the person to merge. `{:ok, :kept | :deleted}`.
  """
  @spec release(String.t(), String.t(), String.t()) ::
          {:ok, :kept | :deleted} | {:error, String.t()}
  def release(path, branch, base) do
    with {:ok, common} <- git(path, ["rev-parse", "--path-format=absolute", "--git-common-dir"]),
         repo = common |> String.trim() |> Path.dirname(),
         {:ok, ahead} <- git(repo, ["rev-list", "--count", base <> ".." <> branch]),
         # A task's staged data is read-only (`Harness.Drive.Data`); git cannot remove it so.
         :ok <- Harness.Drive.Data.writable!(path),
         {:ok, _} <- git(repo, ["worktree", "remove", "--force", path]) do
      if String.trim(ahead) == "0" do
        git(repo, ["branch", "-D", branch])
        {:ok, :deleted}
      else
        {:ok, :kept}
      end
    end
  end

  @doc "Run git in `dir` and trim its stdout. `{:ok, out}` on exit 0, `{:error, out}` otherwise."
  @spec git(String.t(), [String.t()]) :: {:ok, String.t()} | {:error, String.t()}
  def git(dir, args), do: Harness.Execution.WorkspaceGit.run(dir, args)
end
