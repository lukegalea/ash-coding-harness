# Check for f13-note-quota: NoteQuota (unique per run, max_notes >= 1, upsert :set), the notes relationship on run_id, used and
# remaining, and Note :record refusing a note beyond the quota; unlimited without a run or without a quota.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

owner = Check.owner()
stranger = Check.stranger()
quota_mod = Module.concat([Harness, NoteQuota])
loaded? = Code.ensure_loaded?(quota_mod)

run = Ecto.UUID.generate()
other = Ecto.UUID.generate()
free = Ecto.UUID.generate()
set = fn run_id, max, actor -> Ash.create(quota_mod, %{run_id: run_id, max_notes: max}, action: :set, actor: actor) end
note = fn run_id -> Ash.create(Harness.Note, %{text: "f13", run_id: run_id}, action: :record, actor: owner) end
usage = fn q -> Ash.load!(q, [:used, :remaining], actor: owner) end

{:ok, q} = set.(run, 2, owner)
{:ok, q_other} = set.(other, 1, owner)
before = usage.(q)
other_before = usage.(q_other)
{:ok, _} = note.(run)
{:ok, _} = note.(run)
one_used = usage.(q)
third = note.(run)
count_run = fn r -> Check2.rows("select count(*) from notes where run_id = $1", [Ecto.UUID.dump!(r)]) |> hd() |> hd() end
after_third = count_run.(run)
{:ok, _} = note.(other)
other_second = note.(other)
unlimited = for _ <- 1..4, do: note.(free)
no_run = for _ <- 1..3, do: Ash.create(Harness.Note, %{text: "f13 no run"}, action: :record, actor: owner)

{:ok, raised} = set.(run, 5, owner)
raised_used = usage.(raised)
fourth = note.(run)
{:ok, lowered} = set.(run, 1, owner)
lowered_used = usage.(lowered)
after_lower = note.(run)
rows_for_run = Check2.rows("select count(*) from note_quotas where run_id = $1", [Ecto.UUID.dump!(run)]) |> hd() |> hd()
zero = set.(Ecto.UUID.generate(), 0, owner)
negative = set.(Ecto.UUID.generate(), -3, owner)
no_run_id = Ash.create(quota_mod, %{max_notes: 3}, action: :set, actor: owner)
stranger_set = set.(Ecto.UUID.generate(), 3, stranger)
stranger_read = Ash.read(quota_mod, actor: stranger)

rel = Ash.Resource.Info.relationship(quota_mod, :notes)
used_agg = Ash.Resource.Info.aggregate(quota_mod, :used)
rem_calc = Ash.Resource.Info.calculation(quota_mod, :remaining)
uniq = Check2.index_defs("note_quotas") |> Enum.filter(&(&1 =~ ~r/UNIQUE/i and &1 =~ "run_id"))
msg = fn {:error, e} -> Exception.message(e) end

Check2.report("f13-note-quota", [
  {"Harness.NoteQuota exists and is in the domain", fn -> loaded? and quota_mod in Ash.Domain.Info.resources(Harness.Domain) end},
  {"run_id is unique in the database", fn -> uniq != [] end},
  {"notes is a has_many on run_id and used and remaining are public",
   fn ->
     rel != nil and rel.type == :has_many and rel.destination == Harness.Note and rel.source_attribute == :run_id and
       rel.destination_attribute == :run_id and used_agg != nil and used_agg.public? == true and rem_calc != nil and rem_calc.public? == true
   end},
  {"a fresh quota has used 0 and remaining max_notes", fn -> before.used == 0 and before.remaining == 2 end},
  {"used counts the run's notes only", fn -> one_used.used == 2 and one_used.remaining == 0 and other_before.used == 0 end},
  {"a note beyond the quota is an invalid error mentioning the quota",
   fn -> Check2.invalid?(third) and msg.(third) =~ ~r/quota/i end},
  {"the refused note was not created", fn -> after_third == 2 end},
  {"the quota is per run: another run is limited by its own", fn -> Check2.invalid?(other_second) end},
  {"a run without a quota is unlimited", fn -> Enum.all?(unlimited, &match?({:ok, _}, &1)) end},
  {"notes without a run_id are unlimited", fn -> Enum.all?(no_run, &match?({:ok, _}, &1)) end},
  {"set on an existing run updates max_notes, it does not fail or duplicate",
   fn -> raised.max_notes == 5 and rows_for_run == 1 and raised.id == q.id end},
  {"after raising, the run can add notes again", fn -> match?({:ok, _}, fourth) and raised_used.remaining == 3 end},
  {"lowering below the usage is allowed and remaining never goes negative",
   fn -> lowered.max_notes == 1 and lowered_used.used == 3 and lowered_used.remaining == 0 end},
  {"... but the run cannot add more", fn -> Check2.invalid?(after_lower) end},
  {"max_notes must be at least 1", fn -> Check2.invalid?(zero) and Check2.invalid?(negative) end},
  {"run_id is required", fn -> match?({:error, _}, no_run_id) end},
  {"a stranger can neither set nor read quotas", fn -> Check2.forbidden?(stranger_set) and Check2.forbidden?(stranger_read) end}
])
