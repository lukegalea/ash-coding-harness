defmodule Harness.Mission.WorkspaceOps do
  @moduledoc """
  The filesystem/git side effects of `Harness.Mission.Workspace` actions.

  A workspace is a git worktree of the PROJECT checkout (the harness repo
  for self-host): a dedicated branch `ws/<mission_key>-<n>`, a `vendor/`
  whose three clones are absolute symlinks back to the main checkout (the
  tracked `PINS.md` stays in place, so the worktree diff stays clean),
  `harness/deps` symlinked the same way (untracked, so a fresh worktree
  would otherwise re-fetch every dep from hex), and a per-workspace
  database for `mix test`.

  Everything here is `System.cmd` — plain shell work,
  deliberately outside the Ash action bodies (actions call into this
  module from their `changes` block; the governance effect is declared
  on the action).
  """
  alias Harness.Daemons.Pool

  # Every vendor the harness mix.exs takes by `path:` (vendor/PINS.md):
  # a worktree missing one cannot resolve its deps.
  @clones ["ash_agent", "ash_agent_tools", "ash_judgments", "ash_acceptance"]

  # --- worktree lifecycle -------------------------------------------------

  @doc """
  Creates the worktree: `git worktree add -b ws-<name> <dir> <base>` where
  `<name>` is the worktree dir's basename, symlinks the vendor clones
  from the main checkout, and compiles inside it. `project_root` is the
  main checkout; `worktree_dir` the intended worktree path.
  Returns `{:ok, worktree_path, compile_tail}`.
  """
  def create_worktree(project_root, worktree_dir, base) do
    branch = "ws-" <> Path.basename(worktree_dir)

    with :ok <- check_vendor_root(project_root),
         :ok <- git(project_root, ["worktree", "add", "-b", branch, worktree_dir, base]),
         :ok <- vendor_symlinks(project_root, worktree_dir),
         :ok <- deps_symlink(project_root, worktree_dir),
         {:ok, out} <-
           shell(
             Path.join(worktree_dir, "harness"),
             "mix deps.get --quiet && mix compile",
             build_ms()
           ) do
      # No `| tail` inside the command: a pipe would make the exit status
      # the pipe's (always 0), masking a failed compile. `shell/3` keeps the
      # real exit code and we trim the log tail here.
      _ = Harness.Execution.WorkspaceGit.remember(worktree_dir)
      {:ok, worktree_dir, tail_lines(out, 5)}
    end
  end

  @doc "Removes the worktree (force) and drops its database."
  def teardown(worktree_path, _project_root, db_name) do
    worktree_parent = Path.dirname(worktree_path)

    Pool.stop_for(worktree_path)

    Harness.Execution.WorkspaceGit.run_common(worktree_path, [
      "worktree",
      "remove",
      "--force",
      worktree_path
    ])

    # `worktree remove` keeps the branch; delete it (create_worktree named
    # it `ws-<basename>`), or every acceptance/pool run leaks one.
    Harness.Execution.WorkspaceGit.run_common(worktree_path, [
      "branch",
      "-D",
      "ws-" <> Path.basename(worktree_path)
    ])

    _ = worktree_parent
    Harness.Execution.WorkspaceGit.forget(worktree_path)

    if db_name in [nil, ""] do
      :ok
    else
      # The name is interpolated into SQL; a mission-derived name may hold
      # hyphens or quotes, so quote it as an identifier.
      quoted = "\"" <> String.replace(db_name, "\"", "\"\"") <> "\""

      System.cmd("psql", [
        "-h",
        db_host(),
        "-p",
        db_port(),
        "-d",
        "postgres",
        "-c",
        "DROP DATABASE IF EXISTS #{quoted};"
      ])
    end
  end

  # Fail fast on a wrong root argument: without `<root>/vendor` the symlinks
  # below would dangle and mix would report "missing dependency" six steps
  # later (the run-12 failure mode).
  defp check_vendor_root(project_root) do
    if File.dir?(Path.join(project_root, "vendor")) do
      :ok
    else
      {:error, {:no_vendor_in_project_root, project_root}}
    end
  end

  # `File.ln` is a HARD link (directories cannot be hard-linked — it would
  # fail with `:eperm`); the vendor clones must be symlinks, hence `ln_s`.
  defp vendor_symlinks(project_root, worktree_dir) do
    vendor_main = Path.join(project_root, "vendor")
    vendor_ws = Path.join(worktree_dir, "vendor")

    result =
      Enum.reduce_while(@clones, :ok, fn clone, acc ->
        link_src = Path.join(vendor_main, clone)
        link_dst = Path.join(vendor_ws, clone)

        if File.dir?(link_dst) do
          File.rmdir(link_dst)
        end

        if File.exists?(link_dst) do
          File.rm(link_dst)
        end

        case File.ln_s(link_src, link_dst) do
          :ok -> {:cont, acc}
          {:error, reason} -> {:halt, {:error, {:vendor_symlink, clone, reason}}}
        end
      end)

    case result do
      :ok -> :ok
      {:error, _} = err -> err
    end
  end

  # --- deps ---------------------------------------------------------------

  @doc """
  Symlinks `<project_root>/harness/deps` into `<worktree_dir>/harness/deps`
  when the main checkout has one, mirroring the vendor links. `deps/` is
  untracked, so a fresh worktree starts without it and `mix deps.get` would
  otherwise re-fetch every dep from hex — a network round-trip that
  hard-fails in sandboxes with no route out. With the symlink, `deps.get` verifies
  against the identical lock file and reports "Unchanged" with no fetch,
  and `mix compile` reads the dep sources read-only (build artifacts land
  in the worktree's own `_build`).

  A main checkout without `harness/deps` (fresh clone, nothing built yet)
  is left alone so hex fetches as usual. Returns `:ok` or `{:error, _}`.
  """
  def deps_symlink(project_root, worktree_dir) do
    deps_main = Path.join([project_root, "harness", "deps"])
    harness_ws = Path.join(worktree_dir, "harness")
    deps_ws = Path.join(harness_ws, "deps")

    if not File.dir?(deps_main) do
      :ok
    else
      with :ok <- clear_entry(deps_ws),
           :ok <- File.mkdir_p(harness_ws),
           :ok <- File.ln_s(deps_main, deps_ws) do
        :ok
      else
        {:error, reason} -> {:error, {:deps_symlink, reason}}
      end
    end
  end

  # A worktree left behind by a failed attempt may hold a real `deps/`
  # directory with a partial fetch; it is fully derived from the lock file,
  # so it is safe to drop.
  defp clear_entry(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} ->
        # `File.rm_rf/1` returns `{:ok, [deleted paths]}` for a directory,
        # not a bare `:ok`.
        case File.rm_rf(path) do
          {:ok, _paths} -> :ok
          other -> other
        end

      {:ok, _} ->
        File.rm(path)

      {:error, reason} ->
        if reason == :enoent do
          :ok
        else
          {:error, reason}
        end
    end
  end

  # --- reads --------------------------------------------------------------

  @doc "Read one file of the worktree. Path-traversal-guarded."
  def read_file(worktree_path, path) do
    # `Path.expand` normalizes `..` lexically; `Path.absname` only makes a
    # relative path absolute and LEAVES `..` in place, so the prefix check
    # below would let `../../../etc/passwd` through.
    base = Path.expand(worktree_path)
    resolved = Path.expand(path, worktree_path)

    if inside?(base, resolved) do
      File.read(resolved)
    else
      {:error, :outside_workspace}
    end
  end

  defp inside?(base, resolved) do
    resolved == base or String.starts_with?(resolved, base <> "/")
  end

  @walk_skip ~w(.git deps _build node_modules vendor .elixir_ls .expert)
  @walk_limit 20_000

  @doc """
  The worktree's files under a path prefix, as sorted relative paths.

  In a git checkout this is `git ls-files -co --exclude-standard` (tracked
  plus untracked-but-not-ignored, minus files deleted on disk), with the
  prefix's directory pushed down as a pathspec, so `deps/`, `_build/` and
  the `vendor/` symlinks are never walked. Measurements show the
  old full-tree `stat` walk at 110-224 s per call on the Windows bind mount.

  Outside git it falls back to a bounded walk (at most #{@walk_limit}
  entries) that skips #{Enum.join(@walk_skip, ", ")} and never follows a
  symlink.
  """
  def list_files(worktree_path, prefix) do
    base = Path.expand(worktree_path)
    prefix = prefix || ""

    files =
      case git_ls_files(base, prefix) do
        {:ok, files} -> files
        :not_git -> walk(base, prefix)
      end

    files
    |> Enum.filter(&String.starts_with?(&1, prefix))
    |> Enum.sort()
  end

  # The pathspec is the prefix's directory part: a prefix may end mid-name
  # ("lib/harness/no"), which a pathspec would not match as written.
  defp git_ls_files(base, prefix) do
    spec =
      cond do
        prefix == "" -> []
        String.ends_with?(prefix, "/") -> [prefix]
        Path.dirname(prefix) == "." -> []
        true -> [Path.dirname(prefix)]
      end

    with {:ok, listed} <- git_lines(base, ["ls-files", "-co", "--exclude-standard", "--" | spec]),
         {:ok, deleted} <- git_lines(base, ["ls-files", "-d", "--" | spec]) do
      gone = MapSet.new(deleted)
      {:ok, listed |> Enum.reject(&MapSet.member?(gone, &1)) |> Enum.uniq()}
    end
  end

  defp git_lines(base, args) do
    try do
      case Harness.Execution.WorkspaceGit.run(base, args) do
        {:ok, out} -> {:ok, String.split(out, "\n", trim: true)}
        {:error, _} -> :not_git
      end
    rescue
      _ -> :not_git
    end
  end

  defp walk(base, prefix) do
    start = if prefix == "", do: base, else: Path.expand(prefix_dir(prefix), base)

    if inside?(base, start) do
      {files, _budget} = walk_dir(base, start, [], @walk_limit)
      files
    else
      []
    end
  end

  defp prefix_dir(prefix) do
    if String.ends_with?(prefix, "/"), do: prefix, else: Path.dirname(prefix)
  end

  defp walk_dir(_base, _dir, acc, budget) when budget <= 0, do: {acc, 0}

  defp walk_dir(base, dir, acc, budget) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.reduce(names, {acc, budget}, fn name, {acc, budget} ->
          path = Path.join(dir, name)

          case File.lstat(path) do
            _ when budget <= 0 ->
              {acc, 0}

            {:ok, %File.Stat{type: :directory}} ->
              if name in @walk_skip, do: {acc, budget}, else: walk_dir(base, path, acc, budget)

            {:ok, %File.Stat{type: :regular}} ->
              {[Path.relative_to(path, base) | acc], budget - 1}

            _ ->
              {acc, budget}
          end
        end)

      {:error, _} ->
        {acc, budget}
    end
  end

  # --- tests --------------------------------------------------------------

  @doc """
  Runs `mix test [argv]` in the worktree's `harness/` project. Returns
  `{:ok, exit, output}` with the run's real exit code and its full output
  (capped at the last 4000 lines); the 15-minute cap ends the run (124).
  `argv` must already be validated (`Harness.Tools.Local.test_argv/1`).
  """
  def run_tests(worktree_path, argv \\ [], opts \\ []) when is_list(argv) do
    worktree_path
    |> Path.join("harness")
    |> shell_test(argv, Keyword.put(opts, :worktree, worktree_path))
  end

  @test_timeout_s 900
  @test_grace_s 60

  @doc """
  Run a driven task's own test command (`sh -c`) at the root of `worktree_path`, under the same
  bound as `run_tests/2`. `{:ok, exit_status, output_tail}`.
  """
  def run_command(worktree_path, command, opts \\ []) when is_binary(command) do
    # No bytecode caches: a Python test run would otherwise write `__pycache__` into the worktree.
    bounded =
      "PYTHONDONTWRITEBYTECODE=1 timeout -k #{@test_grace_s} #{@test_timeout_s} sh -c #{quote_shell(command)}"

    case run(worktree_path, bounded, 4000, Keyword.put(opts, :worktree, worktree_path)) do
      {:ok, out} -> {:ok, 0, out}
      {:error, {:timeout, out}} -> {:ok, 124, out}
      {:error, {:spawn_failed, msg}} -> {:error, {:spawn_failed, msg}}
      {:error, {code, out}} -> {:ok, code, out}
    end
  end

  @doc """
  What bounds a test run: `{seconds, grace}`, the `timeout -k <grace> <seconds>` the run is
  started under. The longest the call can last is the sum
  (`Harness.Execution.InvocationLease` derives the invocation's lease from it).
  """
  @spec test_budget() :: {pos_integer(), pos_integer()}
  def test_budget, do: {@test_timeout_s, @test_grace_s}

  defp shell_test(dir, argv, opts) do
    words = Enum.map_join(["mix", "test" | argv], " ", &quote_shell/1)
    command = "timeout -k #{@test_grace_s} #{@test_timeout_s} sh -c #{quote_shell(words)}"

    case run(dir, command, 4000, Keyword.put_new(opts, :worktree, dir)) do
      {:ok, out} -> {:ok, 0, out}
      {:error, {:timeout, out}} -> {:ok, 124, out}
      {:error, {:spawn_failed, msg}} -> {:error, {:spawn_failed, msg}}
      {:error, {code, out}} -> {:ok, code, out}
    end
  end

  # The run's exit code can be `tail`'s (0) through the pipe, so the test
  # outcome is re-derived from the tail: "0 failures" or "All ... passed"
  # in the last lines means green.
  @doc false
  # Public for tests: the exit code derived from a test-run tail.
  def derive_exit(out) do
    last = out |> String.split("\n") |> Enum.take(-3) |> Enum.join(" ")

    cond do
      String.contains?(last, "0 failures") -> 0
      String.contains?(last, "All") and String.contains?(last, "passed") -> 0
      # Elixir 1.20's summary line is `Result: N passed`.
      # in this format was read as red, by run_tests and the A/B evaluator).
      all_passed_result?(last) -> 0
      true -> 1
    end
  end

  defp all_passed_result?(text) do
    case Regex.run(~r/Result: (\d+)\/(\d+) passed/, text) do
      [_, passed, total] -> passed == total and not String.contains?(text, "Failed:")
      _ -> false
    end
  end

  # --- shell helpers ------------------------------------------------------
  #
  # Every shell launch here is `System.cmd/3`. The Erlang builds in this
  # devenv (nix nixpkgs erlang-28.x) reject the classic `{:spawn, Name,
  # Args}` port spec with a badarg, while the `:spawn_executable` +
  # `:args`-flag form that `System.cmd` uses works. `System.cmd` is
  # blocking, so the cap is a shell `timeout` inside the command and the
  # cwd rides on `sh -c`.
  # `System.cmd` returns `{stdout, code}` for non-zero exits; it raises
  # (an `ErlangError` in this build) when the shell cannot be spawned at
  # all, which is folded into `:spawn_failed`.
  @spec run(String.t(), String.t(), pos_integer()) :: {:ok, String.t()} | {:error, term()}

  defp run(cwd, command, tail_lines, opts \\ []) do
    if File.dir?(cwd) do
      # The group redirect covers `cd` as well as the command: when `cd`
      # fails the model still gets the shell's message instead of empty output.
      full = "(cd #{quote_shell(cwd)} && sh -c #{quote_shell(command)}) 2>&1"

      closed? = Keyword.get(opts, :closed_view) in [true, "closed", :closed]

      result =
        try do
          System.cmd("/bin/sh", ["-c", full],
            env:
              Harness.Execution.ChildEnv.for_child(
                closed_view: closed?,
                worktree: if(closed?, do: Keyword.get(opts, :worktree, cwd))
              )
          )
        rescue
          e -> {:spawn_failed, Exception.message(e)}
        catch
          kind, reason -> {:spawn_failed, "#{kind}: #{inspect(reason)}"}
        end

      case result do
        {:spawn_failed, msg} -> {:error, {:spawn_failed, msg}}
        {out, 0} -> {:ok, tail_lines(out, tail_lines)}
        {out, 124} -> {:error, {:timeout, tail_lines(out, tail_lines)}}
        {out, code} -> {:error, {code, tail_lines(out, tail_lines)}}
      end
    else
      {:error, {2, "The project folder #{Path.basename(cwd)}/ does not exist in this worktree."}}
    end
  end

  defp git(cwd, args) do
    case Harness.Execution.WorkspaceGit.run(cwd, args) do
      {:ok, _out} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # A fresh worktree compiles every dependency: ~15 minutes idle, and a loaded host with
  # two parallel worktrees has measured past that (2026-12-16: two parallel setups both
  # hit the old 15-minute cap). `HARNESS_WORKTREE_BUILD_MS` raises it per environment.
  @build_default_ms 15 * 60 * 1000

  defp build_ms do
    case System.get_env("HARNESS_WORKTREE_BUILD_MS") do
      nil ->
        @build_default_ms

      value ->
        case Integer.parse(value) do
          {ms, ""} when ms > 0 -> ms
          _ -> @build_default_ms
        end
    end
  end

  defp shell(cwd, command, cap_ms) do
    capped = "timeout -k 30 #{div(cap_ms, 1000)} sh -c #{quote_shell(command)}"

    case run(cwd, capped, 200) do
      {:ok, out} -> {:ok, out}
      {:error, reason} -> {:error, reason}
    end
  end

  defp tail_lines(out, tail_lines) do
    out
    |> String.split("\n")
    |> Enum.take(-tail_lines)
    |> Enum.join("\n")
  end

  defp quote_shell(word) do
    "'" <> String.replace(word, "'", "'\\''") <> "'"
  end

  defp db_host, do: System.get_env("HARNESS_DB_HOST", "127.0.0.1")
  defp db_port, do: System.get_env("PGPORT", "5432")
end
