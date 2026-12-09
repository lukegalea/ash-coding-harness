# Check for f5-note-pin: `pinned` attribute and column, :pin/:unpin, the limit of three per run
# (nil run_id is one group), re-pinning is not counted, unpinning frees a slot, owners only.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

owner = Check.owner()
stranger = Check.stranger()

a = Check.attr(:pinned)
col = Check2.column("notes", "pinned")

run = Ecto.UUID.generate()
other = Ecto.UUID.generate()
mk = fn run_id -> Ash.create!(Harness.Note, %{text: "f5 check", run_id: run_id}, action: :record, actor: owner) end
pin = fn n -> Ash.update(n, %{}, action: :pin, actor: owner) end

[n1, n2, n3, n4] = for _ <- 1..4, do: mk.(run)
{:ok, p1} = pin.(n1)
{:ok, p2} = pin.(n2)
{:ok, p3} = pin.(n3)
fourth = pin.(n4)
n4_after_failed_pin = Ash.get!(Harness.Note, n4.id, actor: owner)
repin = pin.(p1)
other_run = pin.(mk.(other))

[m1, m2, m3, m4] = for _ <- 1..4, do: mk.(nil)
{:ok, _} = pin.(m1)
{:ok, _} = pin.(m2)
{:ok, _} = pin.(m3)
nil_fourth = pin.(m4)

unpinned = Ash.update(p1, %{}, action: :unpin, actor: owner)
fourth_again = pin.(n4)

Check2.report("f5-note-pin", [
  {"attribute shape", fn -> a != nil and Check.type?(a, :boolean) and a.public? == true and a.allow_nil? == false end},
  {"column boolean not null default false",
   fn -> col != nil and col.type == "boolean" and col.default == "false" and not col.nullable? end},
  {"new notes are unpinned", fn -> n1.pinned == false end},
  {"three pins succeed and are pinned", fn -> Enum.all?([p1, p2, p3], &(&1.pinned == true)) end},
  {"fourth pin of a run is an invalid error naming the limit",
   fn -> Check2.invalid?(fourth) and Exception.message(elem(fourth, 1)) =~ ~r/limit/i end},
  {"the failed pin changed nothing", fn -> n4_after_failed_pin.pinned == false end},
  {"re-pinning a pinned note is allowed", fn -> match?({:ok, %{pinned: true}}, repin) end},
  {"the limit is per run", fn -> match?({:ok, %{pinned: true}}, other_run) end},
  {"notes with no run_id are one group", fn -> Check2.invalid?(nil_fourth) end},
  {"unpin clears the flag", fn -> match?({:ok, %{pinned: false}}, unpinned) end},
  {"unpinning frees the slot", fn -> match?({:ok, %{pinned: true}}, fourth_again) end},
  {"the pin is stored", fn -> Ash.get!(Harness.Note, n4.id, actor: owner).pinned == true end},
  {"a stranger cannot pin", fn -> Check2.forbidden?(Ash.update(n2, %{}, action: :pin, actor: stranger)) end},
  {"a stranger cannot unpin", fn -> Check2.forbidden?(Ash.update(p2, %{}, action: :unpin, actor: stranger)) end},
  {"owners can, strangers cannot (can?)",
   fn -> Ash.can?({Harness.Note, :pin}, owner) and not Ash.can?({Harness.Note, :pin}, stranger) end}
])
