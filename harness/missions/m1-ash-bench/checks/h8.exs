# Check for h8-route-failure-class: a routed apply_edit that fails afterwards is a deterministic decision, not discretion.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

alias Harness.Intent.{Ratio, Record}

row = fn run_id, result ->
  %{"run_id" => run_id, "tool" => "apply_edit", "args" => Jason.encode!(%{"path" => "a.ex"}), "result" => Jason.encode!(result), "exit_code" => 0}
end

run = "h8-#{System.unique_integer([:positive])}"
ok_text = Record.from_tool_call(row.(run, %{"ok" => true, "result" => %{"mechanism" => "text"}}))
ok_symbol = Record.from_tool_call(row.(run, %{"ok" => true, "result" => %{"mechanism" => "symbol"}}))
rejected = Record.from_tool_call(row.(run, %{"ok" => false, "error" => "apply_edit_route: no selector"}))
stale = Record.from_tool_call(row.(run, %{"ok" => false, "error" => "stale_file: the file changed since it was read"}))
unavailable = Record.from_tool_call(row.(run, %{"ok" => false, "error" => "workspace_unavailable: no such path"}))

ratio = Ratio.query([ok_text, ok_symbol, rejected, stale], 4)

Check2.report("h8-route-failure-class", [
  {"a routed ok call is apply_edit.route with its mechanism", fn -> ok_text.decision_point == "apply_edit.route" and ok_text.mechanism == "text" end},
  {"a route rejection is still the discretion fallback, with no mechanism",
   fn -> rejected.decision_point == "discretion.fallback" and rejected.mechanism == nil and rejected.outcome == :error end},
  {"a stale-digest failure after the route stays at apply_edit.route with outcome error (got #{inspect(stale.decision_point)})",
   fn -> stale.decision_point == "apply_edit.route" and stale.outcome == :error end},
  {"... and so does any other failure that is not a route rejection",
   fn -> unavailable.decision_point == "apply_edit.route" and unavailable.outcome == :error end},
  {"the ratio counts the failed routed call as resolved: 3 of 4 (got #{inspect(ratio.overall)})",
   fn -> ratio.overall.deterministic == 3 and ratio.overall.total == 4 end},
  {"the fallback point still reads 0 of 1", fn -> ratio.decision_points["discretion.fallback"].deterministic == 0 end}
])
