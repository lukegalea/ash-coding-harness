# Check for f12-note-expiry: expires_at, the expired? calculation, a default :read that hides expired notes (opt-in argument),
# :expired, and a bulk :purge that deletes exactly the expired notes; owners only.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

require Ash.Query

owner = Check.owner()
stranger = Check.stranger()
run = Ecto.UUID.generate()
past = DateTime.utc_now() |> DateTime.add(-3600, :second) |> DateTime.truncate(:second)
future = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.truncate(:second)

mk = fn text, exp ->
  attrs = if exp == :none, do: %{text: text, run_id: run}, else: %{text: text, run_id: run, expires_at: exp}
  Ash.create!(Harness.Note, attrs, action: :record, actor: owner)
end

forever = mk.("f12 no expiry", :none)
soon = mk.("f12 future", future)
gone1 = mk.("f12 past one", past)
gone2 = mk.("f12 past two", past)

in_run = fn query -> query |> Ash.Query.filter(run_id == ^run) end
ids = fn rows -> rows |> Enum.map(& &1.id) |> Enum.sort() end

default_ids = Harness.Note |> in_run.() |> Ash.read!(actor: owner) |> ids.()
all_ids = Harness.Note |> Ash.Query.for_read(:read, %{include_expired: true}) |> in_run.() |> Ash.read!(actor: owner) |> ids.()
explicit_false_ids = Harness.Note |> Ash.Query.for_read(:read, %{include_expired: false}) |> in_run.() |> Ash.read!(actor: owner) |> ids.()
expired_ids = Harness.Note |> Ash.Query.for_read(:expired) |> in_run.() |> Ash.read!(actor: owner) |> ids.()
get_gone = Ash.get(Harness.Note, gone1.id, actor: owner)
get_live = Ash.get(Harness.Note, soon.id, actor: owner)
with_calc = Harness.Note |> Ash.Query.for_read(:read, %{include_expired: true}) |> in_run.() |> Ash.Query.load(:expired?) |> Ash.read!(actor: owner)
flag = fn n -> Enum.find(with_calc, &(&1.id == n.id)).expired? end
by_calc = Harness.Note |> Ash.Query.for_read(:read, %{include_expired: true}) |> in_run.() |> Ash.Query.filter(expired?) |> Ash.read!(actor: owner) |> ids.()

count_run = fn -> Check2.rows("select count(*) from notes where run_id = $1", [Ecto.UUID.dump!(run)]) |> hd() |> hd() end
before_purge = count_run.()
stranger_purge = Ash.bulk_destroy(Harness.Note, :purge, %{}, actor: stranger, return_errors?: true)
after_stranger = count_run.()
purged = Ash.bulk_destroy(Harness.Note, :purge, %{}, actor: owner, return_errors?: true)
remaining = Check2.rows("select text from notes where run_id = $1 order by text", [Ecto.UUID.dump!(run)]) |> List.flatten()
col = Check2.column("notes", "expires_at")
attr = Check.attr(:expires_at)
calc = Check.calc(:expired?)
default_read = Ash.Resource.Info.primary_action(Harness.Note, :read)

Check2.report("f12-note-expiry", [
  {"expires_at is a public optional utc_datetime attribute and column",
   fn -> attr != nil and attr.public? == true and attr.allow_nil? == true and col != nil and col.nullable? and String.starts_with?(col.type, "timestamp") end},
  {"expired? is a public boolean calculation", fn -> calc != nil and calc.public? == true end},
  {"the default read hides expired notes (got #{length(default_ids)} of 4)", fn -> default_ids == Enum.sort([forever.id, soon.id]) end},
  {"include_expired: true returns all four", fn -> all_ids == Enum.sort([forever.id, soon.id, gone1.id, gone2.id]) end},
  {"include_expired: false is the default behaviour", fn -> explicit_false_ids == default_ids end},
  {"the primary read action takes the argument",
   fn -> default_read != nil and Enum.any?(default_read.arguments, &(&1.name == :include_expired)) end},
  {":expired returns only the expired notes", fn -> expired_ids == Enum.sort([gone1.id, gone2.id]) end},
  {"getting an expired note is an error; a live one works", fn -> match?({:error, _}, get_gone) and match?({:ok, %{id: _}}, get_live) end},
  {"expired? is true for past expiries, false for future and for none",
   fn -> flag.(gone1) == true and flag.(gone2) == true and flag.(soon) == false and flag.(forever) == false end},
  {"expired? can be filtered on", fn -> by_calc == Enum.sort([gone1.id, gone2.id]) end},
  {"a stranger cannot purge and nothing is deleted",
   fn -> (match?(%Ash.BulkResult{status: s} when s != :success, stranger_purge) or match?({:error, _}, stranger_purge) or
            match?(%Ash.BulkResult{errors: [_ | _]}, stranger_purge)) and before_purge == 4 and after_stranger == 4 end},
  {"an owner's purge succeeds", fn -> match?(%Ash.BulkResult{status: :success}, purged) end},
  {"purge deleted exactly the expired notes (left: #{inspect(remaining)})", fn -> remaining == ["f12 future", "f12 no expiry"] end}
])
