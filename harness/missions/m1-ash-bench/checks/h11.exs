# Check for h11-clause-dedupe: an induced clause already in the instructions is deduped whatever its case and punctuation, and
# an unknown clause id is refused with a message that names it.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

alias Harness.Induction.CoderPrompts

failure = [%{key: "r1", error_code: "rerun_failing"}]
clause = Enum.find(CoderPrompts.clauses(), &(&1.id == "vary_the_approach"))
plain = "Intro. #{clause.text} Outro."
shouted = "Intro. IF A TEST STILL FAILS AFTER YOUR FIX -- change the approach, instead of running it   UNCHANGED!! Outro."
elsewhere = "Intro. Always keep your diffs small. Outro."

proposed = fn instructions -> CoderPrompts.induce(failure, instructions, 1) |> Enum.map(& &1.id) end

base = "Be careful. do not re-read the file to confirm an edit."

raised =
  try do
    CoderPrompts.apply_block(base, [%{id: "be_excellent", text: "x.", induced_by: []}], 1)
    :no_raise
  rescue
    e -> {e.__struct__, Exception.message(e)}
  end

Check2.report("h11-clause-dedupe", [
  {"a clause the instructions state verbatim is deduped", fn -> proposed.(plain) == [] end},
  {"a clause the instructions state in other case, punctuation and spacing is deduped (proposed #{inspect(proposed.(shouted))})",
   fn -> proposed.(shouted) == [] end},
  {"a clause the instructions do not state is still proposed", fn -> proposed.(elsewhere) == ["vary_the_approach"] end},
  {"an unknown clause id raises ArgumentError naming the id (got #{inspect(raised)})",
   fn -> match?({ArgumentError, msg} when is_binary(msg), raised) and elem(raised, 1) =~ "be_excellent" end}
])
