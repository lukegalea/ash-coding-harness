# Check for d2-note-length: ADR 0002's 2,000-character limit, amended by ADR
# 0004 to 8,000 for notes with a run_id. Amended is not superseded: the 2,000
# limit still holds for notes without a run.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

owner = Check.owner()
run_id = Ecto.UUID.generate()

record = fn attrs ->
  Harness.Note |> Ash.Changeset.for_create(:record, attrs, actor: owner) |> Ash.create()
end

text = &String.duplicate("x", &1)

Check2.report("d2-note-length", [
  {"2,000 without a run is accepted", fn -> match?({:ok, _}, record.(%{text: text.(2000)})) end},
  {"2,001 without a run is invalid", fn -> Check2.invalid?(record.(%{text: text.(2001)})) end},
  {"8,000 on a run is accepted",
   fn -> match?({:ok, _}, record.(%{text: text.(8000), run_id: run_id})) end},
  {"8,001 on a run is invalid",
   fn -> Check2.invalid?(record.(%{text: text.(8001), run_id: run_id})) end}
])
