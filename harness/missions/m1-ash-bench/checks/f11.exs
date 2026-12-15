# Check for f11-note-revisions: NoteRevision with FK and unique (note, number); :revise stores the old text as the next
# revision in the same transaction, :restore brings one back (storing the replaced text), revision_count, owners only.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

owner = Check.owner()
stranger = Check.stranger()
rev_mod = Module.concat([Harness, NoteRevision])
loaded? = Code.ensure_loaded?(rev_mod)

note = Ash.create!(Harness.Note, %{text: "v1"}, action: :record, actor: owner)
other = Ash.create!(Harness.Note, %{text: "other v1"}, action: :record, actor: owner)

revise = fn n, text, actor -> Ash.update(n, %{text: text}, action: :revise, actor: actor) end
{:ok, n2} = revise.(note, "v2", owner)
{:ok, n3} = revise.(n2, "v3", owner)
same = revise.(n3, "v3", owner)
after_same = Check2.rows("select count(*) from note_revisions where note_id = $1", [Ecto.UUID.dump!(note.id)]) |> hd() |> hd()
{:ok, _} = revise.(other, "other v2", owner)

revisions = fn id ->
  Check2.rows("select number, text from note_revisions where note_id = $1 order by number", [Ecto.UUID.dump!(id)])
end

after_revises = revisions.(note.id)
count = fn n -> Ash.load!(n, [:revision_count], actor: owner).revision_count end
count_after_revises = count.(n3)

restore = fn n, number, actor -> Ash.update(n, %{number: number}, action: :restore, actor: actor) end
{:ok, restored} = restore.(n3, 1, owner)
after_restore = revisions.(note.id)
bad = restore.(restored, 9, owner)
after_bad = revisions.(note.id)
stored_after_bad = Ash.get!(Harness.Note, note.id, actor: owner).text
{:ok, restored2} = restore.(restored, 3, owner)

stranger_revise = revise.(note, "nope", stranger)
stranger_restore = restore.(note, 1, stranger)
rows_read = Ash.read(rev_mod, actor: owner)
stranger_read = Ash.read(rev_mod, actor: stranger)
col = Check2.column("note_revisions", "note_id")
rel = Ash.Resource.Info.relationship(Harness.Note, :revisions)
agg = Ash.Resource.Info.aggregate(Harness.Note, :revision_count)
uniq = Check2.index_defs("note_revisions") |> Enum.filter(&(&1 =~ ~r/UNIQUE/i and &1 =~ "note_id" and &1 =~ "number"))

Check2.report("f11-note-revisions", [
  {"Harness.NoteRevision exists and is in the domain", fn -> loaded? and rev_mod in Ash.Domain.Info.resources(Harness.Domain) end},
  {"note_id is a required column with a real foreign key", fn -> col != nil and not col.nullable? and Check2.foreign_keys("note_revisions") >= 1 end},
  {"(note_id, number) is unique in the database", fn -> uniq != [] end},
  {"Note has a has_many revisions relationship and a public revision_count aggregate",
   fn -> rel != nil and rel.type == :has_many and rel.destination == rev_mod and agg != nil and agg.public? == true end},
  {"each revise stores the OLD text under the next number (got #{inspect(after_revises)})", fn -> after_revises == [[1, "v1"], [2, "v2"]] end},
  {"the note holds the new text", fn -> n3.text == "v3" end},
  {"revising to the same text stores nothing and changes nothing", fn -> match?({:ok, %{text: "v3"}}, same) and after_same == 2 end},
  {"revision_count counts per note", fn -> count_after_revises == 2 and count.(other) == 1 end},
  {"restore sets the text to that revision's", fn -> restored.text == "v1" end},
  {"... and stores the replaced text as the next revision (got #{inspect(after_restore)})", fn -> after_restore == [[1, "v1"], [2, "v2"], [3, "v3"]] end},
  {"restore of a revision the note does not have is an invalid error that changes nothing",
   fn -> Check2.invalid?(bad) and after_bad == after_restore and stored_after_bad == "v1" end},
  {"restoring again works from the new history", fn -> restored2.text == "v3" and length(revisions.(note.id)) == 4 end},
  {"a stranger cannot revise or restore", fn -> Check2.forbidden?(stranger_revise) and Check2.forbidden?(stranger_restore) end},
  {"an owner can read revisions, a stranger cannot", fn -> match?({:ok, [_ | _]}, rows_read) and Check2.forbidden?(stranger_read) end}
])
