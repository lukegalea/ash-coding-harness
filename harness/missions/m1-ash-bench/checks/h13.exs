# Check for h13-stale-cited-digest: a memory record citing a file that no Ash module owns still goes stale when the file changes.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

alias Harness.Memory.{Extractor, Staleness}

dir = Path.join(System.tmp_dir!(), "h13-#{System.unique_integer([:positive])}")
File.mkdir_p!(dir)
canary = Path.join(dir, "canary.txt")
File.write!(canary, "version one\n")

digest = Extractor.cited_digest(canary)
record = %{cited_digest: digest, source_path: canary}
fresh? = if digest, do: Staleness.stale?(record), else: :no_digest
File.write!(canary, "version two\n")
changed? = if digest, do: Staleness.stale?(record), else: :no_digest
File.rm!(canary)
gone? = if digest, do: Staleness.stale?(record), else: :no_digest

ash_file = Path.expand("lib/harness/note.ex")
ash_digest = Extractor.cited_digest(ash_file)
missing = Extractor.cited_digest(Path.join(dir, "no-such-file"))
File.rm_rf(dir)

Check2.report("h13-stale-cited-digest", [
  {"a cited non-Ash file has a digest", fn -> is_binary(digest) end},
  {"a record citing it is not stale while the file is unchanged", fn -> fresh? == false end},
  {"it is stale once the file changed", fn -> changed? == true end},
  {"and stale when the file is gone", fn -> gone? == true end},
  {"a cited Ash-owned file digests the way the staleness check does",
   fn -> is_binary(ash_digest) and ash_digest == Staleness.digest(ash_file, File.read!(ash_file)) end},
  {"a file that does not exist has no digest, no crash", fn -> missing == nil end},
  {"no path has no digest", fn -> Extractor.cited_digest(nil) == nil end}
])
