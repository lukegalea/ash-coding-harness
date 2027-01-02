# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Execution.WorkspaceGit do
  @moduledoc """
  The one way the harness runs git against a mission worktree.

  A workspace records its git dir and common git dir when the harness makes
  it. Host-side git calls use those recorded paths, never the worktree's
  mutable `.git` or `commondir` files, and refuse when either no longer
  matches the record. Git runs with the repository's fsmonitor, hooks and
  external diff disabled and optional locks off.
  """

  require Ash.Query

  alias Harness.Mission.Workspace

  @cache_prefix {__MODULE__, :record}
  @git_options [
    "-c",
    "core.fsmonitor=false",
    "-c",
    "core.useBuiltinFSMonitor=false",
    "-c",
    "core.hooksPath=/dev/null",
    "-c",
    "core.pager=cat"
  ]

  @doc """
  Run trusted git to record a worktree's absolute git dir and common git dir.
  Called only when the harness has just made the workspace.
  """
  @spec record_attributes(String.t()) :: {:ok, map()} | {:error, String.t()}
  def record_attributes(path) do
    path = Path.expand(path)

    with {:ok, git_dir} <- rev_parse(path, "--git-dir"),
         {:ok, common} <- rev_parse(path, "--git-common-dir") do
      {:ok,
       %{
         git_dir: Path.expand(String.trim(git_dir)),
         common_git_dir: Path.expand(String.trim(common))
       }}
    end
  end

  defp rev_parse(path, flag) do
    case System.cmd(
           "git",
           [
             "-C",
             path,
             "rev-parse",
             "--path-format=absolute",
             flag
           ],
           stderr_to_stdout: true
         ) do
      {out, 0} -> {:ok, out}
      {out, _} -> {:error, "cannot record the workspace's git directory: #{String.trim(out)}"}
    end
  rescue
    e -> {:error, "cannot record the workspace's git directory: #{Exception.message(e)}"}
  end

  @doc "Record a trusted just-created worktree in the in-VM registry."
  @spec remember(String.t()) :: :ok | {:error, String.t()}
  def remember(path) do
    path = Path.expand(path)

    with {:ok, attrs} <- record_attributes(path) do
      :persistent_term.put({@cache_prefix, path}, attrs)
      :ok
    end
  end

  @doc "Forget a temporary worktree's registry entry."
  def forget(path), do: :persistent_term.erase({@cache_prefix, Path.expand(path)})

  @doc """
  Resolve the recorded git directories for `path`, checking that its `.git`
  and `commondir` still match the record. A main checkout without a record is
  accepted only when `.git` is a real directory; a linked worktree without a
  record is refused.
  """
  @spec resolve(String.t() | map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def resolve(path, opts \\ [])

  def resolve(%{path: path, git_dir: git_dir, common_git_dir: common}, _opts)
      when is_binary(git_dir) and is_binary(common) do
    verify(path, git_dir, common)
  end

  def resolve(%{worktree: worktree, git_dir: git_dir, common_git_dir: common} = record, _opts) do
    if is_binary(git_dir) and is_binary(common) do
      verify(worktree || record[:path], git_dir, common)
    else
      resolve(worktree || record[:path], [])
    end
  end

  def resolve(%{path: path}, opts) when is_binary(path), do: resolve(path, opts)

  def resolve(path, opts) when is_binary(path) do
    path = Path.expand(path)

    case Keyword.get(opts, :workspace) do
      %{path: workspace_path, git_dir: git_dir, common_git_dir: common}
      when is_binary(git_dir) and is_binary(common) ->
        verify(workspace_path, git_dir, common)

      _ ->
        do_resolve(path)
    end
  end

  def resolve(other, _opts), do: {:error, "not a workspace path: #{inspect(other)}"}

  defp do_resolve(path) do
    case cached(path) || from_workspace_row(path) do
      %{git_dir: git_dir, common_git_dir: common} ->
        verify(path, git_dir, common)

      nil ->
        if git_dir_path?(path), do: git_dir_record(path), else: main_checkout(path)
    end
  end

  defp git_dir_path?(path) do
    real_dir?(path) and File.regular?(Path.join(path, "HEAD")) and
      File.dir?(Path.join(path, "objects"))
  end

  defp git_dir_record(path) do
    {:ok, %{mode: :git_dir, worktree: nil, git_dir: path, common_git_dir: path}}
  end

  defp cached(path), do: :persistent_term.get({@cache_prefix, path}, nil)

  defp from_workspace_row(path) do
    try do
      Workspace
      |> Ash.Query.filter(path == ^path)
      |> Ash.read_one(authorize?: false)
      |> case do
        {:ok, %{git_dir: git_dir, common_git_dir: common}}
        when is_binary(git_dir) and is_binary(common) ->
          attrs = %{git_dir: git_dir, common_git_dir: common}
          :persistent_term.put({@cache_prefix, path}, attrs)
          attrs

        _ ->
          nil
      end
    rescue
      _ -> nil
    catch
      _, _ -> nil
    end
  end

  # A raw main checkout (tests and host repositories) has a real .git
  # directory. A linked worktree has a .git file and must be recorded.
  defp main_checkout(path) do
    git_path = Path.join(path, ".git")

    case File.lstat(git_path) do
      {:ok, %{type: :directory}} ->
        verify(path, git_path, git_path)

      {:ok, %{type: :regular}} ->
        {:error,
         "the worktree has no recorded git directory; this workspace was made before recorded git directories and must be made again"}

      _ ->
        {:error, "#{path} is not a git checkout"}
    end
  end

  defp verify(path, git_dir, common) do
    path = Path.expand(path)
    git_dir = Path.expand(git_dir)
    common = Path.expand(common)
    git_path = Path.join(path, ".git")

    cond do
      git_dir != common ->
        with {:ok, %{type: :regular}} <- File.lstat(git_path),
             {:ok, text} <- File.read(git_path),
             {:ok, target} <- gitdir_link(text),
             true <- Path.expand(target, path) == git_dir,
             true <- real_dir?(git_dir),
             true <- real_dir?(common),
             {:ok, common_text} <- File.read(Path.join(git_dir, "commondir")),
             true <- Path.expand(String.trim(common_text), git_dir) == common do
          {:ok, %{mode: :worktree, worktree: path, git_dir: git_dir, common_git_dir: common}}
        else
          _ -> {:error, "the worktree's .git or commondir differs from the recorded workspace"}
        end

      true ->
        with {:ok, %{type: :directory}} <- File.lstat(git_path),
             true <- Path.expand(git_path) == git_dir,
             true <- real_dir?(git_dir),
             true <- commondir_matches?(git_dir, common) do
          {:ok, %{mode: :worktree, worktree: path, git_dir: git_dir, common_git_dir: common}}
        else
          _ -> {:error, "the worktree's .git differs from the recorded workspace"}
        end
    end
  end

  defp gitdir_link(text) do
    case Regex.run(~r/^gitdir:\s*(.+)$/m, text, capture: :all_but_first) do
      [dir] -> {:ok, String.trim(dir)}
      _ -> :error
    end
  end

  defp commondir_matches?(git_dir, common) do
    case File.read(Path.join(git_dir, "commondir")) do
      {:ok, text} -> Path.expand(String.trim(text), git_dir) == common
      {:error, _} -> true
    end
  end

  defp real_dir?(dir) do
    match?({:ok, %{type: :directory}}, File.lstat(dir))
  end

  @doc """
  Arguments for `git add` staging the worktree without entering gitlink
  submodules. `git add -A` runs git inside a submodule when one is dirty; the
  gitlink paths are excluded explicitly instead.
  """
  @spec add_all_args(String.t() | map()) :: {:ok, [String.t()]} | {:error, String.t()}
  def add_all_args(path) do
    with {:ok, out} <- run(path, ["ls-files", "-s", "-z"]) do
      links =
        out
        |> String.split(<<0>>, trim: true)
        |> Enum.flat_map(fn entry ->
          case String.split(entry, "\t", parts: 2) do
            [meta, file] ->
              case String.split(meta, " ", trim: true) do
                ["160000" | _] -> [file]
                _ -> []
              end

            _ ->
              []
          end
        end)

      args =
        if links == [] do
          ["add", "-A"]
        else
          ["add", "-A", "--", "."] ++ Enum.map(links, &(":(exclude,literal)" <> &1))
        end

      {:ok, args}
    end
  end

  @doc "Run git against `path` (a worktree or a recorded git dir); `{:ok, out}` or `{:error, out}`."
  @spec run(String.t() | map(), [String.t()], keyword()) ::
          {:ok, String.t()} | {:error, String.t()}
  def run(path, args, opts \\ []) do
    case run_cmd(path, args, opts) do
      {out, 0} -> {:ok, out}
      {:error, reason} -> {:error, reason}
      {out, _} -> {:error, String.trim(out)}
    end
  end

  @doc "Run git against `path` with extra environment variables."
  @spec run_env(String.t() | map(), [String.t()], map() | [{String.t(), String.t() | nil}]) ::
          {:ok, String.t()} | {:error, String.t()}
  def run_env(path, args, env) do
    case run_cmd(path, args, env: env) do
      {:error, reason} -> {:error, reason}
      {out, 0} -> {:ok, out}
      {out, _} -> {:error, String.trim(out)}
    end
  end

  @doc "Run git against `path` and return `{output, exit_code}`; a refusal is `{:error, reason}`."
  @spec run_cmd(String.t() | map(), [String.t()], keyword()) ::
          {String.t(), integer()} | {:error, String.t()}
  def run_cmd(path, args, opts \\ []) do
    with {:ok, record} <- resolve(path, opts) do
      {out, code} =
        System.cmd("git", git_argv(record, args),
          env: git_env(opts[:env]),
          stderr_to_stdout: true
        )

      {out, code}
    else
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc """
  A shell command prefix for git against `path`, verified now against the
  record. Used only where a host-side check runs several git commands in one
  shell; the prefix pins --git-dir and --work-tree and disables hooks and
  fsmonitor.
  """
  @spec command_prefix(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def command_prefix(path) do
    with {:ok, %{mode: mode, git_dir: git_dir} = record} <- resolve(path) do
      extra =
        if mode == :worktree, do: ["--work-tree", Path.expand(path)], else: []

      line =
        (["git", "--git-dir", git_dir] ++ extra ++ @git_options)
        |> Enum.map_join(" ", &shell_quote/1)

      {:ok, line}
    end
  end

  @doc "The recorded common git directory of a workspace, as a git-only record."
  @spec common_record(String.t() | map()) :: {:ok, map()} | {:error, String.t()}
  def common_record(path) do
    with {:ok, %{common_git_dir: common} = record} <- resolve(path) do
      if real_dir?(common) do
        {:ok,
         %{
           mode: :git_dir,
           worktree: nil,
           git_dir: common,
           common_git_dir: common,
           workspace_path: record.worktree
         }}
      else
        {:error, "the recorded common git directory is not a directory"}
      end
    end
  end

  def run_common(path, args, opts \\ []) do
    with {:ok, record} <- common_record(path) do
      case System.cmd("git", git_argv(record, args),
             env: git_env(opts[:env]),
             stderr_to_stdout: true
           ) do
        {out, 0} -> {:ok, out}
        {out, _} -> {:error, String.trim(out)}
      end
    end
  end

  defp git_argv(%{mode: :git_dir, git_dir: git_dir}, args) do
    ["--git-dir", git_dir] ++ @git_options ++ guarded_args(args)
  end

  defp git_argv(%{mode: :worktree, git_dir: git_dir, worktree: worktree}, args) do
    ["--git-dir", git_dir, "--work-tree", worktree] ++ @git_options ++ guarded_args(args)
  end

  # The command line wins over repository config and .gitmodules: a child
  # cannot make git enter a submodule (and run its filters) by writing
  # .gitmodules, and a repository's diff.external or textconv driver never
  # runs on the host.
  defp guarded_args(["status" | rest]),
    do: ["status", "--ignore-submodules=dirty" | rest]

  defp guarded_args(["diff" | rest]),
    do: ["diff", "--ignore-submodules=dirty", "--no-ext-diff", "--no-textconv" | rest]

  defp guarded_args(["diff-index" | rest]),
    do: ["diff-index", "--ignore-submodules=dirty", "--no-ext-diff", "--no-textconv" | rest]

  defp guarded_args(["diff-files" | rest]),
    do: ["diff-files", "--ignore-submodules=dirty", "--no-ext-diff", "--no-textconv" | rest]

  defp guarded_args(args), do: args

  defp git_env(extra) do
    base = [
      {"GIT_DIR", nil},
      {"GIT_WORK_TREE", nil},
      {"GIT_CONFIG_GLOBAL", "/dev/null"},
      {"GIT_CONFIG_NOSYSTEM", "1"},
      {"GIT_OPTIONAL_LOCKS", "0"},
      {"GIT_TERMINAL_PROMPT", "0"}
    ]

    extra = if is_map(extra), do: Map.to_list(extra), else: List.wrap(extra || [])
    base ++ extra
  end

  defp shell_quote(word), do: "'" <> String.replace(word, "'", "'\\''") <> "'"
end
