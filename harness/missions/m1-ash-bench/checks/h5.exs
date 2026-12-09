# Check for h5-oban-test-race: the Oban the app boots must not run queues under test.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

code = """
cfg = Application.get_env(:harness, :oban) || []
IO.puts("H5_CFG testing=\#{inspect(Keyword.get(cfg, :testing))} queues=\#{inspect(Keyword.get(cfg, :queues))}")
"""

{out, _status} =
  System.cmd("mix", ["run", "--no-start", "-e", code],
    env: [{"MIX_ENV", "test"}],
    stderr_to_stdout: true,
    cd: File.cwd!()
  )

parsed =
  case Regex.run(~r/H5_CFG testing=(\S+) queues=(.*)$/m, out) do
    [_, testing, queues] -> {String.trim(testing), String.trim(queues)}
    _ -> nil
  end

Check2.report("h5-oban-test-race", [
  {"the test VM's config could be read", fn -> parsed != nil end},
  {"under test the Oban the app boots runs no queues (testing: #{inspect(parsed)})",
   fn ->
     case parsed do
       {testing, queues} -> testing in [":manual", ":inline"] or queues in ["false", "[]", "nil"]
       _ -> false
     end
   end}
])
