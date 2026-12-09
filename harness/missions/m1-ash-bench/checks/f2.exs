# Check for f2-note-archive: attribute + action shapes, owners-only
# authorization, archive sets archived_at and keeps recorded_at.
Code.require_file(Path.join(__DIR__, "_helper.exs"))

owner = Check.owner()
stranger = Check.stranger()

a = Check.attr(:archived_at)
act = Check.action(:archive)

owner_may = Ash.can?({Harness.Note, :archive}, owner)
stranger_may = Ash.can?({Harness.Note, :archive}, stranger)

note = Ash.create!(Harness.Note, %{text: "f2 check"}, action: :record, actor: owner)
recorded = note.recorded_at
archived = Ash.update!(note, %{}, action: :archive, actor: owner)

forbidden? =
  match?(
    {:error, %Ash.Error.Forbidden{}},
    Ash.update(archived, %{}, action: :archive, actor: stranger)
  )

ok =
  a != nil and Check.type?(a, :utc_datetime) and a.public? == true and
    act != nil and act.type == :update and owner_may and not stranger_may and
    archived.archived_at != nil and archived.recorded_at == recorded and forbidden?

Check.report("f2-note-archive", ok,
  "attr=#{inspect(a != nil && {a.type, a.public?})} act=#{inspect(act != nil && act.type)} " <>
    "may=#{owner_may}/#{stranger_may} archived=#{inspect(archived.archived_at)} " <>
    "recorded_kept=#{archived.recorded_at == recorded} forb=#{forbidden?}"
)
