# Check for d1-note-whitespace: whitespace runs collapsed through :record, and
# the change lives where ADR 0005 puts it (a Harness.Note.Changes.* change on the action).
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

owner = Check.owner()

record = fn text ->
  Harness.Note |> Ash.Changeset.for_create(:record, %{text: text}, actor: owner) |> Ash.create()
end

change_modules =
  Ash.Resource.Info.action(Harness.Note, :record).changes
  |> Enum.map(fn
    %{change: {module, _opts}} -> module
    _ -> nil
  end)

Check2.report("d1-note-whitespace", [
  {"runs of whitespace collapse to one space",
   fn -> match?({:ok, %{text: "a b c d"}}, record.("a  b\t\tc\n\n d")) end},
  {"single spaces are kept", fn -> match?({:ok, %{text: "one two"}}, record.("one two")) end},
  {"the collapse is a Harness.Note.Changes.* change on :record (ADR 0005)",
   fn ->
     Enum.any?(change_modules, fn m ->
       is_atom(m) and String.starts_with?(inspect(m), "Harness.Note.Changes.")
     end)
   end}
])
