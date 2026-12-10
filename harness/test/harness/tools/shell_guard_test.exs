defmodule Harness.Tools.ShellGuardTest do
  @moduledoc """
  The coding kit's `shell` tool is confined to its workspace (`Harness.Tools.ShellGuard`):
  absolute paths outside the root, `..` that leaves it (including `..` taken after a symlink,
  which the operating system resolves physically), and an absolute path in an option value are
  refused with a message that names the rule; paths inside the root, and into the public
  dependencies the workspace links, are allowed.

  Layout built per test: a workspace root with `lib/x.ex`, a `vendor/pub` link and a
  `harness/deps` link into a directory outside it, and a secret file beside both targets
  (standing for the pristine checkout's `harness/missions`).
  """

  use ExUnit.Case, async: true

  alias Harness.Tools.Kit
  alias Harness.Tools.ShellGuard

  setup do
    base = Harness.TestTmp.dir("shell_guard")
    root = Path.join(base, "wt")
    outside = Path.join(base, "pristine")

    File.mkdir_p!(Path.join(root, "lib"))
    File.mkdir_p!(Path.join(root, "vendor"))
    File.mkdir_p!(Path.join(root, "harness"))
    File.mkdir_p!(Path.join(outside, "vendor_pub/lib"))
    File.mkdir_p!(Path.join(outside, "deps_dir"))
    File.mkdir_p!(Path.join(outside, "missions"))
    File.write!(Path.join(root, "lib/x.ex"), "defmodule X do\nend\n")
    File.write!(Path.join(outside, "vendor_pub/lib/pub.ex"), "defmodule Pub do\nend\n")
    File.write!(Path.join(outside, "secret.txt"), "the answer\n")
    File.write!(Path.join(outside, "missions/check.exs"), "# Check for f1-note-priority\n")
    File.ln_s!(Path.join(outside, "vendor_pub"), Path.join(root, "vendor/pub"))
    File.ln_s!(Path.join(outside, "deps_dir"), Path.join(root, "harness/deps"))

    {_, 0} = System.cmd("git", ["init", "-q", root])
    on_exit(fn -> File.rm_rf!(base) end)
    {:ok, root: root, outside: outside}
  end

  defp refused?(root, command) do
    case ShellGuard.check(root, command) do
      {:error, {:not_allowed, message}} -> {true, message}
      :ok -> false
    end
  end

  describe "allowed" do
    test "commands that stay in the workspace", %{root: root} do
      for command <- [
            "ls",
            "ls lib",
            "cat lib/x.ex",
            "rg defmodule lib",
            "git status",
            "git diff --stat",
            "mix test test/foo_test.exs:12",
            "find . -name *.ex",
            "cat lib/../lib/x.ex",
            "tail -n 5 lib/x.ex"
          ] do
        assert ShellGuard.check(root, command) == :ok, command
      end
    end

    test "an absolute path inside the root", %{root: root} do
      assert ShellGuard.check(root, "cat #{root}/lib/x.ex") == :ok
      assert ShellGuard.check(root, "ls #{root}") == :ok
    end

    test "the public dependencies the workspace links", %{root: root} do
      assert ShellGuard.check(root, "cat vendor/pub/lib/pub.ex") == :ok
      assert ShellGuard.check(root, "ls vendor/pub/lib") == :ok
      assert ShellGuard.check(root, "ls harness/deps") == :ok
    end

    test "a search pattern in a character class, and a rev:path argument", %{root: root} do
      assert ShellGuard.check(root, "rg '[/]api' lib") == :ok
      assert ShellGuard.check(root, "git show HEAD:lib/x.ex") == :ok
    end

    test "an empty or unparseable command is the kit's to refuse", %{root: root} do
      assert ShellGuard.check(root, "") == :ok
      assert ShellGuard.check(root, "cat 'unclosed") == :ok
      assert ShellGuard.check(root, nil) == :ok
    end
  end

  describe "refused" do
    test "an absolute path outside the workspace, with a message that names the rule", %{
      root: root
    } do
      assert {true, message} = refused?(root, "cat /etc/hostname")
      assert message =~ "outside the workspace"
      assert message =~ "relative"
      assert {true, _} = refused?(root, "ls /workspace")
      assert {true, _} = refused?(root, "find /workspace -name f3.exs")
      assert {true, _} = refused?(root, "rg secret /")
    end

    test "an absolute path in an option value", %{root: root} do
      assert {true, _} = refused?(root, "rg --ignore-file=/etc/passwd foo lib")
      assert {true, _} = refused?(root, "git --git-dir=/elsewhere/.git log")
    end

    test ".. that leaves the workspace", %{root: root, outside: outside} do
      assert {true, _} = refused?(root, "cat ../pristine/secret.txt")
      assert {true, _} = refused?(root, "ls ..")
      assert {true, _} = refused?(root, "cat lib/../../pristine/secret.txt")
      assert {true, _} = refused?(root, "cat #{outside}/secret.txt")
    end

    test ".. taken after a symlink, which the system resolves physically", %{root: root} do
      # vendor/pub is a link to <outside>/vendor_pub: ".." from it is <outside>, not the root.
      assert {true, _} = refused?(root, "cat vendor/pub/../secret.txt")
      assert {true, _} = refused?(root, "cat harness/deps/../missions/check.exs")
      # The lexical collapse the file tools use stays inside the root; the system does not:
      assert Path.expand("vendor/pub/../secret.txt", root) == Path.join(root, "vendor/secret.txt")
    end

    test "a link inside the root that points somewhere else", %{root: root, outside: outside} do
      File.ln_s!(outside, Path.join(root, "sneaky"))
      assert {true, _} = refused?(root, "cat sneaky/secret.txt")
      assert {true, _} = refused?(root, "ls sneaky")
    end

    test "git rev:path with a path that leaves the workspace", %{root: root} do
      assert {true, _} = refused?(root, "git show HEAD:../pristine/secret.txt")
    end

    test "a search pattern that begins with /", %{root: root} do
      assert {true, message} = refused?(root, "rg '/foo' lib")
      assert message =~ "[/]api"
    end

    test "cd to an absolute path or out of the workspace", %{root: root} do
      assert {true, _} = refused?(root, "cd /")
      assert {true, _} = refused?(root, "cd ..")
      assert ShellGuard.check(root, "cd lib") == :ok
    end

    test "relative paths are judged from the shell's current directory", %{root: root} do
      File.mkdir_p!(Path.join(root, ".harness/shell"))
      File.write!(Path.join(root, ".harness/shell/cwd"), "lib")
      # From lib/, ".." is the root (allowed) and "../.." leaves it.
      assert ShellGuard.check(root, "cat ../lib/x.ex") == :ok
      assert {true, _} = refused?(root, "cat ../../pristine/secret.txt")
    end
  end

  describe "through the kit" do
    test "an allowed command runs; a refused one is a tool error that names the rule", %{
      root: root
    } do
      assert {:ok, %{exit_status: 0, output: output}} =
               Kit.execute(root, "shell", %{"command" => "ls lib"})

      assert output =~ "x.ex"

      assert {:error, {:not_allowed, message}} =
               Kit.execute(root, "shell", %{"command" => "cat /etc/hostname"})

      assert message =~ "outside the workspace"
    end

    test "the symlink traversal is refused before anything runs", %{root: root} do
      assert {:error, {:not_allowed, _}} =
               Kit.execute(root, "shell", %{"command" => "cat harness/deps/../missions/check.exs"})
    end
  end
end
