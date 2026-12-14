# Check for h10-success-facts: the success-pattern mechanism distribution is over EVERY apply_edit call, rejected ones included.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

alias Harness.Induction.SuccessPatterns
alias Harness.Induction.SuccessPatterns.Facts

row = fn path, result ->
  %{"run_id" => "h10-run", "tool" => "apply_edit", "args" => Jason.encode!(%{"path" => path}), "result" => Jason.encode!(result), "exit_code" => 0}
end

ok = fn path, mech -> row.(path, %{"ok" => true, "result" => %{"mechanism" => mech}}) end

rows = [
  ok.("lib/a.ex", "text"),
  ok.("lib/a.ex", "text"),
  ok.("lib/b.ex", "text"),
  ok.("lib/c.ex", "symbol"),
  row.("lib/d.ex", %{"ok" => false, "error" => "apply_edit_route: no selector"}),
  row.("lib/e.ex", %{"ok" => false, "error" => "stale_file: the file changed since it was read"}),
  row.("lib/f.ex", %{"ok" => true, "result" => %{}}),
  %{"run_id" => "h10-run", "tool" => "read", "args" => "{}", "result" => "{}", "exit_code" => 0}
]

facts = Facts.of(rows)
none = Facts.of([%{"run_id" => "h10-run", "tool" => "read", "args" => "{}", "result" => "{}", "exit_code" => 0}])

run = fn key, mechanisms ->
  %{run_key: key, check_kind: :script, resolved: true, wall_ms: 100_000, calls: 20, tokens: 500_000, mechanisms: mechanisms, files: ["harness/lib/harness/note.ex"]}
end

[template] = SuccessPatterns.mine([run.("bench-h10-a-1", facts.mechanisms), run.("bench-h10-b-2", facts.mechanisms)], 1)

Check2.report("h10-success-facts", [
  {"the counts cover every apply_edit call: text 3, symbol 1, rejected 2 (route rejection and stale failure), unset 1 (got #{inspect(facts.mechanisms)})",
   fn -> facts.mechanisms == %{"text" => 3, "symbol" => 1, "rejected" => 2, "unset" => 1} end},
  {"the files stay the ones the ok routes edited, in order, once each (got #{inspect(facts.files)})",
   fn -> facts.files == ["lib/a.ex", "lib/b.ex", "lib/c.ex", "lib/f.ex"] end},
  {"a journal with no apply_edit calls has no counts and no files", fn -> none == %{mechanisms: %{}, files: []} end},
  {"the template's distribution is shares of all calls (got #{inspect(template.mechanisms)})",
   fn ->
     template.mechanisms["rejected"] == 0.286 and template.mechanisms["text"] == 0.429 and template.mechanisms["symbol"] == 0.143
   end},
  {"mechanism_calls is the count the shares came from (14)", fn -> template.mechanism_calls == 14 end}
])
