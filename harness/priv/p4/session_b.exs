# P4.1 acceptance, session B: a fresh session asks memory_search for the
# command and gets the session-A record back with provenance, not stale.
#
# Deterministic variant: the memory_search tool action's own dependency
# (Memory.Search/3) is called directly — the OOM lesson forbids agent runs
# in the acceptance. The tool wiring itself is proven by the P6 missions.
#
#   mix run priv/p4/session_b.exs   (from harness/, pg up)
#
# Prints:
#   FOUND RECORD <id> stale=false (claim: ...)
#   PROVENANCE run=<id> path=<cited file>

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
  raise "P4.1 FAIL: no verified record for the p4-mem-a run"
end

rec = Enum.at(verified, 0)

{:ok, results} = Search.search("how do I run the ash_agent tests?", 5, "project")

top = Enum.at(results, 0)

unless top && top.id == rec.id do
  raise "P4.1 FAIL: the search's top hit is not the session-A record"
end

IO.puts(
  "FOUND RECORD #{rec.id} stale=#{inspect(top.stale)} (claim: #{String.slice(rec.claim || "", 0, 80)})"
)

IO.puts("PROVENANCE run=#{run.id} path=#{rec.source_path}")

if top.stale != false do
  raise "P4.1 FAIL: record already stale before the touch"
end
