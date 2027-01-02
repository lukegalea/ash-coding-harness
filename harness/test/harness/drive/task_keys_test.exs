defmodule Harness.Drive.TaskKeysTest do
  @moduledoc """
  The task keys for a task over staged data: `kind`, `data`, `setup`, `envelope` and `base`.
  Refusals first: a key that is missing, malformed or unknown is never read as absent.
  """
  use ExUnit.Case, async: true

  alias Harness.Drive.Task

  @digest "sha256:" <> String.duplicate("ab", 32)

  defp task(front, goal \\ "Model the data.") do
    Task.parse("---\n" <> front <> "\n---\n" <> goal <> "\n")
  end

  defp code(extra), do: "test: sh check.sh\nscope:\n  - lib/**\n" <> extra

  defp refused(front) do
    assert {:error, problems} = task(front)
    Enum.join(problems, " | ")
  end

  describe "data: refused" do
    test "with no digest, as a bare path or as a map without one" do
      assert refused(code("data: data")) =~ "digest"
      assert refused(code("data:\n  path: data")) =~ "digest"
      assert refused(code("data:\n  path: data\n  digest:")) =~ "digest"
    end

    test "with a digest that is not sha256 and 64 lowercase hex digits" do
      for bad <- [
            "md5:4eb90924aaaaaaaaaaaaaaaaaaaaaaaa",
            "sha256:" <> String.duplicate("a", 63),
            "sha256:" <> String.duplicate("A", 64),
            "sha1:" <> String.duplicate("a", 40),
            String.duplicate("a", 64),
            "sha256:" <> String.duplicate("g", 64)
          ] do
        assert refused(code("data:\n  path: data\n  digest: #{bad}")) =~ "digest", bad
      end
    end

    test "with no path, or a path that leaves the repository or needs quoting" do
      assert refused(code("data:\n  digest: #{@digest}")) =~ "path"

      for bad <- ["/srv/data", "../data", "data/../../x", "da ta", "da'ta", "da$ta"] do
        assert refused(code("data:\n  path: #{bad}\n  digest: #{@digest}")) =~ "data path", bad
      end
    end

    test "when a scope glob covers it: the data is read-only" do
      for scope <- ["**", "data/**", "data", "*"] do
        front =
          "test: sh check.sh\nscope:\n  - #{scope}\ndata:\n  path: data\n  digest: #{@digest}"

        assert refused(front) =~ "scope", scope
      end

      front =
        "test: sh check.sh\nscope:\n  - lib/**\n  - data/x/**\ndata:\n  path: data/x\n  digest: #{@digest}"

      assert refused(front) =~ "scope"
    end

    test "with an unknown field, or written as a list" do
      assert refused(code("data:\n  path: data\n  digest: #{@digest}\n  mount: ro")) =~
               "unknown data key"

      assert refused(code("data:\n  - data")) =~ "data"
    end
  end

  describe "check_already_passes" do
    test "a valid documentation or refactoring override is parsed and joins the approved criterion lock" do
      assert {:ok, plain} = task(code(""))
      assert plain.check_already_passes == nil

      for kind <- ["documentation", "refactoring", "regression"] do
        assert {:ok, overridden} = task(code("check_already_passes: #{kind}: explain the change"))

        assert overridden.check_already_passes == %{
                 kind: kind,
                 reason: "explain the change"
               }

        plain_item = Task.to_item(plain, "same-key")
        overridden_item = Task.to_item(overridden, "same-key")
        assert plain_item.criteria_lock != overridden_item.criteria_lock

        assert Enum.any?(overridden_item.criteria, fn criterion ->
                 criterion["check_already_passes"] == %{
                   "kind" => kind,
                   "reason" => "explain the change"
                 }
               end)
      end
    end

    test "refuses an unknown kind, a missing reason and a read-only task" do
      assert refused(code("check_already_passes: refactoring:")) =~ "reason"
      assert refused(code("check_already_passes: refactoring")) =~ "kind and a reason"

      assert refused(code("check_already_passes: cleanup: tidy")) =~
               "documentation, refactoring or regression"

      assert refused(code("check_already_passes:\n  kind: refactoring\n  reason: tidy")) =~
               "one line"

      assert refused("read_only: true\ncheck_already_passes: refactoring: tidy") =~ "read-only"
    end
  end

  describe "fields: refused" do
    test "a scope written as fields, and a key that mixes fields and list items" do
      assert refused("test: true\nscope:\n  lib: x") =~ "scope is a list"
      assert {:error, [msg]} = task(code("data:\n  path: data\n  - other"))
      assert msg =~ "mixes"
      assert {:error, [msg]} = task("test: true\nscope:\n  - lib/**\n  path: x")
      assert msg =~ "mixes"
    end
  end

  describe "kind: refused" do
    test "an ontology task with no data names the data and its digest" do
      problems = refused(code("kind: ontology"))
      assert problems =~ "ontology"
      assert problems =~ "digest"
    end

    test "an ontology task that is read-only, and an unknown kind" do
      assert refused("kind: ontology\nread_only: true\ndata:\n  path: data\n  digest: #{@digest}") =~
               "read-only"

      assert refused(code("kind: dataset")) =~ "kind"
    end
  end

  describe "setup: refused" do
    test "without a command or without a timeout, or as a bare command" do
      assert refused(code("setup:\n  timeout: 600")) =~ "setup"
      assert refused(code("setup:\n  command: mix setup")) =~ "timeout"
      assert refused(code("setup: mix setup")) =~ "setup"
    end

    test "with a timeout that is not a whole number of seconds from 1 to 86400" do
      for bad <- ["0", "-5", "abc", "1.5", "86401", ""] do
        assert refused(code("setup:\n  command: mix setup\n  timeout: #{bad}")) =~ "timeout",
               bad
      end
    end

    test "with an unknown field" do
      assert refused(code("setup:\n  command: mix setup\n  timeout: 60\n  retries: 2")) =~
               "unknown setup key"
    end
  end

  describe "envelope: refused" do
    test "an unknown limit, a value that is not a positive whole number, or no limit at all" do
      assert refused(code("envelope:\n  max_calls: 10")) =~ "unknown envelope key"

      for bad <- ["0", "-1", "ten", "1.5", ""] do
        assert refused(code("envelope:\n  max_tool_calls: #{bad}")) =~ "max_tool_calls", bad
      end

      assert refused(code("envelope:")) =~ "envelope"
      assert refused(code("envelope: 400")) =~ "envelope"
    end
  end

  describe "base: refused" do
    test "a ref git could read as an option, a range, or a name it does not allow" do
      for bad <- [
            "-x",
            "--orphan",
            "a..b",
            "a b",
            "main.lock",
            "main/",
            "a~1",
            "a^",
            "a:b",
            "@{1}"
          ] do
        assert refused(code("base: '#{bad}'")) =~ "base", bad
      end
    end
  end

  describe "the keys, parsed" do
    test "an ontology task reads its data, setup, envelope and base" do
      front = """
      title: Model the loans
      kind: ontology
      test: sh check.sh
      scope:
        - lib/**
        - priv/**
      data:
        path: data/dev
        digest: #{@digest}
      setup:
        command: mix setup
        timeout: 900
      envelope:
        max_tool_calls: 400
        max_prompt_tokens: 20000000
        deadline: 7200
      base: harness/t0123456789
      """

      assert {:ok, task} = task(String.trim_trailing(front))
      assert task.kind == :ontology
      assert task.data == %{path: "data/dev", digest: @digest}
      assert task.setup == %{command: "mix setup", timeout: 900}

      assert task.envelope == [
               max_prompt_tokens: 20_000_000,
               max_tool_calls: 400,
               deadline: 7200
             ]

      assert task.base == "harness/t0123456789"
      assert task.scope == ["lib/**", "priv/**"]
    end

    test "a task without them is a code task with no data, setup, envelope or base" do
      assert {:ok, task} = task(code(""))
      assert task.kind == :code
      assert task.data == nil
      assert task.setup == nil
      assert task.envelope == []
      assert task.base == nil
    end

    test "every foreign corpus task file still parses, as a code task with none of them" do
      files = Path.wildcard("priv/bench/foreign/*/task.md")
      assert length(files) == 9

      for file <- files do
        assert {:ok, %{kind: :code, data: nil, setup: nil, envelope: [], base: nil}} =
                 Task.parse(File.read!(file)),
               file
      end
    end

    test "a read-only question may read data" do
      assert {:ok, %{read_only: true, data: %{path: "data"}}} =
               task("read_only: true\ndata:\n  path: data\n  digest: #{@digest}")
    end
  end

  describe "the item" do
    setup do
      {:ok, task} =
        task(
          code(
            "data:\n  path: data\n  digest: #{@digest}\nenvelope:\n  max_tool_calls: 400\n  deadline: 7200"
          )
        )

      %{task: task}
    end

    test "carries the task's envelope over the defaults", %{task: task} do
      item = Task.to_item(task, "k")
      assert item.max_tool_calls == 400
      assert item.deadline == 7200
      assert item.max_prompt_tokens == Task.envelope()[:max_prompt_tokens]
    end

    test "judges the data unchanged by a locked check that recomputes its digest", %{task: task} do
      item = Task.to_item(task, "k")
      data = Enum.find(item.criteria, &(&1["id"] == "adhoc/k/AC-data"))

      assert [%{"type" => "probe", "check" => "task-data", "command" => command}] =
               data["observe"]

      assert command =~ String.duplicate("ab", 32)
      assert command =~ "'data'"

      other = %{task | data: %{task.data | digest: "sha256:" <> String.duplicate("cd", 32)}}
      refute item.criteria_lock == Task.to_item(other, "k").criteria_lock
    end

    test "a task with no data has no data criterion" do
      {:ok, task} = task(code(""))
      ids = for c <- Task.to_item(task, "k").criteria, do: c["id"]
      assert ids == ["adhoc/k/AC-check", "adhoc/k/AC-scope"]
    end
  end

  describe "a test command with quotes" do
    test "keeps a quote that is part of the command, and unwraps a quoted value" do
      front =
        "test: git commit-tree main^{tree} -m m | git update-ref refs/heads/main \"$(cat)\"" <>
          "\nscope:\n  - lib/**"

      assert {:ok, task} = task(front)

      assert task.test ==
               "git commit-tree main^{tree} -m m | git update-ref refs/heads/main \"$(cat)\""

      assert {:ok, task} = task("test: \"mix test test/notes\"\nscope:\n  - lib/**")
      assert task.test == "mix test test/notes"

      assert {:ok, task} = task("test: 'mix test test/notes'\nscope:\n  - lib/**")
      assert task.test == "mix test test/notes"
    end

    test "an unbalanced quote is kept as written" do
      front = "test: echo \"hello\" >> notes.md\nscope:\n  - lib/**"
      assert {:ok, task} = task(front)
      assert task.test == "echo \"hello\" >> notes.md"
    end
  end
end
