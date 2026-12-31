defmodule Harness.Promotion.SlotRoundTripTest do
  @moduledoc """
  The promotion slot round-trip on the harness base: an evidence-backed check →
  a person's accept bound to its digest → promote — and the judge residual when
  the decoder declines (`docs/design/2026-12-30-promotion-slots.md`, PR 2).

  The judge is off in the suite, which is the honest shape of the residual
  test: the judge declining ("no judge is configured") is exactly the
  `:unknown` that must never be coerced, and the slot's residual route answers
  it through `Harness.Mission.Judge.verdict/3` unchanged.
  """

  use ExUnit.Case, async: false

  require Ash.Query

  alias Harness.Execution.Run
  alias Harness.Promotion.{Candidate, CheckRecord, Seed, Slot, ShadowRun}
  alias Harness.Repo

  @decoder Harness.Promotion.Test.Decoder

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)

    case Ecto.Adapters.SQL.query(Repo, "SELECT to_regclass('promotion_slots')") do
      {:ok, %{rows: [[nil]]}} ->
        raise "harness test database is not migrated (promotion_slots missing)"

      _ ->
        :ok
    end
  end

  setup do
    # A completed run row the proposal ref and the accept record hang off: the
    # runs table's identity is what `disposition/2` reads. The agent version is
    # a stand-in row (the runs table's foreign key needs it; nothing reads it).
    version_id = Ecto.UUID.generate()
    run_id = Ecto.UUID.generate()

    Ecto.Adapters.SQL.query!(
      Repo,
      "INSERT INTO agent_versions (id, key, version, instructions, model_profile, limits, content_hash) " <>
        "VALUES ($1, 'promotion-fix', 1, '{}', '{}', '{}', 'test')",
      [Ecto.UUID.dump!(version_id)]
    )

    Ecto.Adapters.SQL.query!(
      Repo,
      "INSERT INTO runs (id, run_key, agent_key, agent_version_id, status) " <>
        "VALUES ($1, $2, 'promotion-fix', $3, 'completed')",
      [Ecto.UUID.dump!(run_id), "promotion-fix-#{run_id}", Ecto.UUID.dump!(version_id)]
    )

    on_exit(fn ->
      for sql <- [
            "DELETE FROM promotion_seam_rows",
            "DELETE FROM promotion_shadow_runs",
            "DELETE FROM promotion_candidates",
            "DELETE FROM promotion_slots",
            "DELETE FROM promotion_check_records"
          ],
          do: Ecto.Adapters.SQL.query!(Repo, sql, [])

      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM evidence WHERE run_id = $1", [
        Ecto.UUID.dump!(run_id)
      ])

      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM runs WHERE id = $1", [Ecto.UUID.dump!(run_id)])
      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM agent_versions WHERE id = $1", [
        Ecto.UUID.dump!(version_id)
      ])
    end)

    %{run_id: run_id}
  end

  test "the host resources and behaviours are the ones config bound", _ do
    assert AshPromotion.Info.slot() == Slot
    assert AshPromotion.Info.candidate() == Candidate
    assert AshPromotion.Info.shadow_run() == Harness.Promotion.ShadowRun
    assert AshPromotion.Info.seam_row() == Harness.Promotion.SeamRow
    assert {:ok, Harness.Promotion.Proposals} = AshPromotion.Info.proposal()
    assert {:ok, Harness.Promotion.Residual} = AshPromotion.Info.residual()
    assert {:ok, Harness.Promotion.Peers} = AshPromotion.Info.beam_builder()
  end

  test "evidence-backed check, a person's accept, and promote", %{run_id: run_id} do
    digest = "diff-" <> Ecto.UUID.generate()
    slot = open_slot!("round-trip-#{System.unique_integer([:positive])}")

    # The run's done-condition read: every check met.
    assert :ok =
             Harness.Mission.Evidence.record(
               %{id: run_id, mission_id: nil},
               [%{"id" => "suite", "kind" => "test", "exit" => 0}],
               nil
             )

    candidate = propose!(slot, run_id, digest, %{"answers" => %{}})

    # Verify: prepare double-checks the load and records the check.
    verified = Ash.update!(candidate, %{}, action: :verify, authorize?: false)
    assert verified.prepared_hash == "hash-1"

    recorded = Ash.read!(CheckRecord, authorize?: false)
    assert [%{check: :passed}] = Enum.filter(recorded, &(&1.proposal_ref["id"] == run_id))

    # The slot's machinery act: one shadow per slot, check passed (I1).
    slot = Ash.update!(slot, %{candidate_id: candidate.id}, action: :build_shadow, authorize?: false)
    assert slot.shadow_candidate_id == candidate.id

    shadow = Ash.get!(ShadowRun, slot.shadow_run_id, authorize?: false)
    assert shadow.complete == false and shadow.gate == nil

    # Promote before the evidence is refused: the gate has not run (I2).
    refute_promoted(slot, candidate)

    journal = Map.put(shadow.journal || %{}, "digest", AshPromotion.ShadowRunner.journal_digest([]))

    assert %{complete: true, gate: :pass} =
             Ash.update!(
               shadow,
               %{
                 counts: %{"n" => 0, "reproduced" => 0, "agree" => 0, "diverge" => 0},
                 examples: %{"diverge" => [], "unreproducible" => []},
                 gate: :pass,
                 gate_reasons: [],
                 complete: true,
                 journal: journal
               },
               action: :complete,
               authorize?: false
             )

    # Still refused: nobody has accepted (I2's disposition half).
    refute_promoted(slot, candidate)

    # The person's act: accept the completed run bound to the digest they read
    # (`Drive.decide(:accept)` records through the vendor's `:accept` action).
    run = Ash.get!(Run, run_id, authorize?: false)
    assert {:ok, run} = Ash.update(run, %{digest: digest}, action: :accept, authorize?: false)
    assert run.accepted_digest == digest and run.accepted_at

    assert %{epoch: 1, current_candidate_id: current, retired_candidate_id: nil} =
             Ash.update!(slot, %{candidate_id: candidate.id}, action: :promote, authorize?: false)

    assert current == candidate.id
    assert %{status: :active} = Ash.get!(Candidate, candidate.id, authorize?: false)
  end

  test "the judge residual routes an unknown and is never coerced", %{run_id: run_id} do
    slot = open_slot!("residual-#{System.unique_integer([:positive])}")

    payload = %{"criterion" => %{"id" => "c1", "kind" => "judged"}, "run_id" => run_id}

    candidate =
      propose!(slot, run_id, "unused", %{"answers" => %{Jcs.encode(payload) => "__unknown__"}})

    Ash.update!(candidate, %{}, action: :verify, authorize?: false)
    slot = Ash.update!(slot, %{candidate_id: candidate.id}, action: :admit_seed_resident, authorize?: false)

    # The judge is off in the suite: the residual asks it and it declines —
    # a declined judge is `:unknown` (I9), never coerced into an answer.
    assert {:ok, result} = AshPromotion.ask(slot.key, payload, record: false)

    assert result.status == :unknown
    assert is_nil(result.value)
    assert result.residual == "Harness.Mission.Judge"
    assert result.epoch == 0
    assert result.candidate_id == candidate.id
  end

  test "the boot seed opens the slot once and is idempotent", _ do
    assert :ok = Seed.ensure()
    assert seed_slot().current_candidate_id == nil
    assert :ok = Seed.ensure()

    # One row, whatever ran before (the boot task races nothing here: the
    # identity is the key, and a lost open race re-reads).
    assert length(slots("mission.judge.admission")) == 1

    # The judge is off in the suite, so the slot stays empty: nothing seeds a
    # candidate for a judge the host does not run.
    assert seed_slot().current_candidate_id == nil
  end

  test "admit_seed_resident is refused once the slot has a resident", %{run_id: run_id} do
    slot = open_slot!("seed-only-#{System.unique_integer([:positive])}")

    candidate = propose!(slot, run_id, "d", %{"answers" => %{}})

    assert %{current_candidate_id: current} =
             Ash.update!(slot, %{candidate_id: candidate.id}, action: :admit_seed_resident, authorize?: false)

    assert current == candidate.id

    second = propose!(slot, run_id, "d", %{"answers" => %{}}, version: 2, hash: "hash-2")

    assert {:error, _already_serving} =
             AshPromotion.Error.from(
               Ash.update(slot, %{candidate_id: second.id}, action: :admit_seed_resident, authorize?: false)
             )
  end

  # -- helpers -----------------------------------------------------------------

  defp open_slot!(key) do
    Ash.create!(
      Slot,
      %{
        key: key,
        title: "Test slot",
        contract: %{"input" => %{"criterion" => "map"}, "output" => "map", "question" => nil},
        residual_route: %{"kind" => "question", "target" => "Harness.Mission.Judge"},
        journal: %{"record" => true, "sample" => 1.0, "max_rows" => 100}
      },
      action: :open,
      authorize?: false
    )
  end

  defp propose!(slot, run_id, digest, decoder_opts, opts \\ []) do
    Ash.create!(
      Candidate,
      %{
        slot_id: slot.id,
        kind: :model,
        artifact: %{
          "type" => "answer_table",
          "key" => slot.key,
          "version" => Keyword.get(opts, :version, 1),
          "content_hash" => Keyword.get(opts, :hash, "hash-1")
        },
        claim: :equivalent,
        decoder: @decoder,
        proposal: %{"resource" => "Harness.Execution.Run", "id" => run_id, "digest" => digest},
        needs: [],
        decoder_opts: decoder_opts
      },
      action: :propose,
      authorize?: false
    )
  end

  defp refute_promoted(slot, candidate) do
    refusal =
      AshPromotion.Error.from(
        Ash.update(slot, %{candidate_id: candidate.id}, action: :promote, authorize?: false)
      )

    assert {:error, refusal} = refusal
    assert is_tuple(refusal) or is_atom(refusal), "expected an invariant refusal, got #{inspect(refusal)}"
  end

  defp slots(key) do
    Slot |> Ash.Query.filter(expr(key == ^key)) |> Ash.read!(authorize?: false)
  end

  defp seed_slot, do: List.first(slots("mission.judge.admission"))
end
