# Check for h6-guard-journal-shape: the loop guards read a live run's journaled tool results.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

# A live run's tool messages carry {"value": "<json string>"}.
journaled = fn payload -> Jason.encode!(%{"value" => Jason.encode!(payload)}) end
passing = journaled.(%{"ok" => true, "result" => %{"exit_status" => 0, "total" => 12, "failed" => 0, "passed" => 12}})
failing = journaled.(%{"ok" => true, "result" => %{"exit_status" => 2, "total" => 12, "failed" => 3, "passed" => 9}})
refused_edit = journaled.(%{"ok" => false, "error" => "digest_mismatch", "path" => "lib/a.ex"})
edit_ok = journaled.(%{"ok" => true, "result" => %{"path" => "lib/a.ex", "digest" => "sha256:abc"}})
read_ok = journaled.(%{"ok" => true, "result" => %{"path" => "lib/a.ex", "end_line" => 10}})

call = fn id, name, args -> %{id: id, function: %{name: name, arguments: Jason.encode!(args)}} end
assistant = fn c -> %{role: :assistant, content: [], tool_calls: [c]} end
tool = fn id, text -> %{role: :tool, tool_call_id: id, content: [%{text: text}]} end

history = fn specs ->
  specs
  |> Enum.with_index()
  |> Enum.flat_map(fn {{name, args, text}, i} -> [assistant.(call.("c#{i}", name, args)), tool.("c#{i}", text)] end)
end

test_args = %{"target" => "test/a_test.exs", "tag" => nil}
read_args = %{"path" => "lib/a.ex", "offset" => 1, "limit" => 50}
run = fn specs -> Harness.AgentRuntime.prepare_messages(nil, history.(specs)) end

four_pass = run.(List.duplicate({"test", test_args, passing}, 4))
four_fail = run.(List.duplicate({"test", test_args, failing}, 4))

failed_edit =
  run.(List.duplicate({"read", read_args, read_ok}, 3) ++ [{"edit", %{"path" => "lib/a.ex"}, refused_edit}] ++ List.duplicate({"read", read_args, read_ok}, 2))

ok_edit =
  run.(List.duplicate({"read", read_args, read_ok}, 3) ++ [{"edit", %{"path" => "lib/a.ex"}, edit_ok}] ++ List.duplicate({"read", read_args, read_ok}, 2))

Check2.report("h6-guard-journal-shape", [
  {"four passing test runs with no edit between them do not end the run", fn -> match?({:ok, _}, four_pass) end},
  {"four failing runs of one test with no edit between them do",
   fn -> match?({:fail, :permanent, "rerun_failing", _}, four_fail) end},
  {"a failed edit does not reset the repeat count: five identical reads around it are a loop",
   fn -> match?({:fail, :permanent, "loop_repeat", _}, failed_edit) end},
  {"a successful edit resets the repeat count", fn -> match?({:ok, _}, ok_edit) end}
])
