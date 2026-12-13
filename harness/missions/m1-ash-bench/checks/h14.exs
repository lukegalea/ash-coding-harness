# Check for h14-hermetic-test-env: the model-registry variables are ignored when the app is configured for the test
# environment, and still honoured everywhere else. Each environment is a fresh mix run, as `mix test` and a dev run are.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

code = """
reg = Application.get_env(:harness, Harness.Model.Registry) || []
IO.puts("H14_ACTIVE " <> inspect(Keyword.get(reg, :active)))
"""

active = fn env ->
  {out, status} =
    System.cmd("mix", ["run", "--no-start", "-e", code],
      env: [
        {"MIX_ENV", env},
        {"HARNESS_MODEL_KEY", "deepseek-v41-flash"},
        {"HARNESS_CLOUD_APPROVED", "openrouter"},
        {"OPENROUTER_API_KEY", "not-a-real-key"}
      ],
      stderr_to_stdout: true,
      cd: File.cwd!()
    )

  case Regex.run(~r/H14_ACTIVE (.*)$/m, out) do
    [_, value] -> {:ok, String.trim(value)}
    _ -> {:no_output, status, String.slice(out, -300, 300)}
  end
end

test_active = active.("test")
dev_active = active.("dev")

Check2.report("h14-hermetic-test-env", [
  {"the test environment starts with the cloud variables set (got #{inspect(test_active)})", fn -> match?({:ok, _}, test_active) end},
  {"the test environment ignores the registry key", fn -> test_active == {:ok, "nil"} end},
  {"another environment still honours it (got #{inspect(dev_active)})", fn -> dev_active == {:ok, ~s("deepseek-v41-flash")} end}
])
