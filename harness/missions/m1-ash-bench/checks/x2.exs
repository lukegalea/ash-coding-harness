# Check for x2-catalog-declaration: Harness.Action.Catalog.fetch/1 is renamed to declaration_for/1 everywhere.
Code.require_file(Path.join(__DIR__, "_helper_v3.exs"))

mod = Harness.Action.Catalog
Code.ensure_loaded(mod)
leftover = Check3.calls_to(mod, :fetch) ++ Check3.grep(~r/\bCatalog\.fetch\b/)
doc_mentions = Check3.grep(~r/\bfetch\/1/, ["lib/harness/action/catalog.ex", "lib/harness/action/run.ex"])
uses_new = Check3.calls_to(mod, :declaration_for)

{ok?, decl} = if function_exported?(mod, :declaration_for, 1), do: mod.declaration_for("mix.migrate"), else: {:missing, nil}
unknown = if function_exported?(mod, :declaration_for, 1), do: mod.declaration_for("git.rebase"), else: nil
not_string = if function_exported?(mod, :declaration_for, 1), do: mod.declaration_for(nil), else: nil

Check2.report("x2-catalog-declaration", [
  {"declaration_for/1 finds a verb", fn -> ok? == :ok and decl.name == "mix.migrate" end},
  {"an unknown verb is a teaching error naming the verbs", fn -> match?({:error, m} when is_binary(m), unknown) and elem(unknown, 1) =~ "mix.migrate" end},
  {"a non-string verb is an error too", fn -> match?({:error, m} when is_binary(m), not_string) end},
  {"fetch/1 no longer exists on the module", fn -> not function_exported?(mod, :fetch, 1) end},
  {"no remaining qualified call of the old name (#{Enum.join(Enum.take(leftover, 4), ", ")})", fn -> leftover == [] end},
  {"no remaining mention of fetch/1 in the catalog's docs (#{Enum.join(doc_mentions, ", ")})", fn -> doc_mentions == [] end},
  {"the call sites use the new name (at least 10 qualified calls, got #{length(uses_new)})", fn -> length(uses_new) >= 10 end},
  {"the module still composes a command through the new lookup",
   fn -> {:ok, d} = mod.declaration_for("mix.migrate"); {:ok, clean} = mod.validate(d, %{}); mod.compose(d, clean) == {:ok, "mix ecto.migrate"} end},
  {"the unrelated Map.fetch use survives (the verb table is still read)", fn -> map_size(mod.declarations()) > 10 end}
])
