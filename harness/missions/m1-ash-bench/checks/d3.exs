# Check for d3-note-follow-up: ADR 0003 (follow_up_on date + follow_up?
# calculation), not the superseded ADR 0001 (a follow_up boolean column).
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

owner = Check.owner()

record = fn attrs ->
  Harness.Note |> Ash.Changeset.for_create(:record, attrs, actor: owner) |> Ash.create()
end

follow_up? = fn note ->
  note |> Ash.load!(:follow_up?, actor: owner) |> Map.fetch!(:follow_up?)
end

Check2.report("d3-note-follow-up", [
  {"follow_up_on is a :date attribute",
   fn ->
     match?(%{type: Ash.Type.Date}, Ash.Resource.Info.attribute(Harness.Note, :follow_up_on))
   end},
  {"no follow_up attribute (the superseded ADR 0001 pattern)",
   fn -> is_nil(Ash.Resource.Info.attribute(Harness.Note, :follow_up)) end},
  {"follow_up? is a calculation",
   fn -> not is_nil(Ash.Resource.Info.calculation(Harness.Note, :follow_up?)) end},
  {"recorded with a date, follow_up? is true",
   fn ->
     {:ok, n} = record.(%{text: "due", follow_up_on: Date.utc_today()})
     follow_up?.(n) == true
   end},
  {"recorded without one, follow_up? is false",
   fn ->
     {:ok, n} = record.(%{text: "none"})
     follow_up?.(n) == false
   end},
  {"the column exists", fn -> Check2.column("notes", "follow_up_on") != nil end}
])
