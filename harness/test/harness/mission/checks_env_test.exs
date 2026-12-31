defmodule Harness.Mission.ChecksEnvTest do
  # The done-check's child processes must not inherit the A/B driver's environment, so its
  # suite is the evaluator's suite.
  use ExUnit.Case, async: false

  alias Harness.Mission.Checks

  test "the child environment unsets every harness variable, credential and bench switch" do
    env = %{
      "HARNESS_CATALOGUE_ROOT" => "/pristine/missions",
      "HARNESS_BENCH_ONLY" => "r2",
      "HARNESS_MISSION_KEY" => "m1-ab-1",
      "HARNESS_MODEL_KEY" => "sk-harness",
      "HARNESS_CLOUD_APPROVED" => "openrouter",
      "OPENROUTER_API_KEY" => "sk-or",
      "PLANE_API_TOKEN" => "plane-tok",
      "MY_SECRET" => "sec",
      "PGPASSWORD" => "pg-pass",
      "SOME_PLAIN" => "plain",
      "PATH" => "/bin"
    }

    entries = Harness.Execution.ChildEnv.for_child(env: env, closed_view: false) |> Map.new()

    for name <- [
          "HARNESS_BENCH_ONLY",
          "HARNESS_CATALOGUE_ROOT",
          "HARNESS_CLOUD_APPROVED",
          "HARNESS_MISSION_KEY",
          "HARNESS_MODEL_KEY",
          "MY_SECRET",
          "OPENROUTER_API_KEY",
          "PGPASSWORD",
          "PLANE_API_TOKEN"
        ] do
      assert entries[name] == nil, "#{name} should be unset for the child"
    end

    refute Map.has_key?(entries, "SOME_PLAIN")
    if is_binary(entries["PATH"]), do: assert(String.ends_with?(entries["PATH"], ":/bin"))
  end

  setup do
    %{tmp_dir: Harness.TestTmp.setup_dir("harness-checks-env")}
  end

  test "a probe check runs without the catalogue root or the bench's switches", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, "harness"))

    File.write!(
      Path.join(dir, "harness/mix.exs"),
      "defmodule EnvProbe.MixProject do\n  use Mix.Project\n  def project, do: [app: :env_probe, version: \"0.0.0\"]\nend\n"
    )

    File.write!(
      Path.join(dir, "harness/env_probe.exs"),
      ~s|for v <- ~w(HARNESS_CATALOGUE_ROOT HARNESS_BENCH_ONLY HARNESS_MISSION_KEY), System.get_env(v) != nil, do: System.halt(3)\n|
    )

    saved =
      for v <- ~w(HARNESS_CATALOGUE_ROOT HARNESS_BENCH_ONLY HARNESS_MISSION_KEY),
          do: {v, System.get_env(v)}

    for {v, _} <- saved, do: System.put_env(v, "set-by-the-driver")

    try do
      assert [%{"kind" => "probe", "exit" => 0}] =
               Checks.run(dir, [%{"kind" => "probe", "id" => "env", "script" => "env_probe.exs"}])
    after
      for {v, old} <- saved, do: if(old, do: System.put_env(v, old), else: System.delete_env(v))
    end
  end
end
