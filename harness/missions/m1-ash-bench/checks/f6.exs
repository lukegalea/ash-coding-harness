# Check for f6-note-upsert: `key`, a database-enforced unique (run_id, key), `:record` accepts key and a
# duplicate is an invalid error, `:upsert` updates only the text (same id and recorded_at), owners only.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

owner = Check.owner()
stranger = Check.stranger()

a = Check.attr(:key)
unique_index? =
  Check2.index_defs("notes")
  |> Enum.any?(fn d -> d =~ ~r/UNIQUE/i and d =~ "run_id" and d =~ ~r/\bkey\b/ end)

r1 = Ecto.UUID.generate()
r2 = Ecto.UUID.generate()
r3 = Ecto.UUID.generate()
r4 = Ecto.UUID.generate()
rec = fn attrs -> Ash.create(Harness.Note, attrs, action: :record, actor: owner) end

first = rec.(%{text: "one", run_id: r1, key: "k"})
dup = rec.(%{text: "two", run_id: r1, key: "k"})
same_key_other_run = rec.(%{text: "three", run_id: r2, key: "k"})
keyless_a = rec.(%{text: "kl a", run_id: r1})
keyless_b = rec.(%{text: "kl b", run_id: r1})
nil_run_a = rec.(%{text: "nr a", key: "nk"})
nil_run_b = rec.(%{text: "nr b", key: "nk"})

up = fn attrs -> Ash.create(Harness.Note, attrs, action: :upsert, actor: owner) end
{:ok, u1} = up.(%{text: "first", run_id: r3, key: "z"})
Process.sleep(1100)
u2 = up.(%{text: "second", run_id: r3, key: "z"})
u_other = up.(%{text: "elsewhere", run_id: r4, key: "z"})
rows_for_z = Check2.rows("select count(*) from notes where run_id = $1 and key = 'z'", [Check.uuid(r3)]) |> hd() |> hd()
stored = Ash.get!(Harness.Note, u1.id, actor: owner)
stranger_up = Ash.create(Harness.Note, %{text: "x", run_id: r3, key: "z"}, action: :upsert, actor: stranger)

Check2.report("f6-note-upsert", [
  {"key attribute shape", fn -> a != nil and Check.type?(a, :string) and a.public? == true and a.allow_nil? == true end},
  {"the database has a unique index on run_id and key", fn -> unique_index? end},
  {":record accepts a key", fn -> match?({:ok, %{key: "k"}}, first) end},
  {"a duplicate (run_id, key) is an invalid error", fn -> Check2.invalid?(dup) end},
  {"the same key in another run is fine", fn -> match?({:ok, _}, same_key_other_run) end},
  {"notes without a key never conflict", fn -> match?({:ok, _}, keyless_a) and match?({:ok, _}, keyless_b) end},
  {"notes without a run_id never conflict", fn -> match?({:ok, _}, nil_run_a) and match?({:ok, _}, nil_run_b) end},
  {"upsert creates the note", fn -> u1.text == "first" and u1.key == "z" and u1.run_id == r3 end},
  {"upsert on the same run and key updates the text and keeps id", fn -> match?({:ok, %{text: "second"}}, u2) and elem(u2, 1).id == u1.id end},
  {"upsert keeps recorded_at", fn -> elem(u2, 1).recorded_at == u1.recorded_at and stored.recorded_at == u1.recorded_at end},
  {"upsert left exactly one row", fn -> rows_for_z == 1 end},
  {"the text is stored", fn -> stored.text == "second" end},
  {"upsert in another run creates its own row", fn -> match?({:ok, _}, u_other) and elem(u_other, 1).id != u1.id end},
  {"a stranger cannot upsert", fn -> Check2.forbidden?(stranger_up) end},
  {"owners can upsert, strangers cannot (can?)",
   fn -> Ash.can?({Harness.Note, :upsert}, owner) and not Ash.can?({Harness.Note, :upsert}, stranger) end}
])
