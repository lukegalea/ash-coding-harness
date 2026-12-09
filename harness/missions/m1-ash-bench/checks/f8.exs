# Check for f8-note-auditor: auditors read notes but see no text (ForbiddenField), cannot create; owners see
# everything; any other actor is still forbidden.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

require Ash.Query

owner = Check.owner()
stranger = Check.stranger()
auditor = Check2.auditor()
viewer = %{id: "bench-viewer", type: :person, roles: ["viewer"]}

run = Ecto.UUID.generate()
note = Ash.create!(Harness.Note, %{text: "secret words", run_id: run}, action: :record, actor: owner)

audited = Harness.Note |> Ash.Query.filter(id == ^note.id) |> Ash.read(actor: auditor)
owned = Harness.Note |> Ash.Query.filter(id == ^note.id) |> Ash.read!(actor: owner)
audited_note = with {:ok, [n]} <- audited, do: n, else: (_ -> nil)
auditor_create = Ash.create(Harness.Note, %{text: "by auditor"}, action: :record, actor: auditor)

Check2.report("f8-note-auditor", [
  {"an auditor can read notes", fn -> match?({:ok, [_]}, audited) and Ash.can?({Harness.Note, :read}, auditor) end},
  {"the auditor's text is a forbidden field", fn -> match?(%Ash.ForbiddenField{}, audited_note.text) end},
  {"id, run_id and recorded_at stay visible",
   fn -> audited_note.id == note.id and audited_note.run_id == run and audited_note.recorded_at == note.recorded_at end},
  {"an owner still sees the text", fn -> match?([%{text: "secret words"}], owned) end},
  {"an auditor cannot create (can?)", fn -> not Ash.can?({Harness.Note, :record}, auditor) end},
  {"an auditor's create is forbidden", fn -> Check2.forbidden?(auditor_create) end},
  {"no note was created by the auditor", fn -> Check2.rows("select count(*) from notes where text = 'by auditor'") == [[0]] end},
  {"an owner can create", fn -> Ash.can?({Harness.Note, :record}, owner) end},
  {"a stranger (no roles) cannot read", fn -> not Ash.can?({Harness.Note, :read}, stranger) and Check2.forbidden?(Ash.read(Harness.Note, actor: stranger)) end},
  {"another role cannot read", fn -> not Ash.can?({Harness.Note, :read}, viewer) and Check2.forbidden?(Ash.read(Harness.Note, actor: viewer)) end},
  {"no actor cannot read", fn -> Check2.forbidden?(Ash.read(Harness.Note, actor: nil)) end},
  {"a stranger cannot create", fn -> not Ash.can?({Harness.Note, :record}, stranger) end}
])
