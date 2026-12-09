# Check for f3-note-age: public calculation age_days = whole days since
# recorded_at, non-negative. 10 days back -> ~10, fresh -> 0.
Code.require_file(Path.join(__DIR__, "_helper.exs"))

owner = Check.owner()
c = Check.calc(:age_days)

note = Ash.create!(Harness.Note, %{text: "f3 check"}, action: :record, actor: owner)

Harness.Repo.query!(
  "update notes set recorded_at = now() - interval '10 days' where id = $1",
  [Check.uuid(note.id)]
)

age10 = note |> Ash.reload!(actor: owner, authorize?: false) |> Ash.load!([:age_days], actor: owner, authorize?: false) |> Map.get(:age_days)

Harness.Repo.query!("update notes set recorded_at = now() where id = $1", [Check.uuid(note.id)])

age0 = note |> Ash.reload!(actor: owner, authorize?: false) |> Ash.load!([:age_days], actor: owner, authorize?: false) |> Map.get(:age_days)

ok = c != nil and c.public? == true and is_integer(age10) and age10 in 9..11 and age0 == 0

Check.report("f3-note-age", ok,
  "calc=#{inspect(c != nil && c.public?)} age10=#{inspect(age10)} age0=#{inspect(age0)}"
)
