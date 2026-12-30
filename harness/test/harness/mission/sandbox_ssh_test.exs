defmodule Harness.Mission.Sandbox.SshTest do
  @moduledoc """
  The SSH transport over an injected runner function (no network): the request
  line and bundle on stdin, submit/wait/cancel/checks, refusal mapping,
  `deps_mismatch` as "the check did not run" with an actionable message, and the
  adapter's optional schema-2 keys (`failures`, `image_source`) with and without.
  """
  use ExUnit.Case, async: false

  alias Harness.Mission.Sandbox
  alias Harness.Mission.Sandbox.Ssh

  setup do
    ScriptedTransport.put(sent: [], result_extra: %{}, checks: :unknown)
    prior_ssh = Application.get_env(:harness, :sandbox_ssh)
    prior_transport = Application.get_env(:harness, :sandbox_transport)
    prior_checks = Application.get_env(:harness, :sandbox_checks)

    root = Harness.TestTmp.dir("sandbox-ssh")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "lib/keep.txt"), "keep\n")

    for args <- [
          ["init", "-q", "-b", "main"],
          ["add", "."],
          ["-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", "base"]
        ] do
      {_, 0} = System.cmd("git", ["-C", root | args], stderr_to_stdout: true)
    end

    on_exit(fn ->
      if prior_ssh,
        do: Application.put_env(:harness, :sandbox_ssh, prior_ssh),
        else: Application.delete_env(:harness, :sandbox_ssh)

      if prior_transport,
        do: Application.put_env(:harness, :sandbox_transport, prior_transport),
        else: Application.delete_env(:harness, :sandbox_transport)

      if prior_checks,
        do: Application.put_env(:harness, :sandbox_checks, prior_checks),
        else: Application.delete_env(:harness, :sandbox_checks)

      File.rm_rf!(root)
    end)

    %{root: root}
  end

  defp configure!(runner) do
    dir = Harness.TestTmp.dir("sandbox-ssh-cfg")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "key"), "fake")
    File.write!(Path.join(dir, "known_hosts"), "fake\n")

    Application.put_env(:harness, :sandbox_ssh, %{
      host: "runner.invalid",
      port: 22,
      user: "sbx-gate",
      identity_file: Path.join(dir, "key"),
      known_hosts_file: Path.join(dir, "known_hosts"),
      runner: runner
    })
  end

  defp request(id) do
    bundle = Path.join(System.tmp_dir!(), "ssh-test-bundle-" <> id)
    File.write!(bundle, "BUNDLE-BYTES-" <> id)

    %{
      "request_id" => id,
      "commit" => String.duplicate("a", 40),
      "source_sha256" => String.duplicate("b", 64),
      "bundle" => bundle,
      "check" => "test",
      "deadline_s" => 600
    }
  end

  defp result(id, extra \\ %{}) do
    Map.merge(
      %{
        "schema" => 2,
        "request_id" => id,
        "commit" => String.duplicate("a", 40),
        "check" => "test",
        "state" => "passed",
        "error" => nil,
        "exit_code" => 0,
        "reported" => %{"total" => 3, "passed" => 3, "failed" => 0},
        "destroyed" => true,
        "left_behind" => []
      },
      extra
    )
  end

  test "submit sends exactly the contract's line and the bundle, then polls wait" do
    id = String.duplicate("1", 32)
    req = request(id)
    parent = self()

    configure!(fn args, input ->
      send(parent, {:call, args, input})

      case args do
        ["submit"] -> {id <> "\n", 0}
        ["wait", ^id, _] -> {Jason.encode!(result(id)), 0}
      end
    end)

    assert {:ok, %{"state" => "passed"}} = Ssh.submit(req)

    assert_received {:call, ["submit"], input}
    [line, rest] = :binary.split(input, "\n")
    assert String.ends_with?(line, "}")

    decoded = Jason.decode!(line)

    assert Map.keys(decoded) |> Enum.sort() ==
             ~w(check commit deadline_s request_id source_sha256)

    refute Map.has_key?(decoded, "bundle")
    assert rest == "BUNDLE-BYTES-" <> id
    assert_received {:call, ["wait", ^id, "60"], ""}
  end

  test "wait keeps polling on exit 3 (still running) until the result arrives" do
    id = String.duplicate("2", 32)
    req = request(id)
    counter = :counters.new(1, [])

    configure!(fn
      ["submit"], _ ->
        {id <> "\n", 0}

      ["wait", ^id, _], _ ->
        :counters.add(counter, 1, 1)

        if :counters.get(counter, 1) < 3 do
          {"", 3}
        else
          {Jason.encode!(result(id)), 0}
        end
    end)

    assert {:ok, %{"state" => "passed"}} = Ssh.submit(req)
    assert :counters.get(counter, 1) == 3
  end

  test "a refusal (exit 2) maps to {:error, {kind, message}} with actionable deps_mismatch" do
    id = String.duplicate("3", 32)
    req = request(id)

    for {kind, detail} <- [
          {"unknown_check", "no such check on this runner"},
          {"duplicate", "request_id was used; wait on it instead"},
          {"bad_request", "source_sha256 must be 64 lower-case hex digits"}
        ] do
      body =
        Jason.encode!(%{"state" => "refused", "error" => %{"kind" => kind, "detail" => detail}})

      configure!(fn ["submit"], _ -> {body, 2} end)

      assert {:error, {^kind, message}} = Ssh.submit(req)
      assert message =~ detail
    end

    # deps_mismatch explained for a person.
    assert Ssh.explain("deps_mismatch", "x") =~ "mix.lock differs"
    assert Ssh.explain("deps_mismatch", "x") =~ "build a new image"
  end

  test "checks: the catalogue when answered, :unknown when the runner refuses the word" do
    configure!(fn ["checks"], "" ->
      {Jason.encode!(%{"checks" => %{"test" => %{"image_source" => nil}}}), 0}
    end)

    assert {:ok, %{"test" => %{"image_source" => nil}}} = Ssh.checks()

    configure!(fn ["checks"], "" ->
      {Jason.encode!(%{"state" => "refused", "error" => %{"kind" => "bad_request"}}), 2}
    end)

    assert Ssh.checks() == :unknown
  end

  test "cancel answers :ok on exit 0 and an error otherwise" do
    configure!(fn ["cancel", _id], "" -> {"", 0} end)
    assert Ssh.cancel(String.duplicate("4", 32)) == :ok

    configure!(fn ["cancel", _id], "" -> {"boom", 1} end)
    assert {:error, {:runner_error, message}} = Ssh.cancel(String.duplicate("4", 32))
    assert message =~ "cancel exited 1"
  end

  test "warnings on stderr never spoil the answer; they appear in an error message" do
    id = String.duplicate("6", 32)
    req = request(id)

    configure!(fn
      ["submit"], _ ->
        {id <> "\n", 0, "** WARNING: connection is not using a post-quantum key exchange\n"}

      ["wait", ^id, _], _ ->
        {Jason.encode!(result(id)), 0, "** WARNING: x\n"}
    end)

    assert {:ok, %{"state" => "passed"}} = Ssh.submit(req)

    configure!(fn ["submit"], _ -> {"", 1, "ssh: connect failed"} end)
    assert {:error, {:runner_error, message}} = Ssh.submit(req)
    assert message =~ "submit exited 1"
    assert message =~ "stderr: ssh: connect failed"
  end

  test "lost connection: wait retries on 255, submit 255 waits on the id, bound gives up and cancels" do
    id = String.duplicate("7", 32)
    req = request(id)
    counter = :counters.new(1, [])

    configure!(fn
      ["submit"], _ ->
        {id <> "\n", 0}

      ["wait", ^id, _], _ ->
        :counters.add(counter, 1, 1)
        if :counters.get(counter, 1) == 1, do: {"", 255}, else: {Jason.encode!(result(id)), 0}
    end)

    assert {:ok, %{"state" => "passed"}} = Ssh.submit(req)
    assert :counters.get(counter, 1) == 2

    # submit's ssh dies after the runner accepted: wait on the id.
    configure!(fn
      ["submit"], _ -> {"", 255}
      ["wait", ^id, _], _ -> {Jason.encode!(result(id)), 0}
    end)

    assert {:ok, %{"state" => "passed"}} = Ssh.submit(req)

    # wait keeps failing with 255: pauses grow (10, 20, 40 ms) and the streak
    # gives up after the bad budget, cancelling the run (cancel answered :ok).
    parent = self()
    :counters.put(counter, 1, 0)

    configure!(fn
      ["submit"], _ ->
        {id <> "\n", 0}

      ["wait", ^id, _], _ ->
        :counters.add(counter, 1, 1)
        {"", 255}

      ["cancel", ^id], _ ->
        send(parent, :cancelled)
        {"{}", 0}
    end)

    Application.put_env(
      :harness,
      :sandbox_ssh,
      Map.merge(Ssh.config(), %{
        wait_slack_s: 0,
        retry_pause_ms: 10,
        max_pause_ms: 40,
        max_bad_ms: 50
      })
    )

    req1 = Map.put(req, "deadline_s", 1)
    assert {:error, {:runner_error, message}} = Ssh.submit(req1)
    assert message =~ "ssh could not reach the runner"
    assert message =~ "4 attempts"
    assert message =~ "the run was cancelled"
    assert :counters.get(counter, 1) == 4
    assert_received :cancelled
  end

  test "fatal ssh errors end it at once; a failing cancel is never called cancelled" do
    id = String.duplicate("9", 32)
    req = request(id)
    parent = self()

    # Host key verification failed at submit: no wait, no cancel, stderr in the message.
    configure!(fn
      ["submit"], _ ->
        {"", 255, "Host key verification failed.\n"}

      ["wait" | _], _ ->
        send(parent, :waited)
        {"", 255, "Host key verification failed.\n"}

      ["cancel" | _], _ ->
        send(parent, :cancelled)

        {"", 255, "Host key verification failed.\n"}
    end)

    assert {:error, {:runner_error, message}} = Ssh.submit(req)
    assert message =~ "ssh could not reach the runner"
    assert message =~ "Host key verification failed"
    refute message =~ "cancelled"
    refute_received :waited
    refute_received :cancelled

    # Permission denied at wait after the submit was accepted: immediate, with
    # stderr in the message, and the cancel failed so the message says so.
    configure!(fn
      ["submit"], _ ->
        {id <> "\n", 0}

      ["wait", ^id, _], _ ->
        {"", 255, "sbx@runner: Permission denied (publickey).\n"}

      ["cancel", ^id], _ ->
        {"", 255, "sbx@runner: Permission denied (publickey).\n"}
    end)

    assert {:error, {:runner_error, message}} = Ssh.submit(req)
    assert message =~ "Permission denied"
    refute message =~ "the run was cancelled"
    assert message =~ "the cancel failed"
  end

  test "a real answer resets the consecutive 255 count" do
    id = String.duplicate("4", 32)
    req = request(id)

    Application.put_env(
      :harness,
      :sandbox_ssh,
      Map.merge(Ssh.config(), %{
        wait_slack_s: 0,
        retry_pause_ms: 10,
        max_pause_ms: 40,
        max_bad_ms: 50
      })
    )

    # With a tight budget the result still arrives because exit 3 resets the count.
    calls = :counters.new(1, [])

    configure!(fn
      ["submit"], _ ->
        {id <> "\n", 0}

      ["wait", ^id, _], _ ->
        :counters.add(calls, 1, 1)

        case :counters.get(calls, 1) do
          n when n <= 2 -> {"", 255}
          3 -> {"", 3}
          n when n <= 5 -> {"", 255}
          _ -> {Jason.encode!(result(id)), 0}
        end
    end)

    assert {:ok, %{"state" => "passed"}} = Ssh.submit(req)
    assert :counters.get(calls, 1) == 6
  end

  test "odd failure rows are dropped; output is capped at 4000 bytes with the heading kept" do
    ScriptedTransport.put(
      result_extra: %{
        "state" => "failed",
        "exit_code" => 2,
        "failures" =>
          [%{"module" => %{"a" => 1}, "name" => ["x"], "text" => %{"c" => 3}}, 7] ++
            for(
              i <- 1..30,
              do: %{"module" => "M", "name" => "n#{i}", "text" => String.duplicate("z", 5000)}
            )
      }
    )

    Application.put_env(:harness, :sandbox_transport, ScriptedTransport)
    Application.put_env(:harness, :sandbox_checks, %{"suite" => "mix test"})

    root = Harness.TestTmp.dir("sandbox-ssh-odd")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "lib/keep.txt"), "k\n")

    for args <- [
          ["init", "-q", "-b", "main"],
          ["add", "."],
          ["-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", "base"]
        ] do
      {_, 0} = System.cmd("git", ["-C", root | args], stderr_to_stdout: true)
    end

    on_exit(fn -> File.rm_rf!(root) end)

    record =
      Sandbox.run_check(root, %{"id" => "sb-ssh-7", "check" => "suite", "deadline_s" => 60})

    assert record["sandbox"]["state"] == "failed"
    # 20 rows kept, each text at most 2000 chars; the odd rows were dropped.
    assert length(record["sandbox"]["failures"]) == 20
    assert Enum.all?(record["sandbox"]["failures"], &(String.length(&1["text"]) == 2000))
    assert Enum.all?(record["sandbox"]["failures"], &is_binary(&1["module"]))

    # Output capped at 4,000 bytes, cut from the end, heading kept at the front.
    assert byte_size(record["output"]) <= 4000
    assert String.starts_with?(record["output"], "\nuntrusted failure output")
  end

  test "the candidate ref is a flat branch name, so a branch called sandbox is no obstacle", %{
    root: root
  } do
    {_, 0} = System.cmd("git", ["-C", root, "branch", "sandbox"], stderr_to_stdout: true)

    configure!(fn
      ["checks"], _ ->
        {"", 2}

      ["submit"], input ->
        {branches, 0} =
          System.cmd("git", ["-C", root, "branch", "--list", "harness-sandbox-*"],
            stderr_to_stdout: true
          )

        send(self(), {:branches, branches})

        line = input |> String.split("\n", parts: 2) |> hd() |> Jason.decode!()
        Process.put(:sbx_commit, Map.fetch!(line, "commit"))
        {Map.fetch!(line, "request_id") <> "\n", 0}

      ["wait", wait_id, _], _ ->
        {Jason.encode!(result(wait_id, %{"commit" => Process.get(:sbx_commit)})), 0}
    end)

    Application.put_env(:harness, :sandbox_transport, Ssh)
    Application.put_env(:harness, :sandbox_checks, %{})

    assert %{"sandbox" => %{"state" => "passed"}} =
             Sandbox.run_check(root, %{"id" => "sb-ssh-8", "check" => "test", "deadline_s" => 60})

    assert_received {:branches, branches}
    assert branches =~ "harness-sandbox-"
  end

  test "the sandbox candidate tree equals the reviewed diff tree, caches and force-added included",
       %{root: root} do
    git_file = fn path, text ->
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), text)
    end

    git_file.(".gitignore", "local/\n")
    commit_files!(root, ".gitignore")
    base = git!(root, ["rev-parse", "HEAD"])

    Application.put_env(:harness, :sandbox_transport, ScriptedTransport)
    Application.put_env(:harness, :sandbox_checks, %{"suite" => "mix test"})

    tree_equal = fn ->
      ScriptedTransport.put(
        result_extra: %{"failures" => [], "image_source" => nil},
        sent: []
      )

      record =
        Sandbox.run_check(root, %{"id" => "sb-ssh-9", "check" => "suite", "deadline_s" => 60})

      {:ok, diff} = Harness.Drive.Diff.read(root, base)
      assert record["sandbox"]["tested_tree"] == diff.tree
    end

    git_file.("a.txt", "a")
    tree_equal.()

    git_file.("__pycache__/x.pyc", "c")
    tree_equal.()

    File.rm_rf!(Path.join(root, "__pycache__"))
    git_file.("local/k", "k")
    {_, 0} = System.cmd("git", ["-C", root, "add", "-f", "local/k"], stderr_to_stdout: true)
    tree_equal.()
  end

  defp commit_files!(root, file) do
    git!(root, ["add", "-A"])

    git!(root, [
      "-c",
      "user.name=t",
      "-c",
      "user.email=t@example.com",
      "commit",
      "-qm",
      "x " <> file
    ])
  end

  test "a cache the agent committed is dropped when the workspace base is passed to run_check", %{
    root: root
  } do
    git_file = fn path, text ->
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), text)
    end

    base = git!(root, ["rev-parse", "HEAD"])

    # the agent commits a cache file and a normal change
    git_file.("__pycache__/x.pyc", "c")
    git_file.("a.txt", "a")
    commit_files!(root, "agent")

    Application.put_env(:harness, :sandbox_transport, ScriptedTransport)
    Application.put_env(:harness, :sandbox_checks, %{"suite" => "mix test"})

    {:ok, diff} = Harness.Drive.Diff.read(root, base)

    ScriptedTransport.put(result_extra: %{"failures" => [], "image_source" => nil}, sent: [])

    record =
      Sandbox.run_check(root, %{
        "id" => "sb-ssh-10",
        "check" => "suite",
        "deadline_s" => 60,
        "base" => base
      })

    assert record["sandbox"]["tested_tree"] == diff.tree

    # Without a base the cache is also dropped: a run_check given no base never
    # treats a committed cache as tracked.
    ScriptedTransport.put(result_extra: %{"failures" => [], "image_source" => nil}, sent: [])

    record_nobase =
      Sandbox.run_check(root, %{"id" => "sb-ssh-11", "check" => "suite", "deadline_s" => 60})

    assert record_nobase["sandbox"]["tested_tree"] == diff.tree
  end

  test "a cache the base tracks is kept in the candidate tree when the base is passed", %{
    root: root
  } do
    git_file = fn path, text ->
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), text)
    end

    git_file.("lib/__pycache__/fixture.txt", "tracked\n")
    commit_files!(root, "tracked cache")
    base = git!(root, ["rev-parse", "HEAD"])

    git_file.("a.txt", "a")

    Application.put_env(:harness, :sandbox_transport, ScriptedTransport)
    Application.put_env(:harness, :sandbox_checks, %{"suite" => "mix test"})

    {:ok, diff} = Harness.Drive.Diff.read(root, base)

    ScriptedTransport.put(result_extra: %{"failures" => [], "image_source" => nil}, sent: [])

    record =
      Sandbox.run_check(root, %{
        "id" => "sb-ssh-12",
        "check" => "suite",
        "deadline_s" => 60,
        "base" => base
      })

    assert record["sandbox"]["tested_tree"] == diff.tree
  end

  test "an SSH log with no head or tail reports its bytes_seen" do
    ScriptedTransport.put(
      result_extra: %{
        "failures" => [],
        "image_source" => nil,
        "log" => %{"bytes_seen" => 123, "bytes_kept" => 123, "sha256" => "abcdef"}
      },
      sent: []
    )

    Application.put_env(:harness, :sandbox_transport, ScriptedTransport)
    Application.put_env(:harness, :sandbox_checks, %{"suite" => "mix test"})

    root = Harness.TestTmp.dir("sandbox-ssh-log")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "lib/keep.txt"), "k\n")

    for args <- [
          ["init", "-q", "-b", "main"],
          ["add", "."],
          ["-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", "base"]
        ] do
      {_, 0} = System.cmd("git", ["-C", root | args], stderr_to_stdout: true)
    end

    on_exit(fn -> File.rm_rf!(root) end)

    record =
      Sandbox.run_check(root, %{"id" => "sb-ssh-log", "check" => "suite", "deadline_s" => 60})

    assert record["output"] == "log not fetched (123 bytes, sha256 abcdef)"
  end

  test "no configuration is a runner_error, never a run" do
    Application.delete_env(:harness, :sandbox_ssh)
    req = request(String.duplicate("5", 32))

    assert {:error, {:runner_error, message}} = Ssh.submit(req)
    assert message =~ "not configured"
    assert Ssh.checks() == :unknown
  end

  # --- the adapter's optional schema-2 keys and the preflight gate -----------

  test "failures and image_source are carried when present, absent otherwise", %{root: root} do
    ScriptedTransport.put(
      result_extra: %{
        "failures" => [
          %{"module" => "ProofTest", "name" => "test sound", "text" => "Assertion: 1 == 2"},
          %{"module" => "OtherTest", "name" => "setup_all", "text" => "boom"}
        ],
        "image_source" => %{"repository" => "example/repo", "commit" => String.duplicate("c", 40)}
      }
    )

    Application.put_env(:harness, :sandbox_transport, ScriptedTransport)
    Application.put_env(:harness, :sandbox_checks, %{"suite" => "mix test"})

    record =
      Sandbox.run_check(root, %{"id" => "sb-ssh-1", "check" => "suite", "deadline_s" => 60})

    assert record["sandbox"]["state"] == "passed"

    assert record["sandbox"]["failures"] == [
             %{"module" => "ProofTest", "name" => "test sound", "text" => "Assertion: 1 == 2"},
             %{"module" => "OtherTest", "name" => "setup_all", "text" => "boom"}
           ]

    assert record["sandbox"]["image_source"]["commit"] == String.duplicate("c", 40)
    assert record["sandbox"]["failures_untrusted"] == true
    assert record["output"] =~ "untrusted failure output"
    assert record["output"] =~ "ProofTest test sound: Assertion: 1 == 2"

    # Without the keys: empty list, nil source, no untrusted section.
    ScriptedTransport.put(result_extra: %{})

    record =
      Sandbox.run_check(root, %{"id" => "sb-ssh-2", "check" => "suite", "deadline_s" => 60})

    assert record["sandbox"]["failures"] == []
    assert record["sandbox"]["image_source"] == nil
    refute record["output"] =~ "untrusted failure output"
  end

  test "a result with state error deps_mismatch is no verdict, never a failed test, with a message" do
    ScriptedTransport.put(
      result_extra: %{
        "state" => "error",
        "error" => %{"kind" => "deps_mismatch"}
      }
    )

    Application.put_env(:harness, :sandbox_transport, ScriptedTransport)
    Application.put_env(:harness, :sandbox_checks, %{"suite" => "mix test"})

    root = Harness.TestTmp.dir("sandbox-ssh-deps")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "lib/keep.txt"), "k\n")

    for args <- [
          ["init", "-q", "-b", "main"],
          ["add", "."],
          ["-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", "base"]
        ] do
      {_, 0} = System.cmd("git", ["-C", root | args], stderr_to_stdout: true)
    end

    on_exit(fn -> File.rm_rf!(root) end)

    assert Sandbox.run_check(root, %{"id" => "sb-ssh-3", "check" => "suite"}) == nil

    assert Sandbox.no_verdict_message(%{
             "state" => "error",
             "error" => %{"kind" => "deps_mismatch"}
           }) =~
             "mix.lock differs"
  end

  test "preflight refuses a deadline over the maximum and a differing mix.lock before upload",
       %{root: root} do
    # A repo with two commits carrying different mix.lock files.
    commit!(root, "mix.lock", "%{a: 1}\n")
    base_sha = git!(root, ["rev-parse", "HEAD"])
    commit!(root, "mix.lock", "%{a: 2}\n")

    Application.put_env(:harness, :sandbox_transport, ScriptedTransport)
    Application.put_env(:harness, :sandbox_checks, %{"suite" => "mix test"})

    # The image was built from base_sha (older lock): differs from the worktree's.
    ScriptedTransport.put(
      checks:
        {:ok,
         %{
           "suite" => %{
             "max_deadline_s" => 300,
             "image_source" => %{"repository" => "example/repo", "commit" => base_sha}
           }
         }},
      submitted: 0
    )

    assert Sandbox.run_check(root, %{"id" => "sb-ssh-4", "check" => "suite", "deadline_s" => 60}) ==
             nil

    assert ScriptedTransport.sent() == []

    # Deadline over the check's maximum: refused before upload too.
    ScriptedTransport.put(checks: {:ok, %{"suite" => %{"max_deadline_s" => 30}}})

    assert Sandbox.run_check(root, %{"id" => "sb-ssh-5", "check" => "suite", "deadline_s" => 600}) ==
             nil

    assert ScriptedTransport.sent() == []

    # Matching lock: the check is submitted.
    ScriptedTransport.put(
      checks:
        {:ok,
         %{
           "suite" => %{
             "max_deadline_s" => 600,
             "image_source" => %{
               "repository" => "example/repo",
               "commit" => git!(root, ["rev-parse", "HEAD"])
             }
           }
         }}
    )

    assert %{"sandbox" => %{"state" => "passed"}} =
             Sandbox.run_check(root, %{"id" => "sb-ssh-6", "check" => "suite", "deadline_s" => 60})

    assert ScriptedTransport.sent() != []
  end

  defp commit!(root, file, text) do
    File.mkdir_p!(Path.dirname(Path.join(root, file)))
    File.write!(Path.join(root, file), text)
    git!(root, ["add", "-A"])

    git!(root, [
      "-c",
      "user.name=t",
      "-c",
      "user.email=t@example.com",
      "commit",
      "-qm",
      "x " <> file
    ])
  end

  defp git!(root, args) do
    {out, 0} = System.cmd("git", ["-C", root | args], stderr_to_stdout: true)
    String.trim(out)
  end
end

defmodule ScriptedTransport do
  @moduledoc false
  @behaviour Harness.Mission.Sandbox.Transport

  @impl true
  def evidence, do: "sandbox"

  @impl true
  def submit(request) do
    put(sent: sent() ++ [request])
    extra = get(:result_extra, %{})

    base = %{
      "request_id" => request["request_id"],
      "commit" => request["commit"],
      "check" => request["check"],
      "state" => "passed",
      "error" => nil,
      "exit_code" => 0,
      "reported" => %{"total" => 1, "passed" => 1, "failed" => 0},
      "destroyed" => true,
      "left_behind" => []
    }

    {:ok, Map.merge(base, extra)}
  end

  @impl true
  def checks, do: get(:checks, :unknown)

  def put(kv) do
    Enum.each(kv, fn {k, v} -> :persistent_term.put({__MODULE__, k}, v) end)
  end

  def sent, do: get(:sent, [])

  defp get(k, d), do: :persistent_term.get({__MODULE__, k}, d)
end
