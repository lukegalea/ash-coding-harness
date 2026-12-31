# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Execution.ClosedChildView do
  @moduledoc """
  The closed child view: a per-run setting that gives every child process of a
  run its own user, PID, proc and network namespaces, no database socket, an
  empty home and temporary directory, and an allow-list of the filesystem
  instead of the host's whole root.

  The setting is recorded with the run (`_harness_child_view`): off by
  default, on under the strict profile (`HARNESS_STRICT_PROFILE=1`), or when
  the host sets `HARNESS_CLOSED_CHILD_VIEW=1` (or the app env
  `:harness, :closed_child_view`). There is no fallback to the open view: if
  the host cannot provide the closed view the run is refused, and a child
  asked for it exits 126 with the reason.
  """

  alias Harness.Execution.StrictProfile

  @setting "_harness_child_view"
  @probe_key {__MODULE__, :probe}
  @system_dirs ["/usr", "/etc", "/opt", "/nix"]

  @doc "The run variable carrying the setting."
  def setting, do: @setting

  @doc "Whether the host sets the closed view as the default (strict profile or explicit setting)."
  @spec enabled_default?() :: boolean()
  def enabled_default? do
    StrictProfile.enabled?() or Application.get_env(:harness, :closed_child_view, false) == true
  end

  @doc "Record the setting with a run's variables; an explicit value is kept."
  @spec record(map()) :: map()
  def record(variables) when is_map(variables) do
    Map.put_new(variables, @setting, if(enabled_default?(), do: "closed", else: "open"))
  end

  def record(variables), do: record(variables || %{})

  @doc "The view recorded on a run (`\"closed\"` or `\"open\"`)."
  @spec view(map() | nil) :: String.t()
  def view(%{variables: variables}) when is_map(variables), do: view_for_variables(variables)
  def view(_), do: "open"

  def view_for_variables(variables) when is_map(variables) do
    case Map.get(variables, @setting) do
      "closed" -> "closed"
      _ -> "open"
    end
  end

  def view_for_variables(_), do: "open"

  @doc "The view for a run id; a missing run is refused closed rather than silently open."
  @spec view_for_run_id(String.t() | nil) :: String.t()
  def view_for_run_id(nil), do: "open"

  def view_for_run_id(run_id) when is_binary(run_id) do
    try do
      case Ash.get(Harness.Execution.Run, run_id, authorize?: false) do
        {:ok, run} -> view(run)
        _ -> "open"
      end
    rescue
      _ -> "closed"
    catch
      _, _ -> "closed"
    end
  end

  @doc "Whether a run (or map of variables) is under the closed view."
  def closed?(%{variables: _} = run), do: view(run) == "closed"
  def closed?(variables) when is_map(variables), do: view_for_variables(variables) == "closed"
  def closed?(_), do: false

  @doc "The current closed-view availability, from the cached probe or a test override."
  @spec availability() :: map()
  def availability do
    case Application.get_env(:harness, :closed_child_view_probe) do
      %{available: _} = forced ->
        forced

      _ ->
        case :persistent_term.get(@probe_key, nil) do
          %{available: _} = probed -> probed
          _ -> probe()
        end
    end
  end

  @doc "Whether this host can provide the closed view."
  def available?, do: availability().available == true

  @doc "Why the closed view is unavailable, for a refusal message."
  def refusal_reason do
    availability().reason || "the host did not report a reason"
  end

  @doc "Probe the closed view once and cache the answer in `:persistent_term`."
  @spec probe(boolean()) :: map()
  def probe(force \\ false) do
    if not force and is_map(:persistent_term.get(@probe_key, nil)) do
      :persistent_term.get(@probe_key)
    else
      result = run_probe()
      :persistent_term.put(@probe_key, result)
      result
    end
  end

  defp run_probe do
    dir = Path.join(System.tmp_dir!(), "ash-closed-probe-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    try do
      args = mount_args(worktree: dir) ++ ["--chdir", dir, "/bin/sh", "-c", "exit 0"]

      case System.cmd("timeout", ["15", "bwrap" | args], stderr_to_stdout: true) do
        {_out, 0} ->
          %{available: true, mechanism: "bwrap --unshare-net (allow-list)", reason: nil}

        {out, code} ->
          %{
            available: false,
            mechanism: nil,
            reason: "closed child view probe exited #{code}: #{String.trim(out)}"
          }
      end
    rescue
      e -> %{available: false, mechanism: nil, reason: Exception.message(e)}
    catch
      kind, reason -> %{available: false, mechanism: nil, reason: "#{kind}: #{inspect(reason)}"}
    after
      File.rm_rf(dir)
    end
  end

  @doc """
  The bwrap mount arguments for the closed view: system directories and the
  toolchain read-only, the worktree and declared extra directories writable,
  package caches and a link's shared git store read-only, an empty home and
  `/tmp`, its own proc and dev, and no network.
  """
  @spec mount_args(keyword()) :: [String.t()]
  def mount_args(opts) do
    worktree = opts |> Keyword.get(:worktree) |> expand_existing()

    extra_writable =
      opts |> Keyword.get(:extra_writable, []) |> List.wrap() |> Enum.map(&Path.expand/1)

    caches =
      case Keyword.get(opts, :package_caches) do
        nil -> cache_dirs()
        value -> value
      end
      |> List.wrap()
      |> Enum.map(&Path.expand/1)

    base = [
      "--unshare-user",
      "--unshare-pid",
      "--unshare-net",
      "--die-with-parent",
      "--proc",
      "/proc",
      "--dev",
      "/dev"
    ]

    system = system_mount_args()
    path = path_mount_args()
    home = ["--tmpfs", "/home/ash", "--tmpfs", "/tmp"]

    standard_cache_mounts =
      case standard_caches() do
        [] ->
          []

        caches ->
          ["--dir", "/cache"] ++
            Enum.flat_map(caches, fn %{host: host, mount: mount} ->
              ["--ro-bind", host, mount]
            end)
      end

    worktree_mounts =
      if worktree do
        ["--bind", worktree, worktree] ++ git_mount_args(worktree)
      else
        []
      end

    extras =
      for path <- extra_writable ++ caches, File.exists?(path) do
        if path in extra_writable, do: ["--bind", path, path], else: ["--ro-bind", path, path]
      end
      |> List.flatten()

    base ++
      system ++
      path ++
      toolchain_root_mounts() ++ home ++ worktree_mounts ++ extras ++ standard_cache_mounts
  end

  # Erlang and Elixir installs outside the system directories (for example a
  # version manager under the runner's home) need their whole install root,
  # not only the `bin` directory on PATH: the BEAM finds its standard library
  # and Elixir's lib relative to the executable.
  defp toolchain_root_mounts do
    for exe <- ["erl", "elixir", "mix"],
        path = System.find_executable(exe),
        is_binary(path),
        root = toolchain_root(resolve_links(path)),
        is_binary(root),
        root not in ["/", System.user_home!()],
        not covered_by_system?(root) do
      ["--ro-bind", root, root]
    end
    |> Enum.uniq()
    |> List.flatten()
  end

  defp resolve_links(path, depth \\ 0)
  defp resolve_links(path, depth) when depth > 8, do: path

  defp resolve_links(path, depth) do
    case File.read_link(path) do
      {:ok, target} ->
        resolve_links(Path.expand(target, Path.dirname(path)), depth + 1)

      _ ->
        path
    end
  end

  defp toolchain_root(real) do
    real
    |> Path.dirname()
    |> ancestors(5)
    |> Enum.find(fn dir ->
      File.dir?(Path.join(dir, "lib")) or
        Enum.any?(File.ls(dir) |> then(&(&1 || [])), &String.starts_with?(&1, "erts-"))
    end)
  end

  defp ancestors(_dir, 0), do: []
  defp ancestors("/", _n), do: []

  defp ancestors(dir, n) do
    parent = Path.dirname(dir)
    if parent == dir, do: [], else: [parent | ancestors(parent, n - 1)]
  end

  defp covered_by_system?(path) do
    Enum.any?(["/usr", "/etc", "/opt", "/nix"], fn prefix ->
      path == prefix or String.starts_with?(path, prefix <> "/")
    end)
  end

  defp expand_existing(nil), do: nil

  defp expand_existing(path) when is_binary(path) do
    path = Path.expand(path)
    if File.dir?(path), do: path, else: nil
  end

  # System directories and the standard root symlinks. A path that is a real
  # directory is mounted read-only; a symlink is recreated as a symlink.
  defp system_mount_args do
    dirs =
      @system_dirs
      |> Enum.filter(&File.exists?/1)
      |> Enum.flat_map(fn path ->
        case File.lstat(path) do
          {:ok, %{type: :symlink}} ->
            case File.read_link(path) do
              {:ok, target} -> ["--symlink", target, path]
              _ -> ["--ro-bind", path, path]
            end

          _ ->
            ["--ro-bind", path, path]
        end
      end)

    links =
      for path <- ["/bin", "/sbin", "/lib", "/lib64"],
          File.exists?(path) do
        case File.read_link(path) do
          {:ok, target} -> ["--symlink", target, path]
          _ -> ["--ro-bind", path, path]
        end
      end

    List.flatten(dirs ++ links)
  end

  # The toolchain needs the directories on PATH. Only the directories themselves
  # are mounted, read-only; the rest of the home directory stays out of reach.
  defp path_mount_args do
    System.get_env("PATH", "")
    |> String.split(":", trim: true)
    |> Enum.uniq()
    |> Enum.flat_map(fn dir ->
      dir = Path.expand(dir)

      cond do
        not File.dir?(dir) -> []
        String.starts_with?(dir, "/usr/") -> []
        String.starts_with?(dir, "/nix/") -> []
        String.starts_with?(dir, "/etc/") -> []
        String.starts_with?(dir, "/opt/") -> []
        dir == "/bin" or dir == "/sbin" or dir == "/lib" or dir == "/lib64" -> []
        String.starts_with?(dir, "/tmp/") -> []
        true -> ["--ro-bind", dir, dir]
      end
    end)
  end

  # A linked worktree's gitdir is inside the repository's shared .git directory:
  # the shared store is read-only, and the worktree's own gitdir stays writable
  # for its index and HEAD.
  defp git_mount_args(worktree) do
    git_path = Path.join(worktree, ".git")

    cond do
      File.regular?(git_path) ->
        with {:ok, text} <- File.read(git_path),
             [dir] <- Regex.run(~r/^gitdir:\s*(.+)$/m, text, capture: :all_but_first) do
          gitdir = Path.expand(String.trim(dir), worktree)
          common = common_git_dir(gitdir)

          common_args =
            if File.dir?(common) and common != gitdir,
              do: ["--ro-bind", common, common],
              else: []

          gitdir_args = if File.dir?(gitdir), do: ["--bind", gitdir, gitdir], else: []
          common_args ++ gitdir_args
        else
          _ -> []
        end

      File.dir?(git_path) ->
        ["--ro-bind", git_path, git_path]

      true ->
        []
    end
  end

  defp common_git_dir(gitdir) do
    commondir = Path.join(gitdir, "commondir")

    case File.read(commondir) do
      {:ok, text} -> Path.expand(String.trim(text), gitdir)
      _ -> gitdir
    end
  end

  @doc """
  The standard Mix/Hex package caches, mounted read-only outside the empty home:
  `~/.mix` (the Hex archive) at `/cache/mix` with `MIX_HOME`, and `~/.hex` at
  `/cache/hex` with `HEX_HOME`.
  """
  def standard_caches do
    home = System.user_home!()

    [
      %{host: Path.join(home, ".mix"), mount: "/cache/mix", env: "MIX_HOME"},
      %{host: Path.join(home, ".hex"), mount: "/cache/hex", env: "HEX_HOME"}
    ]
    |> Enum.filter(&File.dir?(&1.host))
  end

  @doc "The environment names the standard caches set inside the closed view."
  def standard_cache_env do
    for %{mount: mount, env: name} <- standard_caches(), do: {name, mount}
  end

  @doc "Package cache directories mounted read-only in the closed view."
  def cache_dirs do
    case Application.get_env(:harness, :closed_child_view_caches, []) do
      list when is_list(list) -> list
      other -> List.wrap(other)
    end
  end

  @doc "Database-like task env names, which the closed view refuses because it provides no database."
  def db_env_names(names) do
    ~r/\A(DATABASE_URL|DATABASE_HOST|DB_URL|DB_HOST|PGHOST|PGPORT|PGUSER|PGPASSWORD|POSTGRES_|MYSQL_|REDIS_)/i
    |> then(fn pattern ->
      Enum.filter(List.wrap(names), &(is_binary(&1) and Regex.match?(pattern, &1)))
    end)
  end
end
