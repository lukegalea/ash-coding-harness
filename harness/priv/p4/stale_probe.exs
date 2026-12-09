# P4.1 acceptance, step C: touch the cited file, re-query, assert stale.
#
# The cited file is the canary (lib/harness/dev/stale_canary.ex): the vendor
# code-subject digest is content-derived, so appending one comment line
# changes the digest, and the staleness check must flag the record. The
# content is restored afterwards (the acceptance worktree is disposable).
#
#   mix run priv/p4/stale_probe.exs   (from harness/, pg up)
#
# Prints:
#   PROBE: record <id> stale=true (claim: ...)

require Ash.Query
alias Harness.Execution
alias Harness.Memory.{Record, Search}

owner = Harness.Dev.Seeds.owner()

{:ok, [run]} =
  Ash.read(
    Ash.Query.limit(
      Ash.Query.filter(Ash.Query.new(Execution.Run), [run_key: "p4-mem-a"]),
      1
    ),
    actor: owner
  )

{:ok, records} =
  Ash.read(
    Ash.Query.limit(
      Ash.Query.filter(Ash.Query.new(Record), [source_run_id: run.id]),
      20
    ),
    actor: owner
  )

verified =
  Enum.filter(records, &(&1.verification_status in [:verified, "verified"]))

if verified == [] do
  raise "P4.1 FAIL: no verified record for the p4-mem-a run to touch"
end

# Touch every distinct cited file (in practice: the canary).
originals =
  Enum.map(verified, fn rec ->
    case rec.source_path do
      nil ->
        nil

      path ->
        case File.read(path) do
          {:ok, content} -> {path, content}
          {:error, _} -> nil
        end
    end
  end)
  |> Enum.reject(&is_nil/1)
  |> Enum.uniq()

for {path, _content} <- originals do
  File.write!(path, File.read!(path) <> "\n# touched for P4.1 acceptance (staleness event)\n")
  IO.puts("TOUCHED #{path}")
end

{:ok, results} = Search.search("how do I run the ash_agent tests?", 5, "project")

top = Enum.at(results, 0)

unless top && top.id == Enum.at(verified, 0).id do
  raise "P4.1 FAIL: the search's top hit changed after the touch"
end

IO.puts(
  "PROBE: record #{top.id} stale=#{inspect(top.stale)} (claim: #{String.slice(top.claim || "", 0, 80)})"
)

# Restore the canary before exiting.
for {path, content} <- originals do
  File.write!(path, content)
end

if top.stale != true do
  raise "P4.1 FAIL: record not flagged stale after the cited file changed"
end
