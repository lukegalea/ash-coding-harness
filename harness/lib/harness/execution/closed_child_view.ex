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
  `:harness, :closed_child_view`). With `HARNESS_CLOSED_CHILD_VIEW=required` a
  run asking explicitly for the open view is refused. There is no fallback to
  the open view: if the host cannot provide the closed view the run is refused,
  and a child asked for it exits 126 with the reason.
  """

  alias Harness.Execution.StrictProfile

  @setting "_harness_child_view"
  @probe_key {__MODULE__, :probe}
  @system_dirs ["/usr", "/etc", "/opt"]

  @doc "The run variable carrying the setting."
  def setting, do: @setting

  @doc "Whether the host requires the closed view and refuses an explicit open view."
  @spec required?() :: boolean()
  def required? do
    Application.get_env(:harness, :closed_child_view, false) in ["required", :required]
  end

  @doc "Whether the host sets the closed view as the default (strict profile or explicit setting)."
  @spec enabled_default?() :: boolean()
  def enabled_default? do
    StrictProfile.enabled?() or enabled?()
  end

  defp enabled? do
    case Application.get_env(:harness, :closed_child_view, false) do
      true -> true
      value -> value in ["required", :required]
    end
  end

  @doc "Record the setting with a run's variables; when required it is always closed."
  @spec record(map()) :: map()
  def record(variables) when is_map(variables) do
    if required?() do
      Map.put(variables, @setting, "closed")
    else
      Map.put_new(variables, @setting, if(enabled_default?(), do: "closed", else: "open"))
    end
  end

  def record(variables), do: record(variables || %{})

  @doc """
  The view recorded on a run (`"closed"` or `"open"`); required means closed even without
  variables. A child run takes its parent's and root run's recorded settings: if any of
  them is closed, or any of them cannot be read, the answer is closed.
  """
  @spec view(map() | nil) :: String.t()
  def view(%{id: id, variables: _} = run) when is_binary(id),
    do: view_run(run, MapSet.new([id]))

  def view(%{variables: variables}), do: view_for_variables(variables)
  def view(_), do: if(required?(), do: "closed", else: "open")

  def view_for_variables(variables) when is_map(variables) do
    if required?() do
      "closed"
    else
      case Map.get(variables, @setting) do
        "closed" -> "closed"
        _ -> "open"
      end
    end
  end

  def view_for_variables(_), do: if(required?(), do: "closed", else: "open")

  @doc """
  The view for a run id; a missing run, or a parent or root that cannot be read, is refused
  closed rather than silently open.
  """
  @spec view_for_run_id(String.t() | nil) :: String.t()
  def view_for_run_id(run_id) when is_binary(run_id) do
    case load_run(run_id) do
      {:ok, run} -> view_run(run, MapSet.new([run_id]))
      :error -> "closed"
    end
  end

  def view_for_run_id(_other), do: "closed"

  defp view_run(run, seen) do
    case view_for_variables(Map.get(run, :variables)) do
      "closed" -> "closed"
      "open" -> view_related(run, seen)
    end
  end

  defp view_related(run, seen) do
    run_id = Map.get(run, :id)

    [Map.get(run, :parent_run_id), Map.get(run, :root_run_id)]
    |> Enum.filter(&is_binary/1)
    |> Enum.reject(&(&1 == run_id))
    |> Enum.uniq()
    |> Enum.reduce_while("open", fn id, _acc ->
      cond do
        MapSet.member?(seen, id) ->
          {:halt, "closed"}

        true ->
          case load_run(id) do
            {:ok, other} ->
              case view_run(other, MapSet.put(seen, id)) do
                "closed" -> {:halt, "closed"}
                _ -> {:cont, "open"}
              end

            :error ->
              {:halt, "closed"}
          end
      end
    end)
  end

  defp load_run(run_id) do
    try do
      case Ash.get(Harness.Execution.Run, run_id, authorize?: false) do
        {:ok, run} -> {:ok, run}
        _ -> :error
      end
    rescue
      _ -> :error
    catch
      _, _ -> :error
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
          dirs =
            ["--dir", "/cache"] ++
              Enum.flat_map(caches, fn %{mount: mount} -> ["--dir", mount] end) ++
              if(Enum.any?(caches, &(&1.mount == "/cache/mix")),
                do: ["--dir", "/cache/mix/elixir"],
                else: []
              )

          binds =
            Enum.flat_map(standard_cache_binds(), fn %{host: host, mount: mount} ->
              ["--ro-bind", host, mount]
            end)

          dirs ++ binds
      end

    worktree_mounts =
      if worktree do
        ["--bind", worktree, worktree] ++ git_mounts(opts[:git], worktree)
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
        not String.starts_with?(Path.basename(root), "."),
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
    parent = real |> Path.dirname() |> Path.dirname()

    if String.starts_with?(Path.basename(parent), "erts-"),
      do: Path.dirname(parent),
      else: parent
  end

  defp covered_by_system?(path) do
    Enum.any?(["/usr", "/etc", "/opt", "/nix/store"], fn prefix ->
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
      (@system_dirs ++ ["/nix/store"])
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

  # The toolchain needs the directories on PATH. Only the resolved directory
  # itself is mounted read-only at its PATH path; the rest of the home
  # directory stays out of reach, and /nix is not mounted whole.
  defp path_mount_args do
    System.get_env("PATH", "")
    |> String.split(":", trim: true)
    |> Enum.uniq()
    |> Enum.flat_map(fn dir ->
      dir = Path.expand(dir)
      source = resolve_links(dir)

      cond do
        not File.dir?(source) -> []
        String.starts_with?(dir, "/usr/") -> []
        String.starts_with?(dir, "/nix/store") -> []
        String.starts_with?(dir, "/etc/") -> []
        String.starts_with?(dir, "/opt/") -> []
        dir == "/bin" or dir == "/sbin" or dir == "/lib" or dir == "/lib64" -> []
        String.starts_with?(dir, "/tmp/") -> []
        true -> ["--ro-bind", source, dir]
      end
    end)
  end

  # The git directories come from the workspace record (verified against the
  # worktree by WorkspaceGit.resolve/1), never from the worktree's mutable .git
  # or commondir. Both the shared directory and the worktree's .git are mounted
  # read-only.
  defp git_mounts(nil, _worktree), do: []

  defp git_mounts(%{git_dir: git_dir, common_git_dir: common}, worktree) do
    git_path = Path.join(worktree, ".git")

    common_args = ["--ro-bind", common, common]

    gitdir_args =
      if Path.expand(git_dir) != Path.expand(common),
        do: ["--ro-bind", git_dir, git_dir],
        else: []

    gitfile_args =
      if File.regular?(git_path),
        do: ["--ro-bind", git_path, git_path],
        else: ["--ro-bind", git_dir, git_path]

    common_args ++ gitdir_args ++ gitfile_args
  end

  @doc "The host Mix home (`MIX_HOME` when set, else `~/.mix`)."
  @spec mix_home() :: String.t()
  def mix_home do
    case System.get_env("MIX_HOME") do
      dir when is_binary(dir) and dir != "" -> Path.expand(dir)
      _ -> Path.join(System.user_home!(), ".mix")
    end
  end

  @doc "The host Hex home (`HEX_HOME` when set, else `~/.hex`)."
  @spec hex_home() :: String.t()
  def hex_home do
    case System.get_env("HEX_HOME") do
      dir when is_binary(dir) and dir != "" -> Path.expand(dir)
      _ -> Path.join(System.user_home!(), ".hex")
    end
  end

  @doc "The Elixir/OTP directory name Mix uses for its local Rebar3."
  @spec mix_toolchain_key() :: String.t()
  def mix_toolchain_key do
    [major, minor | _] = String.split(System.version(), ".")
    otp = System.otp_release() |> String.split(".") |> hd()
    "#{major}-#{minor}-otp-#{otp}"
  end

  @doc "The host Rebar3 for the exact Elixir/OTP, and its path inside the view."
  @spec rebar3() :: {:ok, String.t(), String.t()} | :error
  def rebar3 do
    key = mix_toolchain_key()
    host = Path.join([mix_home(), "elixir", key, "rebar3"])

    if executable?(host),
      do: {:ok, host, "/cache/mix/elixir/#{key}/rebar3"},
      else: :error
  end

  @doc "The host's Hex archive, if installed in the Mix home."
  @spec hex_archive() :: String.t() | nil
  def hex_archive do
    patterns = [
      Path.join([mix_home(), "archives", "hex-*", "hex-*", "ebin", "hex.app"]),
      Path.join([mix_home(), "archives", "hex-*", "ebin", "hex.app"])
    ]

    Enum.find_value(patterns, fn pattern ->
      case Path.wildcard(pattern) do
        [path | _] -> path
        [] -> nil
      end
    end)
  end

  @doc """
  What the closed view lacks before Mix can run offline: Rebar 3 for the exact
  Elixir/OTP version, and the Hex archive. Empty when both are available.
  """
  @spec package_toolchain_problems() :: [String.t()]
  def package_toolchain_problems do
    key = mix_toolchain_key()
    expected = Path.join([mix_home(), "elixir", key, "rebar3"])

    rebar =
      case rebar3() do
        {:ok, _, _} ->
          []

        :error ->
          [
            "Rebar 3 for Elixir #{System.version()} / OTP #{System.otp_release()} is missing " <>
              "(expected #{expected}); install it on the host with: mix local.rebar --force"
          ]
      end

    hex =
      if hex_archive() do
        []
      else
        [
          "Hex is missing from #{Path.join(mix_home(), "archives")}; " <>
            "install it on the host with: mix local.hex --force"
        ]
      end

    rebar ++ hex
  end

  @doc """
  The standard Mix/Hex homes: the host's Mix home at `/cache/mix` with
  `MIX_HOME`, and its Hex home at `/cache/hex` with `HEX_HOME`.
  """
  def standard_caches do
    [
      %{host: mix_home(), mount: "/cache/mix", env: "MIX_HOME"},
      %{host: hex_home(), mount: "/cache/hex", env: "HEX_HOME"}
    ]
    |> Enum.filter(&File.dir?(&1.host))
  end

  @doc """
  The exact host paths mounted read-only for Mix and Hex. Only what offline
  Mix needs is allowed: the Mix archives and the exact Elixir/OTP toolchain
  directory (Rebar3), and from the Hex home the package cache and the registry
  cache file. `hex.config` and everything else in either home stay hidden.
  """
  @spec standard_cache_binds() :: [%{host: String.t(), mount: String.t()}]
  def standard_cache_binds do
    mix = mix_home()
    key = mix_toolchain_key()

    mix_binds =
      for {relative, mount} <- [
            {"archives", "/cache/mix/archives"},
            {Path.join(["elixir", key]), "/cache/mix/elixir/#{key}"}
          ],
          host = Path.join(mix, relative),
          File.exists?(host),
          do: %{host: host, mount: mount}

    hex = hex_home()

    hex_binds =
      for {relative, mount} <- [
            {"packages", "/cache/hex/packages"},
            {"cache.bin", "/cache/hex/cache.bin"},
            {"cache.ets", "/cache/hex/cache.ets"}
          ],
          host = Path.join(hex, relative),
          File.exists?(host),
          do: %{host: host, mount: mount}

    mix_binds ++ hex_binds
  end

  @doc "The environment names the standard caches set inside the closed view."
  def standard_cache_env do
    base = for %{mount: mount, env: name} <- standard_caches(), do: {name, mount}

    case rebar3() do
      {:ok, _host, mount} -> base ++ [{"MIX_REBAR3", mount}]
      :error -> base
    end
  end

  defp executable?(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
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
