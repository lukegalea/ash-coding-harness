# Check for x1-record-fingerprint: Harness.Induction.Record.digest/1 is renamed to fingerprint/1 everywhere, and nothing
# else called digest was touched. (The suite check, run by the evaluator, proves the call sites compile and still work.)
Code.require_file(Path.join(__DIR__, "_helper_v3.exs"))

mod = Harness.Induction.Record
leftover = Check3.calls_to(mod, :digest) ++ Check3.grep(~r/\b(Record|Ind)\.digest\b/)
doc_mentions = Check3.grep(~r/\bdigest\/1/, ["lib/harness/induction/record.ex"])
uses_new = Check3.calls_to(mod, :fingerprint)

Code.ensure_loaded(mod)
Code.ensure_loaded(Harness.Induction.Split)
Code.ensure_loaded(Harness.Memory.Staleness)
Code.ensure_loaded(Harness.Intent.Record)

Check2.report("x1-record-fingerprint", [
  {"fingerprint/1 exists and gives the old digests",
   fn ->
     function_exported?(mod, :fingerprint, 1) and
       mod.fingerprint(%{a: 1, b: [1, 2]}) == "8baa73198470c7bb4c3ce142a8fd651affc0310d878bb9bd159e37a573fb4874" and
       mod.key(:space, %{a: 1}) == "space:015abd7f5cc57a2d"
   end},
  {"digest/1 no longer exists on the module", fn -> not function_exported?(mod, :digest, 1) end},
  {"no remaining call site of the old name (#{Enum.join(Enum.take(leftover, 4), ", ")})", fn -> leftover == [] end},
  {"no remaining mention of digest/1 in the module's docs (#{Enum.join(doc_mentions, ", ")})", fn -> doc_mentions == [] end},
  {"the call sites use the new name (at least 5 calls, got #{length(uses_new)})", fn -> length(uses_new) >= 5 end},
  {"corpus_digest/1 and key/2 are untouched", fn -> function_exported?(mod, :corpus_digest, 1) and function_exported?(mod, :key, 2) end},
  {"Split.digest/1 and Staleness.digest/2 are untouched",
   fn -> function_exported?(Harness.Induction.Split, :digest, 1) and function_exported?(Harness.Memory.Staleness, :digest, 2) end},
  {"Harness.Intent.Record still has its digest field", fn -> Map.has_key?(struct(Harness.Intent.Record), :digest) end}
])
