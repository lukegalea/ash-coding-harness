# Check for h2-exit-code: the exit code recorded in a tool result is read from the journal's wrapped shape.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

alias Harness.Memory.Extractor

# A live run's journal writes a tool result as {"value": "<json string>"}.
wrapped = fn payload -> Jason.encode!(%{"value" => Jason.encode!(payload)}) end
wrapped_map = fn payload -> Jason.encode!(%{"value" => payload}) end

Check2.report("h2-exit-code", [
  {"a wrapped passing test run has exit 0",
   fn -> Extractor.exit_code_of(wrapped.(%{"ok" => true, "result" => %{"exit_status" => 0, "total" => 12, "failed" => 0}})) == 0 end},
  {"a wrapped failing test run has its non-zero exit",
   fn -> Extractor.exit_code_of(wrapped.(%{"ok" => true, "result" => %{"exit_status" => 2, "total" => 12, "failed" => 3}})) == 2 end},
  {"a wrapped value that is already a map is read",
   fn -> Extractor.exit_code_of(wrapped_map.(%{"ok" => true, "result" => %{"exit_status" => 3}})) == 3 end},
  {"exit_code is read as well as exit_status",
   fn -> Extractor.exit_code_of(wrapped.(%{"ok" => true, "result" => %{"exit_code" => 1}})) == 1 end},
  {"a wrapped failure that records no exit has none",
   fn -> Extractor.exit_code_of(wrapped.(%{"ok" => false, "error" => "daemon down"})) == nil end},
  {"a wrapped result without an exit field has none (no exit is not zero)",
   fn -> Extractor.exit_code_of(wrapped.(%{"ok" => true, "result" => %{"count" => 3, "total" => 4}})) == nil end},
  {"the bare envelope still works",
   fn -> Extractor.exit_code_of(~s({"ok":true,"result":{"exit_status":0}})) == 0 end},
  {"a text marker still works",
   fn -> Extractor.exit_code_of("All 42 tests, 0 failures.\n\nexit code: 3") == 3 end},
  {"nothing recorded is none", fn -> Extractor.exit_code_of("no exit recorded here") == nil end}
])
