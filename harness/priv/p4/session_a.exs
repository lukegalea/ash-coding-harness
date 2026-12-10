# P4.1 acceptance, session A: the mission journal yields a verified Record.
#
# Deterministic variant of the programme's "session A completes a P3-style
# mission": the OOM lesson (P3, 2026-11-15) forbids agent runs in the
# acceptance, so the run and its journal step are written to the same tables
# the stepper would write, and the real code paths from there are exercised:
# extraction (the extraction assist, best-effort) + the deterministic promotion gate.
#
#   mix run priv/p4/session_a.exs   (from harness/, pg up)
#
# The vendor code-subject digest is CWD-relative (Path.expand inside the
# vendor shape), so all P4 acceptance components run from harness/.
#
# Prints:
#   RUN COMPLETED <run id>
#   RECORD VERIFIED <id>  (claim: ...)
# HALTs (non-zero exit) if no verified record results.

require Ash.Query
alias Harness.Execution
alias Harness.Memory.{Embedder, Extractor, Record}

owner = Harness.Dev.Seeds.owner()
# CWD-relative (harness/)
canary = "lib/harness/dev/stale_canary.ex"

# Idempotent: the runs table has a unique index on run_key, and mrun retries
# (and repeated acceptance runs) re-insert the same key. Retire the previous
# acceptance artifacts before re-inserting (disposable acceptance data).
Harness.Repo.query(
  "DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE run_key = 'p4-mem-a')",
  []
)

Harness.Repo.query(
  "DELETE FROM memory_records WHERE source_run_id IN (SELECT id FROM runs WHERE run_key = 'p4-mem-a')",
  []
)

Harness.Repo.query("DELETE FROM runs WHERE run_key = 'p4-mem-a'", [])

# 1. A completed run. Raw SQL: the vendor's only create action (:start)
#    kicks off the stepper + a model call; the acceptance must not depend
#    on the OpenAI-compatible for the memory proof.
{:ok, [agent_version]} =
  Ash.read(
    Ash.Query.limit(
      Ash.Query.filter(
        Ash.Query.new(Execution.AgentVersion),
        key: "coder",
        status: "published"
      ),
      1
    ),
    actor: owner
  )

run_id = Ecto.UUID.generate()
step_id = Ecto.UUID.generate()

# Raw SQL needs the 16-byte wire form: the pinned Postgrex uuid encoder
# (deps/postgrex/lib/postgrex/extensions/uuid.ex) accepts only byte_size 16
# and raises DBConnection.EncodeError on the 36-char string form that the
# :uuid Ecto type (and Ash) use.
run_id_raw = Ecto.UUID.dump!(run_id)
step_id_raw = Ecto.UUID.dump!(step_id)
run_input = "How do I run the ash_agent tests?"
run_output = %{"value" => "cd vendor/ash_agent && mix deps.get && mix test"}

step_content =
  "mix test\n\nFinished in 12.3 seconds\nAll 214 tests passed\n\nexit code: 0\n"

tool_call = %{
  "tool" => "bash",
  "input" => %{"command" => "cd vendor/ash_agent && mix test"},
  "output" => step_content
}

# Non-RETURNING insert: Postgrex.Result has rows: nil; num_rows is the count.
{:ok, %{num_rows: 1}} =
  Harness.Repo.query(
    """
    INSERT INTO runs (id, run_key, agent_key, agent_version_id, input, output, status,
      step_seq, step_count, tool_call_count, lease_epoch, lease_expires_at)
    VALUES ($1, 'p4-mem-a', 'coder', $2, $3, $4, 'completed', 0, 1, 1, 1, now())
    """,
    [run_id_raw, Ecto.UUID.dump!(agent_version.id), run_input, run_output]
  )

{:ok, %{num_rows: 1}} =
  Harness.Repo.query(
    "INSERT INTO agent_steps (id, run_id, seq, role, parts, tool_calls)
     VALUES ($1, $2, 0, 'tool', $3, $4)",
    [
      step_id_raw,
      run_id_raw,
      [%{"type" => "tool_result", "content" => step_content}],
      [tool_call]
    ]
  )

IO.puts("RUN COMPLETED #{run_id}")

# 2. Extraction: the real path (extraction JSON mode), best-effort. A failure
#    must not fail the proof (contract: memory is best-effort).
case Harness.Memory.Extractor.extract(run_id, actor: owner) do
  {:ok, records} ->
    IO.puts("EXTRACTED #{length(records)} candidates")

  other ->
    IO.puts("EXTRACT SKIPPED #{inspect(other)}")
end

# 3. Deterministic promotion: every proposed record citing the journaled
#    step verifies (the gate checks the step's recorded exit code).
{:ok, proposed} =
  Ash.read(
    Ash.Query.limit(
      Ash.Query.filter(Ash.Query.new(Record), source_step_id: step_id),
      20
    ),
    actor: owner
  )

verified =
  Enum.reduce(proposed, [], fn rec, acc ->
    case Ash.update(rec, %{evidence: step_id}, action: :promote, actor: owner) do
      {:ok, r} when r.verification_status in [:verified, "verified"] ->
        [r | acc]

      _ ->
        acc
    end
  end)

# 4. Fallback (the extraction assist emitted nothing usable): one hand-journaled record
#    with the cited-file digest, promoted on the same gate. This one is
#    guaranteed: the cited file is the canary, and the acceptance touches
#    exactly it.
#
# The digest goes through the same helper the extractor uses for cited
#    files (Harness.Memory.Extractor.cited_digest/1 -> Staleness.digest/2):
#    the canary is not an Ash-annotated file, so the vendor shape/1 is nil
#    by design; the content digest is what makes the stale probe flip.
verified =
  if verified == [] do
    digest = Extractor.cited_digest(canary)

    unless is_binary(digest) do
      raise "P4.1 FAIL: canary digest uncomputable (path: #{canary})"
    end

    {:ok, rec} =
      Embedder.write(
        %{
          scope: "project",
          record_type: "command",
          claim:
            "How to run the ash_agent tests: cd vendor/ash_agent && mix deps.get && mix test",
          source_path: canary,
          source_run_id: run_id,
          source_step_id: step_id,
          cited_digest: digest
        },
        owner
      )

    case Ash.update(rec, %{evidence: step_id}, action: :promote, actor: owner) do
      {:ok, r} when r.verification_status in [:verified, "verified"] ->
        [r]

      other ->
        raise "P4.1 FAIL: promotion gate unsatisfiable on the journaled step: #{inspect(other)}"
    end
  else
    verified
  end

if verified == [] do
  raise "P4.1 FAIL: no verified record from session A"
else
  Enum.each(verified, fn r ->
    IO.puts("RECORD VERIFIED #{r.id} (claim: #{String.slice(r.claim || "", 0, 80)})")
  end)
end
