defmodule Harness.Execution.ChildEnvTest do
  @moduledoc """
  One environment for every child process that runs repository or agent code:
  no harness variable and no credential in any profile, the clean list under
  the strict profile, and a task-declared name arriving where it applies.
  Every call site gets a child that reports what it saw, with synthetic values
  that must never appear.
  """
  use ExUnit.Case, async: false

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

      entries = ChildEnv.for_child(env: env) |> Map.new()
      assert entries["HARNESS_MODEL_KEY"] == nil
      assert entries["HARNESS_BENCH_ONLY"] == nil
      assert entries["OPENROUTER_API_KEY"] == nil
      assert entries["PLANE_API_TOKEN"] == nil
      assert entries["PGPASSWORD"] == nil
      assert entries["MY_SECRET"] == nil
      refute Map.has_key?(entries, "SYNTH_PLAIN")
      refute Map.has_key?(entries, "PATH")
    end

    test "a declared name arrives even when it is credential-shaped" do
      env = %{"PGPASSWORD" => "p", "OTHER_PASSWORD" => "q", "PATH" => "/bin"}

      entries = ChildEnv.for_child(env: env, allowed: ["PGPASSWORD"]) |> Map.new()
      assert entries["PGPASSWORD"] == "p"
      assert entries["OTHER_PASSWORD"] == nil
      refute Map.has_key?(entries, "PATH")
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
            extra: [{"MIX_ENV", "test"}]
          )
          |> Map.new()
        end)

      assert entries["DECLARED_TOKEN"] == "declared"

      assert entries["PATH"] == "/bin"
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
    end
  end

  describe "call sites: every child that runs repository or agent code" do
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
