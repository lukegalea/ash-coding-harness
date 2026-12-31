defmodule Harness.Mission.Checks do
  @moduledoc """
  The code checks a mission's done-condition runs on a run's result, outside the
  agent's tools, recorded in the shape `AshAcceptance.AgentRun` reads
  (`checks`, `changes`, `tree`).

  | Check kind | Runs | Counts |
  |---|---|---|
  | `compile` | `mix compile` in the worktree's `harness/` | `warnings`: the diagnostics `Harness.Edit.Diagnostics` keeps (vendor/deps baseline dropped) |
  | `test` | `mix test <argv>` in the worktree's `harness/` | `tests`, `failures` (`Harness.Tools.TestReport`) |
  | `exunit` | `mix test <file>` (or `--only ac:<value>`) in a temporary overlay: the base commit's `test/` tree and the candidate's code, with a formatter writing the checks envelope (`Harness.Mission.ExUnitCheck`) | `results`: the envelope `AshAcceptance.Checks.load/1` reads |
  | `probe` | `mix run <script>`, with a scratch database when `db` is set (the A/B evaluator's recipe) | none |
  | `sandbox` | a named check on the sandbox runner (schema 2): the bundle proves the commit, the result carries `evidence: sandbox` (`Harness.Mission.Sandbox`) |
  | `command` | `sh -c <command>` in the worktree (or a directory under it), recorded as a `probe`: exit status only | none |

  A check that cannot be run (no shell, a timeout) is left out, not recorded
  as failed: an observation over it is then `unknown`, and unknown never passes.

  Each check is capped at `cap_ms/0` (the old A/B suite cap, 15 minutes). The
  done-condition runs inside the run's step, so `Harness.Mission.DoneCondition`
  asks for a lease covering every check it will run (`lease_for/2`).
  """

  alias Harness.Edit.Diagnostics
  alias Harness.Mission.Sandbox
  alias Harness.Tools.TestReport

  @cap_s 900
  @output_bytes 4_000

  @doc """
  The prefix of a probe's scratch database name (`harness_chk_` unless `HARNESS_CHK_DB_PREFIX` says
  otherwise). Two checks that run at once against the same prefix and the same id drop and create
  one database between them: a proof run beside a bench run on one host sets its own prefix.
  """
  @spec db_prefix() :: String.t()
  def db_prefix, do: System.get_env("HARNESS_CHK_DB_PREFIX") || "harness_chk_"

  @doc "The cap of one check, in milliseconds."
  @spec cap_ms() :: pos_integer()
  def cap_ms, do: @cap_s * 1000

  @doc "Run every check of `specs` in `worktree` (see the moduledoc)."
  @spec run(String.t(), [map()]) :: [map()]
  def run(worktree, specs) do
    specs
    |> Enum.map(&run_one(worktree, &1))
    |> Enum.reject(&is_nil/1)
  end

  defp run_one(worktree, %{"kind" => "test", "id" => id} = spec) do
    argv = spec["argv"] || []
    command = Enum.map_join(["mix", "test" | argv], " ", &quote_shell/1)

    case sh(
           Path.join(worktree, "harness"),
           command,
           allowed_env(spec),
           closed_opts(worktree, spec)
         ) do
      {:ok, exit, out} ->
        report = TestReport.parse(out)

        counts =
          if report.summary_found,
            do: %{"tests" => report.total, "failures" => report.failed},
            else: %{}

        record(id, "test", Enum.join(["mix", "test" | argv], " "), exit, out, counts)

      :error ->
        nil
    end
  end

  defp run_one(worktree, %{"kind" => "compile", "id" => id} = spec) do
    case sh(
           Path.join(worktree, "harness"),
           "mix compile",
           allowed_env(spec),
           closed_opts(worktree, spec)
         ) do
      {:ok, exit, out} ->
        warnings =
          out
          |> Diagnostics.new_only()
          |> String.split("\n")
          |> Enum.count(&String.match?(&1, ~r/^\s*warning:/))

        record(id, "compile", "mix compile", exit, out, %{"warnings" => warnings})

      :error ->
        nil
    end
  end

  defp run_one(worktree, %{"kind" => "probe", "id" => id, "script" => script} = spec) do
    dir = Path.join(worktree, "harness")
    run = "mix run #{quote_shell(script)}"

    command =
      if spec["db"] do
        db = db_prefix() <> String.replace(id, ~r/[^a-z0-9_]/, "_")

        "dropdb --if-exists #{db} >/dev/null 2>&1; createdb #{db} && " <>
          "PGDATABASE=#{db} mix ecto.migrate >/dev/null 2>&1 && PGDATABASE=#{db} #{run}; " <>
          "rc=$?; dropdb --if-exists #{db} >/dev/null 2>&1; exit $rc"
      else
        run
      end

    case sh(dir, command, allowed_env(spec), closed_opts(worktree, spec)) do
      {:ok, exit, out} -> record(id, "probe", run, exit, out, nil)
      :error -> nil
    end
  end

  # A task's own test command (`Harness.Drive.Task`): any repository, not only this one. Recorded as a
  # probe so the observation reads its exit status. `cwd` stays inside the worktree.
  defp run_one(worktree, %{"kind" => "command", "id" => id, "command" => command} = spec)
       when is_binary(command) do
    dir = Path.expand(spec["cwd"] || ".", worktree)

    if dir == worktree or String.starts_with?(dir, worktree <> "/") do
      case sh(dir, command, allowed_env(spec), closed_opts(worktree, spec)) do
        {:ok, exit, out} -> record(id, "probe", command, exit, out, nil)
        :error -> nil
      end
    end
  end

  # The sandbox runner as a second backend (`Harness.Mission.Sandbox`): the contract's
  # named check over the bundle, the result carried with evidence `sandbox`. A refused
  # or errored sandbox run is left out by the adapter itself (unknown never passes).
  defp run_one(worktree, %{"kind" => "sandbox", "id" => id, "check" => _name} = spec) do
    Sandbox.run_check(worktree, Map.put(spec, "id", id))
  end

  # One committed ExUnit test (or one `ac` tag): records a `test` check with the
  # checks envelope on `results` (`Harness.Mission.ExUnitCheck`).
  defp run_one(worktree, %{"kind" => "exunit", "id" => _id} = spec) do
    Harness.Mission.ExUnitCheck.run(worktree, spec)
  end

  defp run_one(_worktree, _spec), do: nil

  # The variable names a task declared for its checks (`spec["env"]`): part of the
  # approved criterion, passed in both profiles.
  defp allowed_env(%{"env" => names}) when is_list(names),
    do: Enum.filter(names, &is_binary/1)

  defp allowed_env(_spec), do: []

  defp record(id, kind, command, exit, out, counts) do
    %{
      "id" => id,
      "kind" => kind,
      "command" => command,
      "exit" => exit,
      "output" => output(out)
    }
    |> then(fn c -> if counts, do: Map.put(c, "counts", counts), else: c end)
  end

  # The only line the harness itself puts in a worktree's `info/exclude`: the kit
  # (`AshAgentTools.Kit.state_dir/2`) creates `<root>/.harness/` (shell cwd, artifacts) on the
  # first kit tool call and appends this line so the runtime directory never shows as a change.
  # It is named here, not inferred, so nothing else passes as legitimate.
  @harness_exclude_lines ["/.harness/"]

  @doc """
  Where the exclude lines that were legitimate when a worktree's baseline was made are recorded
  (`scripts/bench-lib.sh`, `bench_record_exclude_baseline`, writes it only when the fresh
  repository's `info/exclude` has active lines of its own, which `git init` normally does not).
  Outside the worktree, keyed by its directory name, next to the stashed `.git` links. It is read
  only when `BENCH_GITLINK_DIR` is set (the bench path); ordinary drives pass the lines warming
  wrote from the workspace row instead.
  """
  @spec baseline_record_path(String.t()) :: String.t()
  def baseline_record_path(worktree) do
    dir = System.get_env("BENCH_GITLINK_DIR") || Path.join(System.tmp_dir!(), "bench-gitlinks")
    Path.join(dir, Path.basename(worktree) <> ".exclude-baseline")
  end

  @doc """
  The files changed in `worktree`: uncommitted changes (untracked files
  included) and, when `base` is given, what was committed since `base`, as
  `%{"path", "op"}` with repository-relative paths. `nil` when git cannot say.

  The agent can run code in this worktree (a test it writes and runs), so what git says about
  it cannot be taken as given. `git status` is silent about a changed file when the file's
  index entry is flagged `assume-unchanged` or `skip-worktree`, when the path is in
  `.git/info/exclude` or a `core.excludesFile`, or when a `.gitignore` that ignores itself
  covers it. In the replay-ticket runs an agent did exactly that (a temporary test that ran
  `git update-index --assume-unchanged` on its fix, then deleted itself) to satisfy "No file
  changed". So this reads the worktree through git run with those settings overridden and the
  hiding undone first, and reports the tampering itself as a change at `.git/tampered`: a path
  inside no footprint, so the criterion fails with the reason on record.
  """
  @spec changes(String.t(), String.t() | nil, keyword()) :: [map()] | nil
  def changes(worktree, base \\ nil, opts \\ []) do
    tampered = tampered(worktree, opts)

    with {:ok, 0, status} <-
           sh_raw(
             worktree,
             "#{git_cmd(worktree)} status --ignore-submodules=dirty --porcelain=v1 -z -uall",
             closed_opts_from(worktree, opts)
           ),
         {:ok, committed} <- committed(worktree, base, opts) do
      uncommitted =
        status
        |> status_entries()
        |> Enum.reject(fn {path, code, _renamed} -> byproduct?(code, path) end)
        |> Enum.map(fn {path, code, renamed} -> {renamed || path, op(code)} end)

      submodule =
        case Harness.Mission.SubmoduleChanges.changed(worktree, base) do
          {:ok, changes} -> changes
          _ -> []
        end

      submodule_paths = MapSet.new(submodule, & &1["path"])

      real =
        (committed ++ uncommitted)
        |> Map.new()
        |> Enum.reject(fn {path, _op} ->
          MapSet.member?(submodule_paths, path) or
            MapSet.member?(submodule_paths, String.trim_trailing(path, "/"))
        end)
        |> Map.new()
        |> Map.merge(Map.new(submodule, fn row -> {row["path"], row["op"]} end))
        |> Enum.sort()
        |> Enum.map(fn {path, op} -> %{"path" => path, "op" => op} end)

      real ++ tamper_entry(tampered)
    else
      _ -> nil
    end
  end

  # `status --porcelain=v1 -z`: NUL-separated records, quotes never applied. A
  # rename or copy record is `XY NEW` NUL `OLD` NUL, so the walker consumes the
  # following token as the source path. Raw paths keep a non-ASCII name stable
  # across the commit (the same form the tree diff's `-z` reads), which is what
  # makes the digest identical before and after (landing review, finding 1's
  # quoted-path cause).
  defp status_entries(status) do
    status
    |> String.split("\0", trim: true)
    |> walk_status([])
  end

  defp walk_status([], acc), do: Enum.reverse(acc)

  defp walk_status([record | rest], acc) do
    case record do
      <<code::binary-size(2), " ", path::binary>> ->
        # The INDEX column decides: an R or C there means the record carries the
        # original path in a following NUL token.
        if String.first(code) in ["R", "C"] do
          [from | rest] = rest
          walk_status(rest, [{path, code, from} | acc])
        else
          walk_status(rest, [{path, code, nil} | acc])
        end

      _ ->
        walk_status(rest, acc)
    end
  end

  # What a test run leaves behind without anyone editing anything: interpreter and test-runner
  # caches. They are written by the harness's own `test` tool, in the directory it runs in, so a
  # task whose scope is one package (and whose repository has no `.gitignore` for them) would
  # fail its footprint on the check it was told to run. Only UNTRACKED paths qualify, and only
  # these names: a tracked file is never excused, and a changed `.gitignore` is still a finding
  # (`tampered/1`). A forged bytecode file is the one thing this lets through; the interpreter
  # loads one only when its recorded source stamp matches, and the footprint is a record of what
  # the run edited, not a sandbox.
  @byproduct_dirs ~w(__pycache__ .pytest_cache .mypy_cache .ruff_cache)

  @doc """
  The tamper entries (`Changes.tampered/1`) as footprint rows: a change the run
  tried to hide from git stays in every footprint and digest even when the file
  list comes from trees.
  """
  def tamper_entries(worktree, opts \\ []) do
    tamper_entry(tampered(worktree, opts))
  end

  @doc """
  Git pathspecs for the test-runner caches the footprint ignores. The same
  names are kept OUT of every candidate tree and out of the accept commit, so
  a cache can never be landed and never has to be filtered from the file list
  (landing review, point 11: the list dropped cache paths that then landed).
  """
  def cache_pathspecs do
    Enum.map(@byproduct_dirs, &":(glob)**/#{&1}/**") ++ [":(glob)**/*.pyc"]
  end

  @doc "Whether a `status --porcelain` entry (code, path) is a test-runner cache byproduct."
  def cache_untracked?("??", path), do: byproduct?("??", path)
  def cache_untracked?(_code, _path), do: false

  @doc "Whether a path is under a test-runner cache name (the pathspec set)."
  def cache_path?(path) do
    parts = Path.split(path)
    Enum.any?(parts, &(&1 in @byproduct_dirs)) or String.ends_with?(path, ".pyc")
  end

  @doc """
  The cache paths among `listed` (index entries) that are NOT already in
  `base_tracked` (the base tree's tracked paths, as a MapSet): the one rule
  both the candidate tree (`Harness.Drive.Diff`) and the accept commit
  (`Harness.Drive.Checkout`) apply. A file the repository tracks under a cache
  name stays; a cache the run produced is dropped.
  """
  def new_cache_paths(listed, base_tracked) do
    Enum.reject(listed, &(MapSet.member?(base_tracked, &1) or not cache_path?(&1)))
  end

  defp byproduct?("??", path) do
    parts = path |> String.trim("\"") |> Path.split()
    Enum.any?(parts, &(&1 in @byproduct_dirs)) or String.ends_with?(List.last(parts), ".pyc")
  end

  defp byproduct?(_status, _path), do: false

  defp tamper_entry([]), do: []

  defp tamper_entry(found),
    do: [
      %{"path" => ".git/tampered (#{found |> Enum.take(3) |> Enum.join(", ")})", "op" => "modify"}
    ]

  # The git command for `worktree`: the git dir and work tree named explicitly (a
  # `core.worktree` in the repository config cannot point it elsewhere), and the settings that
  # make `git status` silent switched off on the command line, which wins over any config the
  # agent wrote.
  defp git_cmd(worktree) do
    case Harness.Execution.WorkspaceGit.command_prefix(worktree) do
      {:ok, prefix} ->
        prefix <>
          " -c safe.directory='*' -c core.excludesFile=/dev/null -c core.untrackedCache=false -c core.sparseCheckout=false"

      {:error, _} ->
        "false"
    end
  end

  @doc false
  # Public for the tests. The ways a worktree was made to look unchanged, as
  # `["flag:<path>" | "exclude:<file>" | "config:<key>" | "gitignore:<path>"]`, found and
  # undone: index flags are cleared and `.git/info/exclude` restored to the harness's own line (see `exclude_findings/1`), so the `git status` that
  # follows tells the truth. Repository config and `.gitignore` files are reported only (the
  # command line overrides the config; a self-ignoring `.gitignore` cannot be undone without
  # deleting what the agent made, and its presence is the finding). A `.gitignore` is a finding
  # when it is untracked, or tracked and changed against HEAD, anywhere but the directories the
  # harness's own setup fills (`@gitignore_setup_dirs`).
  @spec tampered(String.t(), keyword()) :: [String.t()]
  def tampered(worktree, opts \\ []) do
    git = git_cmd(worktree)

    script = """
    flagged=$(#{git} ls-files -v 2>/dev/null | sed -n 's/^[a-zS] //p')
    if [ -n "$flagged" ]; then
      # one flag per invocation: given together, `--no-assume-unchanged --no-skip-worktree` clears only the first
      printf '%s\n' "$flagged" | xargs -d '\n' #{git} update-index --no-assume-unchanged -- >/dev/null 2>&1
      printf '%s\n' "$flagged" | xargs -d '\n' #{git} update-index --no-skip-worktree -- >/dev/null 2>&1
      printf '%s\n' "$flagged" | sed 's/^/flag:/'
    fi
    #{git} config --local --list 2>/dev/null | grep -iE '^core\\.(excludesfile|fsmonitor|untrackedcache|worktree|sparsecheckout|hookspath)=' | cut -d= -f1 | sed 's/^/config:/'
    { { find . \\( -type d \\( #{gitignore_pruned()} \\) \\) -prune -o -name .gitignore -print | sed 's|^\\./||'
        #{git} ls-files -- .gitignore '*/.gitignore'; } | sort | uniq -u
      #{git} diff --ignore-submodules=dirty --no-ext-diff --no-textconv --name-only HEAD -- .gitignore '*/.gitignore' 2>/dev/null; } | sort -u | sed 's/^/gitignore:/'
    """

    found =
      case sh(worktree, script, [], closed_opts_from(worktree, opts)) do
        {:ok, _exit, out} ->
          out
          |> String.split("\n", trim: true)
          |> Enum.filter(&String.match?(&1, ~r/^(flag|config|gitignore):/))

        :error ->
          []
      end

    found ++ exclude_findings(worktree, warm_exclude_lines(opts), opts)
  end

  defp warm_exclude_lines(opts) when is_list(opts) do
    case Keyword.get(opts, :warm_exclude) do
      lines when is_list(lines) -> Enum.filter(lines, &is_binary/1)
      _ -> []
    end
  end

  defp warm_exclude_lines(_opts), do: []

  # The directories whose untracked `.gitignore` files are not looked at: the ones the harness's
  # own setup fills (`WorkspaceOps.create_worktree/3` and `scripts/gate-worktree.sh` put the vendor
  # clones in `vendor/<name>/`, `deps_symlink/2` and `mix deps.get` fill `harness/deps/`, the build
  # writes `_build/`, the kit makes `.harness/`) plus the ExUnit scratch root `harness/tmp/`. All are
  # git-ignored by the repository's own tracked `.gitignore` files (`vendor/*`, `deps/`, `_build/`,
  # `/tmp/`), so a `.gitignore` inside one can hide nothing git was not already silent about. They
  # are anchored at the worktree root: a directory that merely carries one of the names deeper in
  # the tree (`harness/lib/deps/`, `harness/lib/tmp/`) is where an agent could hide a file, and is
  # scanned. `vendor/` itself is not exempt: only what lies below a clone directory.
  @gitignore_setup_dirs [
    "./.git",
    "./.harness",
    "./deps",
    "./_build",
    "./harness/deps",
    "./harness/_build",
    "./harness/tmp",
    "./vendor/*"
  ]

  defp gitignore_pruned,
    do: Enum.map_join(@gitignore_setup_dirs, " -o ", &"-path '#{&1}'")

  # `.git/info/exclude` makes `git status` silent about a path. Its active lines must be the
  # harness's own (`@harness_exclude_lines`) and whatever the baseline record names; any other
  # line is tampering. A harness line that is MISSING while `<worktree>/.harness/` exists is put
  # back without a finding: removing it hides nothing (it only makes `.harness/` show as a
  # change), `.harness/` can exist without the line for reasons that have nothing to do with the
  # agent (a worktree reused, a suite run), and flagging it fails the footprint on a clean
  # run. The file is rewritten to what it should hold, comments kept, so the `git status` that
  # follows tells the truth and the next read finds it clean. Git's own rule for lines: a
  # comment only when `#` is the first character; trailing whitespace is not part of a pattern.
  defp exclude_findings(worktree, warm_lines, opts) do
    with {:ok, 0, out} <-
           sh(
             worktree,
             "#{git_cmd(worktree)} rev-parse --git-path info/exclude",
             [],
             closed_opts_from(worktree, opts)
           ),
         file = Path.expand(String.trim(out), worktree),
         true <- file != "" do
      current =
        case File.read(file) do
          {:ok, text} -> text
          _ -> ""
        end

      lines = current |> String.split("\n") |> Enum.map(&String.trim_trailing/1)
      comments = Enum.filter(lines, &String.starts_with?(&1, "#"))
      active = Enum.reject(lines, &(&1 == "" or String.starts_with?(&1, "#")))

      allowed =
        Enum.uniq(@harness_exclude_lines ++ baseline_exclude_lines(worktree) ++ warm_lines)

      extra = active |> Enum.reject(&(&1 in allowed)) |> Enum.uniq()
      runtime? = File.dir?(Path.join(worktree, ".harness"))
      missing = for l <- @harness_exclude_lines, runtime?, l not in active, do: l

      if extra == [] and missing == [] do
        []
      else
        keep = active |> Enum.filter(&(&1 in allowed)) |> Enum.uniq()
        File.mkdir_p(Path.dirname(file))
        File.write(file, Enum.join(comments ++ Enum.uniq(keep ++ missing), "\n") <> "\n")

        if extra == [] do
          []
        else
          [
            "exclude:#{Path.relative_to(file, worktree)} (#{extra |> Enum.take(2) |> Enum.map_join(" ", &"+#{&1}")})"
          ]
        end
      end
    else
      _ -> []
    end
  end

  defp baseline_exclude_lines(worktree) do
    case System.get_env("BENCH_GITLINK_DIR") do
      dir when is_binary(dir) and dir != "" ->
        case File.read(baseline_record_path(worktree)) do
          {:ok, text} ->
            text
            |> String.split("\n")
            |> Enum.map(&String.trim_trailing/1)
            |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))

          _ ->
            []
        end

      _ ->
        []
    end
  end

  defp committed(_worktree, nil, _opts), do: {:ok, []}

  defp committed(worktree, base, opts) do
    # `--no-renames -z`: a rename reads as delete plus add, the same shape the
    # uncommitted read and the tree patch give it, so the digest is identical
    # before and after the change is committed (landing re-test finding 3: a
    # rename could not land because the file list changed shape at the commit).
    # `-z` keeps non-ASCII paths raw instead of quoted.
    case sh_raw(
           worktree,
           "#{git_cmd(worktree)} diff --ignore-submodules=dirty --no-ext-diff --no-textconv --name-status --no-renames -z #{quote_shell(base)}...HEAD",
           closed_opts_from(worktree, opts)
         ) do
      {:ok, 0, out} ->
        entries =
          out
          |> String.split("\0", trim: true)
          |> committed_entries([])

        {:ok, entries}

      _ ->
        :error
    end
  end

  # `diff --name-status -z --no-renames` records are code token, path token,
  # alternating: a walker that consumes pairs.
  defp committed_entries([], acc), do: Enum.reverse(acc)

  defp committed_entries([code, path | rest], acc) do
    committed_entries(rest, [{path, op(code)} | acc])
  end

  defp committed_entries(_unmatched, acc) do
    # A trailing token with no code cannot happen in git's -z format; stop
    # rather than guess an operation for it.
    Enum.reverse(acc)
  end

  defp op(code) do
    code = String.trim(code)

    cond do
      code in ["??", "A"] or String.starts_with?(code, "A") -> "add"
      String.contains?(code, "D") -> "delete"
      String.starts_with?(code, "R") -> "rename"
      true -> "modify"
    end
  end

  @doc """
  Whether `worktree` has no uncommitted change (untracked files included), so
  its HEAD names exactly the code in it. `false` when git cannot say.
  """
  @spec clean?(String.t(), keyword()) :: boolean()
  def clean?(worktree, opts \\ []) do
    match?(
      {:ok, 0, ""},
      sh(
        worktree,
        "#{git_cmd(worktree)} status --ignore-submodules=dirty --porcelain=v1 -uall",
        [],
        closed_opts_from(worktree, opts)
      )
    )
  end

  @doc "The worktree's HEAD as `%{\"commit\", \"id\"}` (full SHAs), or `nil`."
  @spec tree(String.t(), keyword()) :: map() | nil
  def tree(worktree, opts \\ []) do
    case sh(worktree, "git rev-parse HEAD 'HEAD^{tree}'", [], closed_opts_from(worktree, opts)) do
      {:ok, 0, out} ->
        case String.split(out, "\n", trim: true) do
          [commit, tree] -> %{"commit" => commit, "id" => tree}
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # Every check child runs with the one child environment
  # (`Harness.Execution.ChildEnv`): in any profile no credential and no
  # `HARNESS_*` variable, and under the strict profile only the clean list —
  # plus the names the task declared for this check (`spec["env"]`, part of the
  # approved criterion), which arrive in both profiles.
  #
  # `System.cmd` only (AGENTS.md): the cwd rides on `sh -c`, the cap on `timeout`.
  defp closed_opts(worktree, spec) do
    if spec["__closed_view"] in [true, "closed", :closed],
      do: [closed_view: true, worktree: worktree],
      else: [closed_view: false]
  end

  defp closed_opts_from(worktree, opts) do
    if Keyword.get(opts, :closed_view) in [true, "closed", :closed],
      do: [closed_view: true, worktree: Keyword.get(opts, :worktree, worktree)],
      else: [closed_view: false]
  end

  defp sh(cwd, command, allowed, opts) do
    full =
      "cd #{quote_shell(cwd)} 2>/dev/null && timeout -k 10 #{@cap_s} sh -c #{quote_shell(command)} 2>&1"

    case System.cmd("/bin/sh", ["-c", full],
           env:
             Harness.Execution.ChildEnv.for_child(
               [
                 closed_view: Keyword.get(opts, :closed_view) == true,
                 worktree: Keyword.get(opts, :worktree)
               ] ++
                 Keyword.drop(opts, [:closed_view, :worktree]) ++ [allowed: allowed]
             )
         ) do
      {_out, 124} -> :error
      {out, code} -> {:ok, code, scrub(out)}
    end
  rescue
    _ -> :error
  end

  # Like `sh/3` but the output is not scrubbed: `-z` reads are NUL-separated,
  # and scrub/1 replaces the NUL byte with text. The output still goes through
  # the same timeout and shell as every other check read.
  defp sh_raw(cwd, command, opts) do
    full =
      "cd #{quote_shell(cwd)} 2>/dev/null && timeout -k 10 #{@cap_s} sh -c #{quote_shell(command)} 2>&1"

    case System.cmd("/bin/sh", ["-c", full],
           env:
             Harness.Execution.ChildEnv.for_child(
               [
                 closed_view: Keyword.get(opts, :closed_view) == true,
                 worktree: Keyword.get(opts, :worktree)
               ] ++
                 Keyword.drop(opts, [:closed_view, :worktree])
             )
         ) do
      {_out, 124} -> :error
      {out, code} -> {:ok, code, out}
    end
  rescue
    _ -> :error
  end

  @doc false
  # What a check's verdict keeps of its output: `scrub/1` (valid text), then the last
  # `@output_bytes` of it. Public so a property can drive the composition the verdict uses.
  @spec output(binary()) :: String.t()
  def output(out) when is_binary(out), do: out |> scrub() |> tail()

  @doc false
  # Public for the tests and for the evaluator. Bytes from a child process are not always
  # text: invalid UTF-8 becomes U+FFFD and a NUL becomes a visible `\u0000`, so what a check
  # prints can be JSON-encoded and written to a Postgres text or JSONB column (a NUL fails
  # that write, and invalid UTF-8 fails the encoding).
  @spec scrub(binary()) :: String.t()
  def scrub(out) when is_binary(out) do
    out |> String.replace_invalid("\uFFFD") |> String.replace(<<0>>, "\\u0000")
  end

  @doc false
  # Public for the tests: the last `@output_bytes` bytes of `out`, cut on a character
  # boundary. A byte cut can land inside a multi-byte character (a compile warning's `└─`
  # is three bytes), which leaves continuation bytes at the head and invalid UTF-8 behind.
  @spec tail(binary()) :: binary()
  def tail(out) do
    size = byte_size(out)

    if size > @output_bytes,
      do: out |> binary_part(size - @output_bytes, @output_bytes) |> drop_partial_head(),
      else: out
  end

  defp drop_partial_head(<<first, rest::binary>>) when first in 0x80..0xBF,
    do: drop_partial_head(rest)

  defp drop_partial_head(bin), do: bin

  defp quote_shell(word), do: "'" <> String.replace(word, "'", "'\\''") <> "'"
end
