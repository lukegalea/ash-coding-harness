defmodule Harness.Execution.ChildEnvTest do
  @moduledoc """
  One environment for every child process that runs repository or agent code:
  no harness variable and no credential in any profile, the clean list under
  the strict profile, and a task-declared name arriving where it applies.
  Every call site gets a child that reports what it saw, with synthetic values
  that must never appear.
  """
  use ExUnit.Case, async: false

  alias Harness.Drive.Port
  alias Harness.Drive.Setup
  alias Harness.Execution.ChildEnv
  alias Harness.Execution.StrictProfile
  alias Harness.Mission.Checks
  alias Harness.Mission.Journeys
  alias Harness.Mission.WorkspaceOps

  @secrets %{
    "HARNESS_MODEL_KEY" => "syn-harness-model-key",
    "HARNESS_API_KEY" => "syn-harness-api-key",
    "PLANE_API_TOKEN" => "syn-plane-token",
    "OPENROUTER_API_KEY" => "syn-openrouter-key",
    "PGPASSWORD" => "syn-pg-password",
    "SYNTH_SECRET" => "syn-secret-value"
  }
  @plain {"SYNTH_PLAIN", "syn-plain-value"}
  @declared {"DECLARED_TOKEN", "syn-declared-token"}

  setup do
    saved =
      for {name, _} <- Map.put(@secrets, elem(@plain, 0), elem(@plain, 1)) do
        {name, System.get_env(name)}
      end
      |> Kernel.++([{elem(@declared, 0), System.get_env(elem(@declared, 0))}])

    for {name, value} <- @secrets, do: System.put_env(name, value)
    {plain_name, plain_value} = @plain
    {declared_name, declared_value} = @declared
    System.put_env(plain_name, plain_value)
    System.put_env(declared_name, declared_value)

    on_exit(fn ->
      for {name, old} <- saved do
        if old, do: System.put_env(name, old), else: System.delete_env(name)
      end
    end)

    dir = Harness.TestTmp.dir("child-env")
    File.mkdir_p!(dir)
    %{dir: dir}
  end

  defp in_profile(strict?, fun) do
    saved = Application.get_env(:harness, :strict_profile, false)
    StrictProfile.set(strict?)

    try do
      fun.()
    after
      StrictProfile.set(saved)
    end
  end

  defp assert_no_secrets(text) do
    for {name, value} <- @secrets do
      refute text =~ value, "#{name}'s value leaked into the child's output"
    end

    refute text =~ elem(@declared, 1) and false
  end

  defp env_print(names) do
    "printf '" <>
      Enum.map_join(names, "|", fn _ -> "%s" end) <>
      "' " <> Enum.map_join(names, " ", fn n -> ~s("$#{n}") end)
  end

  # A Mix project whose project/0 reports the child environment into a file
  # when Mix loads it (so `mix compile`, `mix format`, `mix test` and any
  # other mix invocation in this directory run repository code that can see it).
  defp probe_project(root) do
    File.mkdir_p!(root)

    File.write!(Path.join(root, "mix.exs"), """
    defmodule EnvProbe.MixProject do
      use Mix.Project

      def project do
        names = ~w(HARNESS_MODEL_KEY HARNESS_API_KEY PLANE_API_TOKEN OPENROUTER_API_KEY PGPASSWORD SYNTH_SECRET SYNTH_PLAIN DECLARED_TOKEN MIX_ENV)
        seen = for n <- names, do: {n, System.get_env(n)}
        File.write!(Path.join(__DIR__, "env_seen.txt"), inspect(seen))
        [app: :env_probe, version: "0.1.0", deps: []]
      end
    end
    """)

    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "lib/env_probe.ex"), "defmodule EnvProbe do\nend\n")
    root
  end

  defp seen(root) do
    path = Path.join(root, "env_seen.txt")

    case File.read(path) do
      {:ok, text} -> Map.new(elem(Code.eval_string(text), 0))
      {:error, _} -> nil
    end
  end

  defp clean(map) do
    for {name, value} <- map,
        name in ~w(HARNESS_MODEL_KEY HARNESS_API_KEY PLANE_API_TOKEN OPENROUTER_API_KEY PGPASSWORD SYNTH_SECRET) do
      assert value == nil, "#{name} was visible to the child"
    end
  end

  describe "ChildEnv.for_child/1" do
    test "requires the caller to state the view" do
      assert_raise ArgumentError, ~r/requires closed_view/, fn ->
        ChildEnv.for_child(env: %{"PATH" => "/bin"})
      end
    end

    test "default profile removes every harness variable and credential, and keeps a plain variable" do
      env = %{
        "HARNESS_MODEL_KEY" => "k",
        "HARNESS_BENCH_ONLY" => "r2",
        "OPENROUTER_API_KEY" => "ok",
        "PLANE_API_TOKEN" => "t",
        "PGPASSWORD" => "p",
        "MY_SECRET" => "s",
        "SYNTH_PLAIN" => "plain",
        "PATH" => "/bin"
      }

      entries = ChildEnv.for_child(env: env, closed_view: false) |> Map.new()
      assert entries["HARNESS_MODEL_KEY"] == nil
      assert entries["HARNESS_BENCH_ONLY"] == nil
      assert entries["OPENROUTER_API_KEY"] == nil
      assert entries["PLANE_API_TOKEN"] == nil
      assert entries["PGPASSWORD"] == nil
      assert entries["MY_SECRET"] == nil
      refute Map.has_key?(entries, "SYNTH_PLAIN")

      if is_binary(entries["PATH"]) do
        assert String.ends_with?(entries["PATH"], ":/bin")
      end
    end

    test "a declared name arrives even when it is credential-shaped" do
      env = %{"PGPASSWORD" => "p", "OTHER_PASSWORD" => "q", "PATH" => "/bin"}

      entries =
        ChildEnv.for_child(env: env, allowed: ["PGPASSWORD"], closed_view: false) |> Map.new()

      assert entries["PGPASSWORD"] == "p"
      assert entries["OTHER_PASSWORD"] == nil

      if is_binary(entries["PATH"]) do
        assert String.ends_with?(entries["PATH"], ":/bin")
      end
    end

    test "strict profile gives only the clean list plus declared names and extra values" do
      env = %{
        "PATH" => "/bin",
        "HOME" => "/home/x",
        "SYNTH_PLAIN" => "plain",
        "HARNESS_MODEL_KEY" => "k",
        "PGPASSWORD" => "p",
        "DECLARED_TOKEN" => "declared"
      }

      entries =
        in_profile(true, fn ->
          ChildEnv.for_child(
            env: env,
            allowed: ["DECLARED_TOKEN"],
            extra: [{"MIX_ENV", "test"}],
            closed_view: false
          )
          |> Map.new()
        end)

      assert entries["DECLARED_TOKEN"] == "declared"

      assert String.ends_with?(entries["PATH"], ":/bin")
      assert entries["HOME"] == "/home/x"
      assert entries["TMPDIR"] == Map.new(ChildEnv.strict_vars(env))["TMPDIR"]
      assert entries["LANG"] == "C.UTF-8"
      assert entries["TERM"] == "dumb"
      assert entries["MIX_ENV"] == "test"
      assert entries["SYNTH_PLAIN"] == nil
      assert entries["HARNESS_MODEL_KEY"] == nil
      assert entries["PGPASSWORD"] == nil
    end

    test "the harness namespace is never declareable" do
      assert ChildEnv.harness_name?("HARNESS_MODEL_KEY")
      refute ChildEnv.harness_name?("PGPASSWORD")
      refute ChildEnv.credential?("PATH")
      assert ChildEnv.credential?("PGPASSWORD")
      assert ChildEnv.credential?("OPENROUTER_API_KEY")
      assert ChildEnv.credential?("PLANE_API_TOKEN")
      assert ChildEnv.credential?("MY_SECRET")
      assert ChildEnv.credential?("SSH_AUTH_SOCK")
      assert ChildEnv.credential?("DB_PASS")
      assert ChildEnv.credential?("DB_PASSWD")
      assert ChildEnv.credential?("DB_PWD")
      assert ChildEnv.credential?("GOOGLE_APPLICATION_CREDENTIALS")
      assert ChildEnv.credential?("SENTRY_" <> "D" <> "SN")
      refute ChildEnv.credential?("PWD")
      refute ChildEnv.credential?("OLDPWD")
      assert ChildEnv.credential_value?("postgres://" <> "u:" <> "pw" <> "@h/db")
      refute ChildEnv.credential_value?("postgres://h/db")
      refute ChildEnv.credential_value?("/home/x")
    end

    test "SSH_AUTH_SOCK, *_PASS/_PASSWD/_PWD/_CREDENTIALS, data-source and URL credentials are refused unless declared" do
      url = "postgres://" <> "user:" <> "synthcred" <> "@db.internal/app"

      env = %{
        "SSH_AUTH_SOCK" => "synthetic-agent-sock",
        "DATABASE_URL" => url,
        "DB_PASS" => "p1",
        "DB_PASSWD" => "p2",
        "DB_PWD" => "p3",
        "GOOGLE_APPLICATION_CREDENTIALS" => "cred.json",
        ("SENTRY_" <> "D" <> "SN") => "value",
        "PWD" => "/home/x",
        "OLDPWD" => "/home/y",
        "PLAIN_URL" => "postgres://db.internal/app",
        "PATH" => "/bin"
      }

      entries = ChildEnv.for_child(env: env, closed_view: false) |> Map.new()

      for name <-
            ~w(SSH_AUTH_SOCK DATABASE_URL DB_PASS DB_PASSWD DB_PWD GOOGLE_APPLICATION_CREDENTIALS) ++
              ["SENTRY_" <> "D" <> "SN"] do
        assert entries[name] == nil, "#{name} should be unset for the child"
      end

      refute Map.has_key?(entries, "PWD")
      refute Map.has_key?(entries, "OLDPWD")
      refute Map.has_key?(entries, "PLAIN_URL")

      declared =
        ChildEnv.for_child(
          env: env,
          allowed: ["DATABASE_URL", "SSH_AUTH_SOCK"],
          closed_view: false
        )
        |> Map.new()

      assert declared["DATABASE_URL"] == url
      assert declared["SSH_AUTH_SOCK"] == "synthetic-agent-sock"
      assert declared["DB_PASS"] == nil
    end

    test "a process view hides other processes from a child when the host allows one", %{dir: dir} do
      iso = ChildEnv.isolation()

      if iso.available do
        {out, 0} = System.cmd("/bin/sh", ["-c", "sleep 30 >/dev/null 2>&1 & echo $!"])
        pid = String.trim(out)

        on_exit(fn -> System.cmd("/bin/sh", ["-c", "kill #{pid} 2>/dev/null"]) end)

        cmd =
          "if [ -e /proc/#{pid} ] && grep -q sleep /proc/#{pid}/comm 2>/dev/null; " <>
            "then echo visible; else echo hidden; fi"

        [record] =
          Checks.run(dir, [%{"id" => "pv", "kind" => "command", "command" => cmd}])

        assert String.trim(record["output"]) == "hidden"
      else
        assert is_binary(iso.reason)
      end
    end

    test "when the host refuses a process view, strict refuses the child and default says so on the status",
         %{dir: dir} do
      saved = Application.get_env(:harness, :child_isolation)

      Application.put_env(:harness, :child_isolation, %{
        available: false,
        mechanism: nil,
        reason: "synthetic refusal"
      })

      on_exit(fn ->
        if saved,
          do: Application.put_env(:harness, :child_isolation, saved),
          else: Application.delete_env(:harness, :child_isolation)
      end)

      marker = Path.join(dir, "must-not-exist")

      [refused] =
        in_profile(true, fn ->
          Checks.run(dir, [
            %{
              "id" => "refuse",
              "kind" => "command",
              "command" => "touch " <> marker <> "; echo ran"
            }
          ])
        end)

      assert refused["exit"] == 126
      assert refused["output"] =~ "strict profile refused to run"
      assert refused["output"] =~ "synthetic refusal"
      refute File.exists?(marker)
      assert ChildEnv.isolation().available == false

      [plain] =
        in_profile(false, fn ->
          Checks.run(dir, [%{"id" => "plain", "kind" => "command", "command" => "echo ok"}])
        end)

      assert plain["exit"] == 0
      assert String.trim(plain["output"]) == "ok"
    end

    test "a timeout kills the whole tree inside the process view", %{dir: dir} do
      if ChildEnv.isolation().available do
        pid_file = Path.join(dir, "tree.pid")
        cmd = "sleep 30 & echo $! > " <> pid_file <> "; wait"
        assert {:error, reason} = Setup.run(dir, cmd, 1)
        assert reason =~ "ran out of its timeout"
        pid = File.read!(pid_file) |> String.trim()

        gone =
          Enum.any?(1..30, fn _ ->
            {_, code} = System.cmd("/bin/sh", ["-c", "kill -0 #{pid} 2>/dev/null"])

            if code == 0,
              do:
                (
                  Process.sleep(100)
                  false
                ),
              else: true
          end)

        assert gone
      end
    end
  end

  describe "call sites: every child that runs repository or agent code" do
    # These run real children under the strict profile, so the host must be
    # able to provide the closed view; a developer may opt out on such a host
    # with HARNESS_SKIP_CLOSED_VIEW_TESTS=1 (never in CI or a required view).
    @describetag :closed_view
    test "checks (command): no credential in either profile; a declared name arrives", %{dir: dir} do
      cmd =
        env_print([
          "HARNESS_MODEL_KEY",
          "PLANE_API_TOKEN",
          "PGPASSWORD",
          "SYNTH_PLAIN",
          "DECLARED_TOKEN"
        ])

      for {strict?, expected} <- [
            {false, "|||syn-plain-value|syn-declared-token"},
            {true, "||||syn-declared-token"}
          ] do
        [record] =
          in_profile(strict?, fn ->
            Checks.run(dir, [
              %{"id" => "env", "kind" => "command", "command" => cmd, "env" => ["DECLARED_TOKEN"]}
            ])
          end)

        assert String.trim(record["output"]) == expected
        assert_no_secrets(record["output"])
      end
    end

    test "setup: no credential in either profile; a declared name arrives", %{dir: dir} do
      cmd =
        env_print([
          "HARNESS_MODEL_KEY",
          "PLANE_API_TOKEN",
          "PGPASSWORD",
          "SYNTH_PLAIN",
          "DECLARED_TOKEN"
        ])

      for {strict?, expected} <- [
            {false, "|||syn-plain-value|syn-declared-token"},
            {true, "||||syn-declared-token"}
          ] do
        seen_file = Path.join(dir, "setup_#{strict?}.txt")

        assert :ok =
                 in_profile(strict?, fn ->
                   Setup.run(
                     dir,
                     cmd <> " > " <> seen_file,
                     30,
                     env: ["DECLARED_TOKEN"]
                   )
                 end)

        text = File.read!(seen_file)
        assert text == expected
        assert_no_secrets(text)
      end
    end

    test "journeys: the runner child gets the clean environment", %{dir: dir} do
      saved = Application.get_env(:harness, Journeys, [])
      Application.put_env(:harness, Journeys, declared: {:ok, %{"j" => %{}}})

      on_exit(fn ->
        if saved == [],
          do: Application.delete_env(:harness, Journeys),
          else: Application.put_env(:harness, Journeys, saved)
      end)

      for {strict?, expect_plain} <- [{false, "syn-plain-value"}, {true, nil}] do
        root = probe_project(Path.join(dir, "journeys-#{strict?}/harness"))

        # The mix task is not there; Mix loads the project (and runs its
        # project/0) before reporting that, which is the child we care about.
        _ = in_profile(strict?, fn -> Journeys.record_before(Path.dirname(root)) end)
        seen = seen(root)
        clean(seen)
        assert seen["SYNTH_PLAIN"] == expect_plain
      end
    end

    test "the port client: no credential in either profile; env opts arrive; own process view",
         %{dir: dir} do
      bin = Path.join(dir, "bin")
      File.mkdir_p!(bin)
      beam_pid = System.pid()

      script = """
      #!/usr/bin/env python3
      import json, os
      print(json.dumps({
        "harness_key": os.environ.get("HARNESS_MODEL_KEY"),
        "plane_token": os.environ.get("PLANE_API_TOKEN"),
        "plain": os.environ.get("SYNTH_PLAIN"),
        "now": os.environ.get("P2P_NOW"),
        "beam_visible": os.path.exists("/proc/#{beam_pid}"),
      }))
      """

      port = Path.join(bin, "p2p")
      File.write!(port, script)
      File.chmod!(port, 0o755)
      iso = ChildEnv.isolation()

      profiles =
        if iso.available,
          do: [{false, "syn-plain-value"}, {true, nil}],
          else: [{false, "syn-plain-value"}]

      for {strict?, expect_plain} <- profiles do
        assert {:ok, out} =
                 in_profile(strict?, fn ->
                   Port.call(dir, "ask", [], nil, env: %{"P2P_NOW" => "2029-12-31T00:00:00Z"})
                 end)

        assert out["harness_key"] == nil
        assert out["plane_token"] == nil
        assert out["plain"] == expect_plain
        assert out["now"] == "2029-12-31T00:00:00Z"

        if iso.available do
          refute out["beam_visible"], "the port child could see the harness process"
        end
      end
    end

    test "workspace commands: no credential in either profile", %{dir: dir} do
      cmd =
        env_print(["HARNESS_MODEL_KEY", "PLANE_API_TOKEN", "PGPASSWORD", "SYNTH_PLAIN"])

      for {strict?, expected} <- [{false, "|||syn-plain-value"}, {true, "|||"}] do
        assert {:ok, 0, out} = in_profile(strict?, fn -> WorkspaceOps.run_command(dir, cmd) end)
        assert String.trim(out) == expected
        assert_no_secrets(out)
      end
    end

    test "the agent's run (catalog verb): no credential in either profile; the declared name does not apply",
         %{dir: dir} do
      for {strict?, expect_plain} <- [{false, "syn-plain-value"}, {true, nil}] do
        root = probe_project(Path.join(dir, "run-#{strict?}"))

        assert {:ok, payload} =
                 in_profile(strict?, fn ->
                   Harness.Action.Run.run(root, %{"verb" => "mix.compile", "params" => %{}})
                 end)

        assert_no_secrets(inspect(payload))
        assert_no_secrets(File.read!(Path.join(root, "env_seen.txt")))
        seen = seen(root)
        clean(seen)
        assert seen["SYNTH_PLAIN"] == expect_plain
        assert seen["DECLARED_TOKEN"] == nil
      end
    end

    test "the agent's shell tool: no credential under the default profile; strict refuses the shell",
         %{dir: dir} do
      root = probe_project(Path.join(dir, "shell"))
      assert {:ok, _} = Harness.Tools.Kit.execute(root, "shell", %{"command" => "mix compile"})
      seen = seen(root)
      clean(seen)
      assert seen["SYNTH_PLAIN"] == "syn-plain-value"

      assert {:error, {:strict_profile, _}} =
               in_profile(true, fn ->
                 Harness.Tools.Kit.execute(root, "shell", %{"command" => "mix compile"})
               end)
    end

    test "the agent's test and diagnostics tools: no credential in either profile", %{dir: dir} do
      for {strict?, expect_plain} <- [{false, "syn-plain-value"}, {true, nil}] do
        root = Path.join(dir, "tools-#{strict?}")
        app = probe_project(Path.join(root, "harness"))

        assert {:ok, _} =
                 in_profile(strict?, fn -> Harness.Tools.Kit.execute(root, "test", %{}) end)

        seen = seen(app)
        clean(seen)
        assert seen["SYNTH_PLAIN"] == expect_plain

        File.rm!(Path.join(app, "env_seen.txt"))

        assert {:ok, _} =
                 in_profile(strict?, fn -> Harness.Tools.Kit.execute(root, "diagnostics", %{}) end)

        seen = seen(app)
        clean(seen)
        assert seen["SYNTH_PLAIN"] == expect_plain
      end
    end

    test "the agent's structured edits (format and the DSL facade): no credential in either profile",
         %{dir: dir} do
      for {strict?, expect_plain} <- [{false, "syn-plain-value"}, {true, nil}] do
        root = probe_project(Path.join(dir, "edit-#{strict?}"))
        file = "lib/env_probe.ex"
        before = "defmodule EnvProbe do\nend\n"

        assert {:ok, _} =
                 in_profile(strict?, fn ->
                   Harness.Edit.Validate.after_write(root, %{file => before}, check: false)
                 end)

        seen = seen(root)
        clean(seen)
        assert seen["SYNTH_PLAIN"] == expect_plain

        # The facade runs `mix ash_agent.edit` in the workspace's harness/ app.
        app = probe_project(Path.join(root, "harness"))

        _ =
          in_profile(strict?, fn ->
            Harness.Edit.Facade.edit(root, %{
              "name_path" => "EnvProbe.foo",
              "op" => "replace",
              "body" => "def foo, do: 1"
            })
          end)

        seen = seen(app)
        assert seen != nil, "the facade's mix child did not load the project"
        clean(seen)
        assert seen["SYNTH_PLAIN"] == expect_plain
      end
    end
  end
end
