# Check for f10-note-share: the NoteShare resource (FK, unique per note and grantee), the shares relationship, read access
# for grantees on exactly their shared notes, :revise for owners and editing grantees only.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

require Ash.Query

owner = Check.owner()
g1 = %{id: "bench-g1", type: :person, roles: []}
g2 = %{id: "bench-g2", type: :person, roles: []}
share_mod = Module.concat([Harness, NoteShare])
loaded? = Code.ensure_loaded?(share_mod)

run = Ecto.UUID.generate()
mk = fn text -> Ash.create!(Harness.Note, %{text: text, run_id: run}, action: :record, actor: owner) end
n_ro = mk.("f10 read-only share")
n_rw = mk.("f10 editable share")
n_none = mk.("f10 unshared")
n_g2 = mk.("f10 shared with g2 only")

share = fn note, who, edit? ->
  attrs = if edit? == :default, do: %{note_id: note.id, grantee: who}, else: %{note_id: note.id, grantee: who, can_edit: edit?}
  Ash.create(share_mod, attrs, action: :share, actor: owner)
end

{:ok, s1} = share.(n_ro, g1.id, :default)
{:ok, s2} = share.(n_rw, g1.id, true)
{:ok, _} = share.(n_g2, g2.id, false)
dup = share.(n_ro, g1.id, true)

ids = fn actor ->
  Harness.Note
  |> Ash.Query.filter(run_id == ^run)
  |> Ash.read(actor: actor)
  |> case do
    {:ok, rows} -> rows |> Enum.map(& &1.id) |> Enum.sort()
    {:error, _} -> :error
  end
end

none_visible? = fn actor -> ids.(actor) in [[], :error] end
g1_ids = ids.(g1)
owner_ids = ids.(owner)
revise = fn note, actor, text -> Ash.update(note, %{text: text}, action: :revise, actor: actor) end
text_of = fn note -> Ash.get!(Harness.Note, note.id, actor: owner).text end

r_ro = revise.(n_ro, g1, "hijacked")
r_none = revise.(n_none, g1, "hijacked")
r_other = revise.(n_g2, g1, "hijacked")
r_rw = revise.(n_rw, g1, "edited by g1")
r_owner = revise.(n_none, owner, "edited by owner")
r_stranger = revise.(n_rw, %{id: "bench-nobody", type: :person, roles: []}, "x")

g1_get = Ash.get(Harness.Note, n_none.id, actor: g1)
g1_create = Ash.create(Harness.Note, %{text: "by grantee"}, action: :record, actor: g1)
g1_share = Ash.create(share_mod, %{note_id: n_none.id, grantee: g1.id}, action: :share, actor: g1)
g1_read_shares = Ash.read(share_mod, actor: g1)
col = Check2.column("note_shares", "note_id")
rel = Ash.Resource.Info.relationship(Harness.Note, :shares)
edit_attr = Ash.Resource.Info.attribute(share_mod, :can_edit)
idx = Check2.index_defs("note_shares") |> Enum.filter(&(&1 =~ ~r/UNIQUE/i and &1 =~ "note_id" and &1 =~ "grantee"))

Check2.report("f10-note-share", [
  {"Harness.NoteShare exists and is in the domain", fn -> loaded? and share_mod in Ash.Domain.Info.resources(Harness.Domain) end},
  {"note_id is a required column with a real foreign key", fn -> col != nil and not col.nullable? and Check2.foreign_keys("note_shares") >= 1 end},
  {"can_edit is a boolean defaulting to false, never nil",
   fn -> edit_attr != nil and Check.type?(edit_attr, :boolean) and edit_attr.allow_nil? == false and s1.can_edit == false and s2.can_edit == true end},
  {"Note has a has_many shares relationship", fn -> rel != nil and rel.type == :has_many and rel.destination == share_mod end},
  {"a second share of the same note with the same grantee is an invalid error", fn -> Check2.invalid?(dup) end},
  {"... and a unique index on note_id and grantee exists", fn -> idx != [] end},
  {"the owner reads every note of the run", fn -> length(owner_ids) == 4 end},
  {"a grantee reads exactly the notes shared with them", fn -> g1_ids == Enum.sort([n_ro.id, n_rw.id]) end},
  {"an actor with no share reads none of them", fn -> none_visible?.(%{id: "bench-nobody", type: :person, roles: []}) end},
  {"another grantee reads only their own", fn -> ids.(g2) == [n_g2.id] end},
  {"a grantee cannot fetch an unshared note", fn -> match?({:error, _}, g1_get) end},
  {"a read-only grantee cannot revise (forbidden) and the text is unchanged",
   fn -> Check2.forbidden?(r_ro) and text_of.(n_ro) == "f10 read-only share" end},
  {"a grantee cannot revise an unshared note, nor another grantee's", fn -> match?({:error, _}, r_none) and match?({:error, _}, r_other) end},
  {"an editing grantee can revise, and it is stored", fn -> match?({:ok, %{text: "edited by g1"}}, r_rw) and text_of.(n_rw) == "edited by g1" end},
  {"an owner can revise any note", fn -> match?({:ok, %{text: "edited by owner"}}, r_owner) end},
  {"an actor with no share cannot revise", fn -> match?({:error, _}, r_stranger) and text_of.(n_rw) == "edited by g1" end},
  {"a grantee cannot create notes", fn -> Check2.forbidden?(g1_create) end},
  {"a grantee cannot create shares", fn -> Check2.forbidden?(g1_share) end},
  {"a grantee cannot read shares", fn -> Check2.forbidden?(g1_read_shares) end}
])
