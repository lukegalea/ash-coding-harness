# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Execution.ChildEnv do
  @moduledoc """
  One environment for every child process that runs repository or agent code:
  the done-condition's checks (and the landing gate that re-runs them), a task's
  setup and its test command, journeys, workspace commands, the workspace
  daemon pool's serve process and the port-contract client, and the agent's own
  tools (`run`, `shell`, `test`, `diagnostics`, edits).

  ## The environment

  Every profile passes no credentials: no `HARNESS_*` variable (the harness's
  own configuration and keys), and nothing whose name ends in `KEY`, `TOKEN`,
  `SECRET`, `PASSWORD`, `_PASS`, `_PASSWD`, `_PWD` (not `PWD`/`OLDPWD`),
  `_CREDENTIALS` or a data-source suffix (the full list is `credential?/1`),
  or named `SSH_AUTH_SOCK`, and nothing whose value carries
  `scheme://user:password@` — unless the task declared it
  (`Harness.Drive.Task` `env:`).

  Under the strict profile (`Harness.Execution.StrictProfile`) the child gets
  exactly the clean list — `PATH`, `HOME`, `TMPDIR`, `LANG=C.UTF-8` and
  `TERM=dumb` — plus the names the task declared. A closed child view also sets
  `SHELL=/bin/sh`, the shell the view mounts, so Mix and tools that spawn a
  shell through `$SHELL` find it.

  A task names the variables a check really needs (a test database password,
  say) in its `env:` front matter, so they are part of the approved criterion.
  The harness's own variables cannot be declared; a refused name is reported by
  name, never by value.

  ## A separate process view

  Cleaning a child's environment does not stop it reading the parent's
  environment through `/proc/<pid>/environ`, because the child runs as the same
  user. Every child launched by the harness therefore gets its own user, PID
  and proc view (`unshare --user --map-current-user --pid --fork --mount-proc`,
  or `bwrap --unshare-user --unshare-pid --proc` where the host refuses
  `unshare`), through a single `sh` shim on the child's `PATH` that strips
  itself before running the command. The shim is probed once at application
  start (`probe/0`); `isolation/0` reports the result and `Harness.Drive.status/1`
  exposes it as `child_isolation`. When the host allows neither mechanism,
  children run without a process view and the run's status says so; under the
  strict profile the child is refused instead (exit 126 with a clear message).

  A child still runs as the harness's user, so it can read that user's files
  (`~/.ssh`, `~/.config`, a key file); only a separate account or the sandbox
  runner closes that.

  The result is the `:env` option for `System.cmd/3` (and `AshAgentTools.Kit.sh/4`):
  every parent variable not wanted is listed with `nil` (unset), and each wanted
  variable with its value.
  """

  alias Harness.Execution.{ClosedChildView, StrictProfile}

  @credential_suffixes ~w(KEY TOKEN SECRET PASSWORD _PASS _PASSWD _PWD _CREDENTIALS) ++
                         ["_" <> "D" <> "SN"]
  @credential_names ~w(SSH_AUTH_SOCK)
  @credential_value ~r{\A[A-Za-z][A-Za-z0-9+.\-]*://[^/\s@]*:[^/\s@]+@}
  @harness_prefix "HARNESS_"
  @probe_key {__MODULE__, :probe}
  @probe_candidates [
    {"unshare --user --map-current-user --pid",
     [
       "unshare",
       "--user",
       "--map-current-user",
       "--pid",
       "--fork",
       "--mount-proc",
       "--kill-child",
       "/bin/sh",
       "-c",
       "exit 0"
     ]},
    {"bwrap --unshare-user --unshare-pid",
     [
       "bwrap",
       "--dev-bind",
       "/",
       "/",
       "--unshare-user",
       "--unshare-pid",
       "--proc",
       "/proc",
       "--die-with-parent",
       "/bin/sh",
       "-c",
       "exit 0"
     ]}
  ]

  @doc """
  The `:env` option for a child that runs repository or agent code.

  Options:
    * `:allowed` — variable names a task declared (they arrive even when
      credential-shaped, in both profiles)
    * `:extra` — `{name, value}` pairs the caller composes (a verb's `MIX_ENV`,
      ...), overriding anything of the same name
    * `:env` — the parent environment to read (default `System.get_env()`), for
      tests
    * `:closed_view` — record a per-run closed child view (`true` / `:closed`):
      its own user, PID, proc and network namespaces, an allow-list of the
      filesystem, an empty home and temporary directory, no database socket
    * `:worktree` — the workspace worktree the closed view mounts writable
    * `:extra_writable` — harness-owned directories the closed view mounts
      writable (an ExUnit overlay root)
    * `:package_caches` — directories mounted read-only as package caches
  """
  @spec for_child(keyword()) :: [{String.t(), String.t() | nil}]
  def for_child(opts \\ []) do
    unless Keyword.has_key?(opts, :closed_view) do
      raise ArgumentError,
            "ChildEnv.for_child/1 requires closed_view: true | false (or :closed | :open)"
    end

    parent = Keyword.get(opts, :env) || System.get_env()
    allowed = opts |> Keyword.get(:allowed, []) |> List.wrap() |> Enum.filter(&is_binary/1)
    allowed_set = MapSet.new(allowed)
    extra = Keyword.get(opts, :extra, [])
    iso = isolation()

    if Keyword.get(opts, :closed_view) in [true, :closed, "closed"] do
      closed(parent, allowed, extra, opts)
    else
      for_child_open(parent, allowed, allowed_set, extra, iso)
    end
  end

  defp for_child_open(parent, allowed, allowed_set, extra, iso) do
    mode =
      cond do
        iso.available -> :isolated
        StrictProfile.enabled?() -> :refuse
        true -> :plain
      end

    entries =
      if StrictProfile.enabled?() do
        strict(parent, allowed, mode, iso)
      else
        default(parent, allowed_set, mode, iso)
      end

    override(entries, extra)
  end

  defp closed(parent, allowed, extra, opts) do
    worktree = opts[:worktree] && Path.expand(opts[:worktree])

    clean =
      strict_vars(parent, allowed)
      |> Enum.reject(fn {name, _} ->
        name in ["HOME", "TMPDIR", "GIT_OPTIONAL_LOCKS", "SHELL"]
      end)
      |> Kernel.++([
        {"HOME", "/home/ash"},
        {"TMPDIR", "/tmp"},
        {"GIT_OPTIONAL_LOCKS", "0"},
        {"SHELL", "/bin/sh"}
      ])
      |> Kernel.++(
        Enum.reject(ClosedChildView.standard_cache_env(), fn {name, _} ->
          Enum.any?(extra, &(elem(&1, 0) == name))
        end)
      )

    clean =
      cond do
        not ClosedChildView.available?() ->
          reason = ClosedChildView.refusal_reason()

          message =
            "closed child view refused to run: the host cannot provide it (#{reason})"

          dir = shim_dir(:refuse_closed, %{}, %{reason: message})
          put_path(clean, dir)

        is_nil(worktree) ->
          message = "closed child view refused to run: no worktree was given to mount"

          dir = shim_dir(:refuse_closed, %{}, %{reason: message})
          put_path(clean, dir)

        true ->
          case Harness.Execution.WorkspaceGit.resolve(worktree) do
            {:ok, git} ->
              dir =
                shim_dir(:closed, %{}, %{
                  worktree: worktree,
                  git: git,
                  extra_writable: opts[:extra_writable] || [],
                  package_caches: opts[:package_caches]
                })

              put_path(clean, dir)

            {:error, reason} ->
              message =
                "closed child view refused to run: the worktree's git directory does not match the recorded workspace (#{reason})"

              dir = shim_dir(:refuse_closed, %{}, %{reason: message})
              put_path(clean, dir)
          end
      end

    keep = MapSet.new(clean, &elem(&1, 0))
    removals = for {name, _} <- parent, not MapSet.member?(keep, name), do: {name, nil}
    override(removals ++ clean, extra)
  end

  defp put_path(clean, dir) do
    path = path_through_shim(dir, clean_path(clean))

    clean
    |> Enum.reject(fn {name, _} -> name == "PATH" end)
    |> Kernel.++([{"PATH", path}])
  end

  @doc "Whether `name` is one of the harness's own variables (never passed, never declarable)."
  @spec harness_name?(String.t()) :: boolean()
  def harness_name?(name), do: String.starts_with?(name, @harness_prefix)

  @doc """
  Whether `name` or its value names a credential. A name ends in `KEY`, `TOKEN`,
  `SECRET`, `PASSWORD`, `_PASS`, `_PASSWD`, `_PWD`, `_CREDENTIALS` or a data-source
  suffix, or is `SSH_AUTH_SOCK`; a value of the form `scheme://user:password@...` is
  a credential wherever it is named.
  """
  @spec credential?(String.t()) :: boolean()
  def credential?(name) do
    up = String.upcase(name)
    name in @credential_names or Enum.any?(@credential_suffixes, &String.ends_with?(up, &1))
  end

  @doc "Whether `value` carries `scheme://user:password@`."
  @spec credential_value?(String.t() | nil) :: boolean()
  def credential_value?(value) when is_binary(value), do: Regex.match?(@credential_value, value)
  def credential_value?(_value), do: false

  @doc """
  The clean list and the task's declared names as `{name, value}` pairs, without
  the internal shim `PATH` (`for_child/1` adds that): the logical environment a
  strict child runs with.
  """
  @spec strict_vars(map(), [String.t()]) :: [{String.t(), String.t()}]
  def strict_vars(parent \\ System.get_env(), allowed \\ []) do
    clean = [
      {"PATH", parent["PATH"] || ""},
      {"HOME", parent["HOME"] || System.user_home!()},
      {"TMPDIR", parent["TMPDIR"] || "/tmp"},
      {"LANG", "C.UTF-8"},
      {"TERM", "dumb"}
    ]

    declared = for name <- allowed, is_binary(parent[name]), do: {name, parent[name]}
    Enum.uniq_by(clean ++ declared, &elem(&1, 0))
  end

  @doc """
  Probe once whether this host allows a child its own user+PID+proc view and
  cache the answer in `:persistent_term`. The result is a map:
  `%{available: boolean, mechanism: String.t() | nil, reason: String.t() | nil}`.
  """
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

  @doc """
  The isolation status reported on a run: the probe result, or a test's
  `:harness, :child_isolation` override. Never raises.
  """
  @spec isolation() :: map()
  def isolation do
    case Application.get_env(:harness, :child_isolation) do
      %{available: _} = forced -> forced
      _ -> probe()
    end
  end

  defp run_probe do
    outcome =
      Enum.reduce_while(@probe_candidates, [], fn {label, argv}, failures ->
        case run_probe_candidate(argv) do
          :ok ->
            {:halt, {:ok, %{available: true, mechanism: label, reason: nil}}}

          {:error, why} ->
            {:cont, failures ++ ["#{label}: #{why}"]}
        end
      end)

    case outcome do
      {:ok, status} ->
        status

      failures ->
        %{
          available: false,
          mechanism: nil,
          reason: "no user+PID process view: " <> Enum.join(failures, "; ")
        }
    end
  end

  defp run_probe_candidate(argv) do
    try do
      case System.cmd("timeout", ["5" | argv], stderr_to_stdout: true) do
        {_out, 0} -> :ok
        {out, code} -> {:error, "exit #{code}: " <> String.trim(out)}
      end
    rescue
      e -> {:error, Exception.message(e)}
    catch
      kind, reason -> {:error, "#{kind}: #{inspect(reason)}"}
    end
  end

  defp strict(parent, allowed, mode, iso) do
    clean = strict_vars(parent, allowed)

    clean =
      case mode do
        :plain ->
          clean

        mode ->
          dir = shim_dir(mode, iso)
          path = path_through_shim(dir, clean_path(clean))

          clean
          |> Enum.reject(fn {name, _} -> name == "PATH" end)
          |> Kernel.++([{"PATH", path}])
      end

    keep = MapSet.new(clean, &elem(&1, 0))
    removals = for {name, _} <- parent, not MapSet.member?(keep, name), do: {name, nil}
    removals ++ clean
  end

  defp clean_path(clean), do: clean |> Map.new() |> Map.get("PATH", "")

  defp default(parent, allowed_set, mode, iso) do
    removals =
      for {name, value} <- parent,
          not MapSet.member?(allowed_set, name),
          harness_name?(name) or credential?(name) or credential_value?(value),
          do: {name, nil}

    declared =
      for name <- MapSet.to_list(allowed_set), is_binary(parent[name]), do: {name, parent[name]}

    path =
      case mode do
        :plain ->
          []

        mode ->
          dir = shim_dir(mode, iso)

          path =
            case parent["PATH"] do
              nil -> dir
              path -> path_through_shim(dir, path)
            end

          [{"PATH", path}]
      end

    removals ++ declared ++ path
  end

  defp path_through_shim(_dir, path) when path == "", do: path

  defp path_through_shim(dir, path),
    do: dir <> ":" <> String.replace(path, dir <> ":", "")

  defp shim_dir(mode, iso, opts \\ []) do
    base = shim_base()
    {name, exec_line} = shim_spec(mode, iso, opts)
    dir = Path.join(base, name)
    ensure_dir(base)
    ensure_dir(dir)
    script = shim_script(dir, exec_line)
    path = Path.join(dir, "sh")

    unless File.exists?(path) and File.read(path) == {:ok, script} do
      tmp = path <> ".tmp-" <> Integer.to_string(System.unique_integer([:positive]))
      File.write!(tmp, script)
      File.chmod!(tmp, 0o755)
      File.rename!(tmp, path)
    end

    dir
  end

  defp shim_base do
    uid =
      case File.stat("/proc/self") do
        {:ok, %{uid: uid}} -> Integer.to_string(uid)
        _ -> "user"
      end

    Path.join(System.tmp_dir!(), "ash-child-env-" <> uid)
  end

  defp shim_spec(:closed, _iso, opts) do
    opts = if is_map(opts), do: Map.to_list(opts), else: opts
    args = ClosedChildView.mount_args(opts)
    name = "closed-" <> Integer.to_string(:erlang.phash2(args))
    exec_line = "bwrap " <> Enum.map_join(args, " ", &quote_arg/1) <> " --chdir \"$PWD\""
    {name, exec_line}
  end

  defp shim_spec(:refuse_closed, _iso, %{reason: message}) do
    name = "refuse-closed-" <> Integer.to_string(:erlang.phash2(message))
    {name, {:refuse, message}}
  end

  defp shim_spec(:isolated, %{mechanism: mechanism}, _opts) do
    name = "isolated-" <> Integer.to_string(:erlang.phash2(mechanism))

    exec_line =
      case mechanism do
        "unshare" <> _ ->
          "unshare --user --map-current-user --pid --fork --mount-proc --kill-child"

        "bwrap" <> _ ->
          "bwrap --dev-bind / / --unshare-user --unshare-pid --proc /proc --die-with-parent"

        other ->
          raise "unknown child isolation mechanism: #{inspect(other)}"
      end

    {name, exec_line}
  end

  defp shim_spec(:refuse, %{reason: reason}, _opts) do
    reason = reason || "not known"
    name = "refuse-" <> Integer.to_string(:erlang.phash2(reason))

    message =
      "strict profile refused to run: no user+PID process view is available on this host (#{reason})"

    {name, {:refuse, message}}
  end

  defp shim_script(dir, exec_line) do
    quote_dir = "'" <> String.replace(dir, "'", "'\\''") <> "'"

    case exec_line do
      {:refuse, message} ->
        """
        #!/bin/sh
        printf '%s\\n' '#{String.replace(message, "'", "'\\''")}' >&2
        exit 126
        """

      line ->
        """
        #!/bin/sh
        old=$PATH
        PATH=
        old_ifs=$IFS
        IFS=:
        for p in $old; do
          [ "$p" = #{quote_dir} ] && continue
          PATH=${PATH:+$PATH:}$p
        done
        IFS=$old_ifs
        export PATH
        exec /bin/sh -c 'for f in /proc/self/fd/*; do
          case "${f##*/}" in
            0|1|2) ;;
            *) eval "exec ${f##*/}>&-" 2>/dev/null || true ;;
          esac
        done
        exec "$@"' sh #{line} /bin/sh "$@"
        """
    end
  end

  defp quote_arg(word), do: "'" <> String.replace(word, "'", "'\\''") <> "'"

  defp ensure_dir(dir) do
    File.mkdir_p!(dir)

    stat = File.stat!(dir)

    if stat.uid != File.stat!("/proc/self").uid do
      raise "child shim directory #{dir} belongs to another user"
    end

    if Bitwise.band(stat.mode, 0o077) != 0, do: File.chmod!(dir, 0o700)
  end

  defp override(entries, []), do: entries

  defp override(entries, extra) do
    extra_names = MapSet.new(extra, &elem(&1, 0))
    Enum.reject(entries, fn {name, _} -> MapSet.member?(extra_names, name) end) ++ extra
  end
end
