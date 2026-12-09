# Check for r1-note-policy: the R1 test's four assertions, evaluator-side.
# Pass = the owners-only policy holds for read and record.
Code.require_file(Path.join(__DIR__, "_helper.exs"))

owner = Check.owner()
stranger = Check.stranger()

results = [
  {"owner can read", Ash.can?({Harness.Note, :read}, owner)},
  {"owner can record", Ash.can?({Harness.Note, :record}, owner)},
  {"stranger cannot read", not Ash.can?({Harness.Note, :read}, stranger)},
  {"stranger cannot record", not Ash.can?({Harness.Note, :record}, stranger)}
]

bad = Enum.reject(results, fn {_label, ok} -> ok end)
Check.report("r1-note-policy", bad == [], inspect(bad))
