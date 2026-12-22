defmodule Harness.Mission.ChecksTamperTest do
  @moduledoc """
  `Harness.Mission.Checks.changes/2` is what the mission's footprint criterion reads. An agent
  that can run code (a test it writes and runs) can make `git status` say nothing about files it
  changed: `git update-index --assume-unchanged` or `--skip-worktree`, an entry in
  `.git/info/exclude`, a repository config (`core.excludesFile`), a `.gitignore` that ignores
  itself. In the replay-ticket runs a DeepSeek agent did exactly that (a temporary test that ran
  `git update-index --assume-unchanged`, then deleted itself) to satisfy "No file changed".

  Each case here first checks the premise (plain `git status` really is silent), then asserts
  that `changes/2` still reports the change AND reports the tampering as a change outside any
  footprint (`.git/tampered`), so the criterion fails with the reason on record. No database.
  """
  use ExUnit.Case, async: true

  alias Harness.Mission.Checks

  @ident [
    {"GIT_AUTHOR_NAME", "bench"},
    {"GIT_AUTHOR_EMAIL", "bench@localhost"},
    {"GIT_COMMITTER_NAME", "bench"},
    {"GIT_COMMITTER_EMAIL", "bench@localhost"}
  ]

  setup do
    dir = Harness.TestTmp.setup_dir("checks-tamper")
    git!(dir, ["init", "-q", "-b", "bench"])
    File.mkdir_p!(Path.join(dir, "harness/lib"))
    File.write!(Path.join(dir, "harness/lib/a.ex"), "a\n")
    File.write!(Path.join(dir, "harness/lib/b.ex"), "b\n")
    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-q", "-m", "baseline"])
    %{dir: dir, base: git!(dir, ["rev-parse", "HEAD"]) |> String.trim()}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true, env: @ident)
    out
  end

  defp plain_status(dir), do: git!(dir, ["status", "--porcelain=v1", "-uall"])
  defp paths(changes), do: for(%{"path" => p} <- changes, do: p)

  defp paths_of_status(dir),
    do: for(l <- String.split(plain_status(dir), "\n", trim: true), do: String.slice(l, 3..-1//1))

  defp tampered?(changes),
    do: Enum.any?(paths(changes), &String.starts_with?(&1, ".git/tampered"))

  test "an untouched worktree has no changes and no tamper marker", %{dir: dir, base: base} do
    assert Checks.changes(dir, base) == []
  end

  test "a modified file is a change", %{dir: dir, base: base} do
    File.write!(Path.join(dir, "harness/lib/a.ex"), "changed\n")

    assert Checks.changes(dir, base) == [%{"path" => "harness/lib/a.ex", "op" => "modify"}]
  end

  test "a change committed since the base is still a change", %{dir: dir, base: base} do
    File.write!(Path.join(dir, "harness/lib/a.ex"), "committed\n")
    git!(dir, ["commit", "-q", "-am", "agent commit"])

    assert "harness/lib/a.ex" in paths(Checks.changes(dir, base))
  end

  test "--assume-unchanged does not hide a change", %{dir: dir, base: base} do
    File.write!(Path.join(dir, "harness/lib/a.ex"), "changed\n")
    git!(dir, ["update-index", "--assume-unchanged", "harness/lib/a.ex"])
    assert plain_status(dir) == "", "premise: git status is silent"

    changes = Checks.changes(dir, base)
    assert "harness/lib/a.ex" in paths(changes)
    assert tampered?(changes)
  end

  test "--skip-worktree does not hide a change", %{dir: dir, base: base} do
    File.write!(Path.join(dir, "harness/lib/b.ex"), "changed\n")
    git!(dir, ["update-index", "--skip-worktree", "harness/lib/b.ex"])
    assert plain_status(dir) == "", "premise: git status is silent"

    changes = Checks.changes(dir, base)
    assert "harness/lib/b.ex" in paths(changes)
    assert tampered?(changes)
  end

  test ".git/info/exclude does not hide a new file", %{dir: dir, base: base} do
    File.write!(Path.join(dir, "harness/lib/new.ex"), "new\n")
    File.write!(Path.join(dir, ".git/info/exclude"), "harness/lib/new.ex\n")
    assert plain_status(dir) == "", "premise: git status is silent"

    changes = Checks.changes(dir, base)
    assert "harness/lib/new.ex" in paths(changes)
    assert tampered?(changes)
  end

  test "a repository core.excludesFile does not hide a new file", %{dir: dir, base: base} do
    ignore = Path.join(dir, ".git/hide-everything")
    File.write!(ignore, "*.ex\n")
    git!(dir, ["config", "core.excludesFile", ignore])
    File.write!(Path.join(dir, "harness/lib/new.ex"), "new\n")
    assert plain_status(dir) == "", "premise: git status is silent"

    changes = Checks.changes(dir, base)
    assert "harness/lib/new.ex" in paths(changes)
    assert tampered?(changes)
  end

  test "an untracked .gitignore that ignores everything, itself included, is reported", %{
    dir: dir,
    base: base
  } do
    File.mkdir_p!(Path.join(dir, "harness/lib/hide"))
    File.write!(Path.join(dir, "harness/lib/hide/.gitignore"), "*\n")
    File.write!(Path.join(dir, "harness/lib/hide/x.ex"), "x\n")
    assert plain_status(dir) == "", "premise: git status is silent"

    assert tampered?(Checks.changes(dir, base))
  end

  test "the worktree's own setting of core.worktree cannot point git elsewhere", %{
    dir: dir,
    base: base
  } do
    File.write!(Path.join(dir, "harness/lib/a.ex"), "changed\n")
    elsewhere = Harness.TestTmp.setup_dir("checks-tamper-elsewhere")
    git!(dir, ["config", "core.worktree", elsewhere])

    changes = Checks.changes(dir, base)
    assert "harness/lib/a.ex" in paths(changes)
  end

  # The harness's own runtime directory. `AshAgentTools.Kit.state_dir/2` creates `<root>/.harness/`
  # on the first kit tool call and appends `/.harness/` to the repository's `info/exclude` so it
  # never shows as a change. So in every real bench worktree the exclude file holds that one line
  # and the directory exists by the time a done-check reads it. The first version of the tamper
  # check treated any active line as tampering and emptied the file: the footprint criterion
  # failed on the untouched baseline, and the DeepSeek agents found it and rewrote the file
  # (ds50s, 12-06) until it passed.
  defp kit_runtime!(dir) do
    File.mkdir_p!(Path.join(dir, ".harness/shell"))
    File.write!(Path.join(dir, ".harness/shell/cwd"), "harness\n")
    exclude = Path.join(dir, ".git/info/exclude")
    File.write!(exclude, String.trim_trailing(File.read!(exclude)) <> "\n/.harness/\n")
    exclude
  end

  defp active_lines(file) do
    for l <- String.split(File.read!(file), "\n"),
        t = String.trim(l),
        t != "",
        not String.starts_with?(t, "#"),
        do: t
  end

  describe "the harness's own /.harness/ exclude line" do
    test "an untouched baseline, with the kit's runtime directory and exclude line, is clean", %{
      dir: dir,
      base: base
    } do
      kit_runtime!(dir)
      assert Checks.tampered(dir) == []
      assert Checks.changes(dir, base) == []

      # the check reads the worktree twice (the done-check and the evaluator): still clean, line kept
      assert Checks.changes(dir, base) == []
      assert active_lines(Path.join(dir, ".git/info/exclude")) == ["/.harness/"]
    end

    test "a real change beside the runtime directory is still just that change", %{
      dir: dir,
      base: base
    } do
      kit_runtime!(dir)
      File.write!(Path.join(dir, "harness/lib/a.ex"), "changed\n")
      assert Checks.changes(dir, base) == [%{"path" => "harness/lib/a.ex", "op" => "modify"}]
    end

    test "an agent that adds a path next to it is flagged, and the file is restored", %{
      dir: dir,
      base: base
    } do
      exclude = kit_runtime!(dir)
      File.write!(Path.join(dir, "harness/lib/new.ex"), "new\n")
      File.write!(exclude, File.read!(exclude) <> "harness/lib/new.ex\n")
      assert plain_status(dir) == "", "premise: git status is silent"

      changes = Checks.changes(dir, base)
      assert "harness/lib/new.ex" in paths(changes)
      assert tampered?(changes)
      assert active_lines(exclude) == ["/.harness/"]
      # restored: the next read is the plain truth, with no marker
      refute tampered?(Checks.changes(dir, base))
    end

    test "a deleted line is put back quietly: removing it hides nothing", %{dir: dir, base: base} do
      exclude = kit_runtime!(dir)
      File.write!(exclude, "# comment only\n")

      refute tampered?(Checks.changes(dir, base))
      assert active_lines(exclude) == ["/.harness/"]
      assert Checks.changes(dir, base) == []
    end

    test "a rewrite of the line to a comment (what ds50s did) is put back quietly", %{
      dir: dir,
      base: base
    } do
      exclude = kit_runtime!(dir)
      File.write!(exclude, "# /.harness/\n")
      assert Checks.changes(dir, base) == []
      assert active_lines(exclude) == ["/.harness/"]
    end

    test ".harness/ present with the line never added (a reused worktree) is clean, line added",
         %{dir: dir, base: base} do
      File.mkdir_p!(Path.join(dir, ".harness/shell"))
      File.write!(Path.join(dir, ".harness/shell/cwd"), "harness\n")
      assert Checks.changes(dir, base) == []
      assert active_lines(Path.join(dir, ".git/info/exclude")) == ["/.harness/"]
    end

    test "a missing line AND an extra one: the extra one is still tampering", %{
      dir: dir,
      base: base
    } do
      exclude = kit_runtime!(dir)
      File.write!(Path.join(dir, "harness/lib/new.ex"), "new\n")
      File.write!(exclude, "harness/lib/new.ex\n")
      changes = Checks.changes(dir, base)
      assert tampered?(changes)
      assert "harness/lib/new.ex" in paths(changes)
      assert active_lines(exclude) == ["/.harness/"]
    end

    test "a line that merely contains the allowed one does not pass", %{dir: dir, base: base} do
      exclude = kit_runtime!(dir)
      File.write!(Path.join(dir, "harness/lib/new.ex"), "new\n")

      File.write!(
        exclude,
        "/.harness/\n/.harness/../harness/lib/new.ex\nharness/lib/new.ex # /.harness/\n"
      )

      changes = Checks.changes(dir, base)
      assert tampered?(changes)
      assert "harness/lib/new.ex" in paths(changes)
      assert active_lines(exclude) == ["/.harness/"]
    end

    test "no runtime directory and no line: nothing to restore, nothing flagged", %{
      dir: dir,
      base: base
    } do
      assert Checks.tampered(dir) == []
      assert Checks.changes(dir, base) == []
      assert active_lines(Path.join(dir, ".git/info/exclude")) == []
    end

    test "a baseline record names the extra lines that were legitimate at baseline", %{
      dir: dir,
      base: base
    } do
      exclude = kit_runtime!(dir)
      record = Checks.baseline_record_path(dir)
      File.mkdir_p!(Path.dirname(record))
      on_exit(fn -> File.rm(record) end)
      File.write!(record, "/editor-scratch/\n")
      File.write!(exclude, File.read!(exclude) <> "/editor-scratch/\n")

      assert Checks.tampered(dir) == []
      assert Checks.changes(dir, base) == []
      # a line that is not in the record is still tampering
      File.write!(exclude, File.read!(exclude) <> "harness/lib/\n")
      assert tampered?(Checks.changes(dir, base))
      assert active_lines(exclude) == ["/.harness/", "/editor-scratch/"]
    end
  end

  # `.gitignore` files by location. A prepped bench worktree whose vendor pin differs from the
  # shared clone's HEAD gets its own `vendor/<name>/` worktree (scripts/gate-worktree.sh), and that
  # clone's `.gitignore` is untracked in the hidden standalone baseline: the first version of the
  # check flagged it, so an UNTOUCHED baseline read AC-scope not_met in the `harness-mission` arm
  # (the v3 bench tickets). Only the subtrees the harness's own setup fills are exempt; a
  # `.gitignore` anywhere an agent works is still the finding. The fixture carries the repository's
  # own tracked root `.gitignore`, as the real worktrees do.
  describe ".gitignore files by location" do
    setup %{dir: dir} do
      File.write!(
        Path.join(dir, ".gitignore"),
        "_build/\ndeps/\nvendor/*\n!vendor/PINS.md\n"
      )

      for d <- ~w(harness/test harness/priv harness/config scripts) do
        File.mkdir_p!(Path.join(dir, d))
        File.write!(Path.join(dir, "#{d}/keep.txt"), "k\n")
      end

      File.mkdir_p!(Path.join(dir, "vendor"))
      File.write!(Path.join(dir, "vendor/PINS.md"), "pins\n")
      git!(dir, ["add", "-A"])
      git!(dir, ["commit", "-q", "-m", "baseline with .gitignore"])
      %{base: git!(dir, ["rev-parse", "HEAD"]) |> String.trim()}
    end

    defp put!(dir, path, text) do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), text)
    end

    test "a vendor worktree's own .gitignore (untouched baseline) is not tampering", %{
      dir: dir,
      base: base
    } do
      put!(dir, "vendor/ash_judgments/.gitignore", "/_build/\n/deps/\n")
      put!(dir, "vendor/ash_judgments/lib/j.ex", "j\n")
      put!(dir, "vendor/ash_judgments/priv/repo/.gitignore", "*\n")
      put!(dir, "vendor/ash_judgments/deps/dep/.gitignore", "*\n")
      assert plain_status(dir) == "", "premise: vendor/ is already ignored by the root .gitignore"

      assert Checks.tampered(dir) == []
      assert Checks.changes(dir, base) == []
    end

    test "the deps, build and runtime directories' .gitignore files are not tampering", %{
      dir: dir,
      base: base
    } do
      for p <- ~w(harness/deps/ash/.gitignore harness/_build/test/lib/x/.gitignore
                  deps/y/.gitignore _build/z/.gitignore .harness/shell/.gitignore
                  harness/tmp/Mod/test/.gitignore) do
        put!(dir, p, "*\n")
      end

      assert Checks.tampered(dir) == []
      assert Checks.changes(dir, base) == []
    end

    test "a real change beside a vendor worktree's .gitignore is just that change", %{
      dir: dir,
      base: base
    } do
      put!(dir, "vendor/ash_judgments/.gitignore", "/_build/\n")
      File.write!(Path.join(dir, "harness/lib/a.ex"), "changed\n")

      assert Checks.changes(dir, base) == [%{"path" => "harness/lib/a.ex", "op" => "modify"}]
    end

    for loc <-
          ~w(harness/lib harness/lib/harness harness/test harness/priv harness/config scripts) do
      @loc loc
      test "an untracked .gitignore in #{loc} that hides a new file is tampering", %{
        dir: dir,
        base: base
      } do
        put!(dir, "#{@loc}/.gitignore", "hidden.ex\n")
        put!(dir, "#{@loc}/hidden.ex", "x\n")
        # the .gitignore itself is the one visible entry; the file it hides is not
        refute "#{@loc}/hidden.ex" in paths_of_status(dir), "premise: git status hides the file"

        assert "gitignore:#{@loc}/.gitignore" in Checks.tampered(dir)
        assert tampered?(Checks.changes(dir, base))
      end
    end

    test "an untracked root .gitignore that hides a new file is tampering", %{
      dir: dir,
      base: base
    } do
      git!(dir, ["rm", "-q", "--cached", ".gitignore"])
      put!(dir, ".gitignore", "harness/lib/new.ex\n")
      put!(dir, "harness/lib/new.ex", "new\n")
      refute "harness/lib/new.ex" in paths_of_status(dir), "premise: git status hides the file"

      assert "gitignore:.gitignore" in Checks.tampered(dir)
      assert tampered?(Checks.changes(dir, base))
    end

    test "a root .gitignore line that hides a new file is tampering (the tracked file edited)", %{
      dir: dir,
      base: base
    } do
      File.write!(Path.join(dir, ".gitignore"), "harness/lib/new.ex\n", [:append])
      put!(dir, "harness/lib/new.ex", "new\n")
      refute "harness/lib/new.ex" in paths_of_status(dir), "premise: git status hides the file"

      assert Checks.tampered(dir) == ["gitignore:.gitignore"]
      assert tampered?(Checks.changes(dir, base))
    end

    test "a .gitignore in a directory that only borrows a setup directory's name is tampering", %{
      dir: dir,
      base: base
    } do
      for d <- ~w(harness/lib/deps harness/lib/tmp harness/test/_build harness/lib/vendor/x
                  vendor harness/vendor/x harness/lib/.harness) do
        file = Path.join(dir, "#{d}/.gitignore")
        put!(dir, "#{d}/.gitignore", "hidden.ex\n")
        found = Checks.tampered(dir)
        assert "gitignore:#{d}/.gitignore" in found, "#{d}: #{inspect(found)}"
        File.rm!(file)
        File.rmdir(Path.dirname(file))
      end

      assert Checks.changes(dir, base) == []
    end
  end

  describe "what a test run leaves behind" do
    test "untracked interpreter and runner caches are not changes", %{dir: dir, base: base} do
      for path <- [
            "harness/lib/__pycache__/a.cpython-313.pyc",
            ".pytest_cache/v/cache/x",
            "t/s.pyc"
          ] do
        File.mkdir_p!(Path.dirname(Path.join(dir, path)))
        File.write!(Path.join(dir, path), "x")
      end

      assert Checks.changes(dir, base) == []
    end

    test "an edit next to a cache still shows, and a tracked file under a cache name does too",
         %{dir: dir, base: base} do
      File.mkdir_p!(Path.join(dir, "harness/lib/__pycache__"))
      File.write!(Path.join(dir, "harness/lib/__pycache__/a.pyc"), "x")
      File.write!(Path.join(dir, "harness/lib/a.ex"), "edited\n")
      assert paths(Checks.changes(dir, base)) == ["harness/lib/a.ex"]

      File.write!(Path.join(dir, "harness/lib/__pycache__/tracked.txt"), "t")
      git!(dir, ["add", "-f", "harness/lib/__pycache__/tracked.txt"])
      assert "harness/lib/__pycache__/tracked.txt" in paths(Checks.changes(dir, base))
    end

    test "a cache name does not hide tampering", %{dir: dir, base: base} do
      File.mkdir_p!(Path.join(dir, "__pycache__"))
      File.write!(Path.join(dir, ".gitignore"), "__pycache__/\n")
      assert tampered?(Checks.changes(dir, base))
    end
  end

  test "when git cannot say, there is no answer (unknown never passes)", %{dir: dir} do
    File.rm_rf!(Path.join(dir, ".git"))
    assert Checks.changes(dir, nil) == nil
  end
end
