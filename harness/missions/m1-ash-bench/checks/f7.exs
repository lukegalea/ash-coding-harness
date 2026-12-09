# Check for f7-note-bulk: a generic :record_many action, all-or-nothing, ordered, bounded, owners only.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

owner = Check.owner()
stranger = Check.stranger()

act = Check.action(:record_many)

call = fn texts, run_id, actor ->
  input = if run_id, do: %{texts: texts, run_id: run_id}, else: %{texts: texts}

  Harness.Note
  |> Ash.ActionInput.for_action(:record_many, input, actor: actor)
  |> Ash.run_action()
end

r_ok = Ecto.UUID.generate()
r_blank = Ecto.UUID.generate()
r_big = Ecto.UUID.generate()
r_max = Ecto.UUID.generate()
r_str = Ecto.UUID.generate()

ok = call.(["a", "b", "c"], r_ok, owner)
blank = call.(["x", "   ", "z"], r_blank, owner)
empty_string = call.(["x", "", "z"], r_blank, owner)
empty_list = call.([], r_blank, owner)
big = call.(for(i <- 1..51, do: "n#{i}"), r_big, owner)
max = call.(for(i <- 1..50, do: "n#{i}"), r_max, owner)
no_run = call.(["solo"], nil, owner)
stranger_call = call.(["s"], r_str, stranger)
missing = Harness.Note |> Ash.ActionInput.for_action(:record_many, %{}, actor: owner) |> Ash.run_action()

Check2.report("f7-note-bulk", [
  {"a generic action", fn -> act != nil and act.type == :action end},
  {"returns the created notes in order, with the run_id",
   fn ->
     match?({:ok, [_, _, _]}, ok) and Enum.map(elem(ok, 1), & &1.text) == ["a", "b", "c"] and
       Enum.all?(elem(ok, 1), &(&1.run_id == r_ok)) and Enum.all?(elem(ok, 1), &match?(%Harness.Note{}, &1))
   end},
  {"the notes are stored", fn -> Check2.count_notes(r_ok) == 3 end},
  {"a whitespace-only text fails with an invalid error", fn -> Check2.invalid?(blank) end},
  {"nothing is created when one text is blank", fn -> Check2.count_notes(r_blank) == 0 end},
  {"an empty text fails with an invalid error", fn -> Check2.invalid?(empty_string) end},
  {"an empty list fails with an invalid error", fn -> Check2.invalid?(empty_list) end},
  {"51 texts fail with an invalid error and create nothing", fn -> Check2.invalid?(big) and Check2.count_notes(r_big) == 0 end},
  {"50 texts are fine", fn -> match?({:ok, l} when length(l) == 50, max) and Check2.count_notes(r_max) == 50 end},
  {"run_id is optional", fn -> match?({:ok, [%{run_id: nil, text: "solo"}]}, no_run) end},
  {"texts is required", fn -> Check2.invalid?(missing) end},
  {"a stranger is forbidden and creates nothing", fn -> Check2.forbidden?(stranger_call) and Check2.count_notes(r_str) == 0 end}
])
