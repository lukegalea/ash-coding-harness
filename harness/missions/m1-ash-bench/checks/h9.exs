# Check for h9-edit-input-wrapper: the structured-edit steering note reads the tool arguments as a live run journals them.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

alias Harness.Loop.EditPolicy

call = fn id, name, args -> %{id: id, function: %{name: name, arguments: Jason.encode!(args)}} end
history = fn steps ->
  steps
  |> Enum.with_index()
  |> Enum.flat_map(fn {{name, args}, i} ->
    [%{role: :assistant, content: [], tool_calls: [call.("c#{i}", name, args)]},
     %{role: :tool, tool_call_id: "c#{i}", content: [%{text: ~s({"ok":true})}]}]
  end)
end

big = %{"path" => "lib/harness/note.ex", "old_text" => "def a do\n  1\n  2\n  3\nend"}
md = %{"path" => "docs/setup.md", "old_text" => "## Postgres\n\none\ntwo\nthree\nfour"}
one = %{"path" => "lib/harness/note.ex", "old_text" => "x = 1", "new_text" => "x = 2"}

wrapped = EditPolicy.note(history.([{"edit", %{"input" => big}}]))
bare = EditPolicy.note(history.([{"edit", big}]))
wrapped_md = EditPolicy.note(history.([{"edit", %{"input" => md}}]))
wrapped_one = EditPolicy.note(history.([{"edit", %{"input" => one}}]))
wrapped_symbol = EditPolicy.note(history.([{"edit_symbol", %{"input" => big}}]))

Check2.report("h9-edit-input-wrapper", [
  {"a wrapped multi-line .ex edit earns the edit_symbol note naming the file and size",
   fn -> is_binary(wrapped) and wrapped =~ "edit on lib/harness/note.ex rewrote 5 lines" and wrapped =~ "edit_symbol" end},
  {"the bare shape still works", fn -> is_binary(bare) and bare =~ "rewrote 5 lines" end},
  {"a wrapped large .md edit earns the edit_section note", fn -> is_binary(wrapped_md) and wrapped_md =~ "edit_section" and not (wrapped_md =~ "edit_symbol") end},
  {"a wrapped one-line edit earns nothing", fn -> wrapped_one == nil end},
  {"a call that already went through edit_symbol earns nothing", fn -> wrapped_symbol == nil end}
])
