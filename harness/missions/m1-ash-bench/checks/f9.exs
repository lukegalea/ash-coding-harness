# Check for f9-note-replies: the NoteReply resource and table with a real foreign key, owners-only :reply,
# and the replies relationship with reply_count and last_reply_at aggregates on Note.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

owner = Check.owner()
stranger = Check.stranger()

reply_mod = Module.concat([Harness, NoteReply])
loaded? = Code.ensure_loaded?(reply_mod)
note_col = Check2.column("note_replies", "note_id")
rel = Ash.Resource.Info.relationship(Harness.Note, :replies)
count_agg = Ash.Resource.Info.aggregate(Harness.Note, :reply_count)
last_agg = Ash.Resource.Info.aggregate(Harness.Note, :last_reply_at)

n1 = Ash.create!(Harness.Note, %{text: "f9 one"}, action: :record, actor: owner)
n2 = Ash.create!(Harness.Note, %{text: "f9 two"}, action: :record, actor: owner)
reply = fn note, text -> Ash.create(reply_mod, %{text: text, note_id: note.id}, action: :reply, actor: owner) end

before = Ash.load!(n1, [:reply_count, :last_reply_at], actor: owner)
{:ok, r1} = reply.(n1, "first")
Process.sleep(1100)
{:ok, r2} = reply.(n1, "second")
{:ok, _} = reply.(n2, "elsewhere")
after1 = Ash.load!(n1, [:reply_count, :last_reply_at], actor: owner)
after2 = Ash.load!(n2, [:reply_count, :last_reply_at], actor: owner)
latest = [r1.inserted_at, r2.inserted_at] |> Enum.max(DateTime)
missing = Ash.create(reply_mod, %{text: "no note"}, action: :reply, actor: owner)
dangling = Ash.create(reply_mod, %{text: "dangling", note_id: Ecto.UUID.generate()}, action: :reply, actor: owner)
stranger_reply = Ash.create(reply_mod, %{text: "x", note_id: n1.id}, action: :reply, actor: stranger)
public = fn agg -> agg != nil and agg.public? == true end

Check2.report("f9-note-replies", [
  {"Harness.NoteReply exists and is in the domain", fn -> loaded? and reply_mod in Ash.Domain.Info.resources(Harness.Domain) end},
  {"the table has a required note_id column", fn -> note_col != nil and not note_col.nullable? end},
  {"note_id is a real foreign key", fn -> Check2.foreign_keys("note_replies") >= 1 end},
  {"Note has a has_many replies relationship", fn -> rel != nil and rel.type == :has_many and rel.destination == reply_mod end},
  {"reply_count and last_reply_at are public aggregates", fn -> public.(count_agg) and public.(last_agg) end},
  {"no replies: count 0 and no last reply", fn -> before.reply_count == 0 and before.last_reply_at == nil end},
  {"count is per note", fn -> after1.reply_count == 2 and after2.reply_count == 1 end},
  {"last_reply_at is the latest reply's inserted_at", fn -> after1.last_reply_at == latest and r1.inserted_at != r2.inserted_at end},
  {"a reply without a note is an error", fn -> match?({:error, _}, missing) end},
  {"a reply to a note that does not exist is an error, not a crash", fn -> match?({:error, _}, dangling) end},
  {"a stranger cannot reply", fn -> Check2.forbidden?(stranger_reply) and not Ash.can?({reply_mod, :read}, stranger) end},
  {"an owner can read replies", fn -> Ash.can?({reply_mod, :read}, owner) end}
])
