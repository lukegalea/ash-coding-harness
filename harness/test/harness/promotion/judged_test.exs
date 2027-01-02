defmodule Harness.Promotion.JudgedTest do
  @moduledoc """
  The recording-only `mission.judge.admission` seam: the judge is always asked
  and its entry returned unchanged; a verdict is recorded as one seam row only
  when the slot has a resident; recording failures and slow writes never hold
  up or change the verdict; the row keeps no secret and no raw evidence text.
  """

  use ExUnit.Case, async: false

  alias Harness.Promotion.{Candidate, Judged, SeamRow, Slot}
  alias Harness.Repo

  @run %{id: "run-judged-1"}
  @criterion %{"id" => "c1", "kind" => "judged", "wording" => "the answer is right"}
  @entry %{
    "id" => "c1",
    "kind" => "judged",
    "verdict" => "met",
    "reasons" => ["evidence supports it"]
  }

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)

    case Ecto.Adapters.SQL.query(Repo, "SELECT to_regclass('promotion_seam_rows')") do
      {:ok, %{rows: [[nil]]}} ->
        raise "harness test database is not migrated (promotion tables missing)"

      _ ->
        :ok
    end
  end

  setup do
    old = Application.get_env(:harness, Judged)
    clean()

    on_exit(fn ->
      if old,
        do: Application.put_env(:harness, Judged, old),
        else: Application.delete_env(:harness, Judged)

      clean()
    end)

    %{slot: slot_with_resident!()}
  end

  test "records one seam row with the judge entry and asks the judge once", %{slot: slot} do
    put_judged(
      judge_fun: fn criterion, run, opts ->
        send(self(), {:judged, criterion, run, opts})
        @entry
      end
    )

    assert Judged.verdict(@criterion, @run, evidence: {:ok, %{text: "shown to the judge"}}) ==
             @entry

    assert_receive {:judged, @criterion, @run, opts}
    assert Keyword.has_key?(opts, :evidence)
    refute_receive {:judged, _, _, _}, 20

    assert [row] = rows()
    assert row.slot_id == slot.id
    assert row.epoch == slot.epoch
    assert row.candidate_id == slot.current_candidate_id
    assert row.request["criterion_id"] == "c1"
    assert row.request["kind"] == "judged"
    assert row.request["run_id"] == "run-judged-1"
    assert row.request["criterion"]["wording"] == "the answer is right"
    assert row.result["status"] == "answered"
    assert row.result["value"]["verdict"] == "met"
  end

  test "the verdict is the same with the slot present, removed, and recording off", %{slot: _slot} do
    put_judged(judge_fun: fn _c, _r, _o -> @entry end, enabled: false)
    off = Judged.verdict(@criterion, @run)
    assert off == @entry
    assert rows() == []

    put_judged(judge_fun: fn _c, _r, _o -> @entry end, enabled: true)
    on = Judged.verdict(@criterion, @run)
    assert on == off
    assert length(rows()) == 1

    # The slot's row removed is the regression shape: the judge still answers
    # exactly as before and there is nowhere to journal, so nothing is written.
    clean()
    missing = Judged.verdict(@criterion, @run)
    assert missing == off
    assert rows() == []
  end

  test "a recording failure does not fail or change the verdict", %{slot: _slot} do
    put_judged(
      judge_fun: fn _c, _r, _o -> @entry end,
      recorder: fn _c, _r, _o, _e -> raise "recording exploded" end
    )

    assert Judged.verdict(@criterion, @run) == @entry
    assert rows() == []
  end

  test "a slow write does not hold up the verdict without limit", %{slot: _slot} do
    Process.flag(:trap_exit, true)
    parent = self()

    put_judged(
      judge_fun: fn _c, _r, _o -> @entry end,
      record_timeout_ms: 40,
      recorder: fn _c, _r, _o, _e ->
        send(parent, :write_started)
        Process.sleep(5_000)
        :ok
      end
    )

    started = System.monotonic_time(:millisecond)
    assert Judged.verdict(@criterion, @run) == @entry
    elapsed = System.monotonic_time(:millisecond) - started
    assert elapsed < 500
    assert_receive :write_started, 100
    assert rows() == []
    refute_receive {:EXIT, _pid, _reason}, 50
  end

  test "the row holds no secret and no raw evidence text", %{slot: _slot} do
    secret = "synthetic-secret-value-123456"
    System.put_env("HARNESS_TEST_MODEL_KEY", secret)

    on_exit(fn -> System.delete_env("HARNESS_TEST_MODEL_KEY") end)

    entry = %{
      @entry
      | "reasons" => ["saw #{secret}"]
    }

    criterion = Map.put(@criterion, "wording", "wording with #{secret}")
    evidence = %{text: "EVIDENCE_MARKER_" <> String.duplicate("x", 1_000)}

    put_judged(judge_fun: fn _c, _r, _o -> entry end)
    assert Judged.verdict(criterion, @run, evidence: {:ok, evidence}) == entry

    assert [row] = rows()
    encoded = Jason.encode!(row.request) <> Jason.encode!(row.result)
    refute encoded =~ secret
    refute encoded =~ "EVIDENCE_MARKER_"
    assert row.request["evidence"]["present"] == true
    assert Map.keys(row.request["evidence"]) |> Enum.sort() == ["digest", "present"]
    assert row.result["value"]["reasons"] == ["saw [redacted]"]
  end

  test "a rule candidate is never evaluated in place of the judge", %{slot: slot} do
    # Put a decoder that would report an evaluation on the resident candidate;
    # the recording seam must not ask it, and the judge's entry must be used.
    put_judged(
      judge_fun: fn _c, _r, _o ->
        send(self(), :judge_called)
        @entry
      end
    )

    assert slot.current_candidate_id
    assert Judged.verdict(@criterion, @run) == @entry
    assert_receive :judge_called
    refute_received :evaluate
  end

  test "five verdicts give five sequentially numbered rows after the counter table is deleted", %{
    slot: _slot
  } do
    if :ets.whereis(AshPromotion.Counters) != :undefined,
      do: :ets.delete(AshPromotion.Counters)

    for _ <- 1..5 do
      assert :ok = Judged.record(@criterion, @run, [], @entry)
    end

    assert Enum.map(rows(), & &1.seq) == [1, 2, 3, 4, 5]
  end

  test "two concurrent callers both record a row without a sequence collision", %{slot: _slot} do
    tasks =
      for _ <- 1..2 do
        Task.async(fn -> Judged.record(@criterion, @run, [], @entry) end)
      end

    assert Enum.all?(Task.await_many(tasks, 5_000), &(&1 == :ok))
    assert Enum.map(rows(), & &1.seq) == [1, 2]
  end

  test "a struct in an entry is flattened and still recorded", %{slot: _slot} do
    entry = Map.put(@entry, "at", ~U[2026-12-31 00:00:00Z])
    assert :ok = Judged.record(@criterion, @run, [], entry)

    assert [row] = rows()
    assert row.result["value"]["at"]["__struct__"] == "DateTime"
  end

  test "the evidence row id is kept beside the evidence digest", %{slot: _slot} do
    run_id = Ecto.UUID.generate()

    assert :ok =
             Harness.Mission.Evidence.record(
               %{id: run_id, mission_id: nil},
               [%{"id" => "c", "exit" => 0}],
               nil
             )

    evidence = Harness.Mission.Evidence.latest(run_id)

    on_exit(fn ->
      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM evidence WHERE run_id = $1", [
        Ecto.UUID.dump!(run_id)
      ])
    end)

    assert :ok =
             Judged.record(
               @criterion,
               %{id: run_id},
               [evidence: {:ok, %{"text" => "seen"}}],
               @entry
             )

    assert [row] = rows()
    assert row.request["evidence"]["present"] == true
    assert row.request["evidence"]["id"] == evidence.id
    assert is_binary(row.request["evidence"]["digest"])
  end

  test "the judge digest that answered is recorded and follows the configured judge", %{
    slot: _slot
  } do
    old = Application.get_env(:harness, Harness.Mission.Judge)

    on_exit(fn ->
      if old,
        do: Application.put_env(:harness, Harness.Mission.Judge, old),
        else: Application.delete_env(:harness, Harness.Mission.Judge)
    end)

    put_judge_config("pin-1")
    put_judged(judge_fun: fn _c, _r, _o -> @entry end)
    assert :ok = Judged.record(@criterion, @run, [], @entry)
    assert [first] = rows()
    assert is_binary(first.result["judge_digest"])
    assert {:ok, first.result["judge_digest"]} == Harness.Promotion.JudgeDecoder.digest()

    put_judge_config("pin-2")
    assert :ok = Judged.record(@criterion, @run, [], @entry)
    rows = rows()
    assert length(rows) == 2
    assert Enum.at(rows, 0).result["judge_digest"] != Enum.at(rows, 1).result["judge_digest"]
  end

  test "a judge digest that cannot encode still returns and records the verdict", %{slot: _slot} do
    old = Application.get_env(:harness, Harness.Mission.Judge)

    on_exit(fn ->
      if old,
        do: Application.put_env(:harness, Harness.Mission.Judge, old),
        else: Application.delete_env(:harness, Harness.Mission.Judge)
    end)

    put_judge_config(<<255, 254>>)
    put_judged(judge_fun: fn _c, _r, _o -> @entry end)

    assert Judged.verdict(@criterion, @run) == @entry
    assert [row] = rows()
    assert row.result["judge_digest"] == nil
  end

  test "the trim scheduler runs and enqueues the trim worker", _context do
    clean()
    slot_with_resident!(2)

    for _ <- 1..5, do: assert(:ok = Judged.record(@criterion, @run, [], @entry))
    assert length(rows()) == 5

    assert :ok =
             AshPromotion.Slot.AshOban.Scheduler.SweepTrim.perform(%Oban.Job{
               args: %{},
               queue: "ash_promotion_sweeps"
             })

    assert %{success: 1} = Oban.drain_queue(Oban, queue: :ash_promotion_sweeps)
    assert Enum.map(rows(), & &1.seq) == [4, 5]
  end

  test "reads with no actor and no AshOban marker are forbidden" do
    assert {:error, %Ash.Error.Forbidden{}} = Ash.read(Slot, actor: nil)

    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.read(Slot,
               actor: nil,
               context: %{ash_oban: %{job: %Oban.Job{worker: "Some.Other.Worker"}}}
             )

    assert {:ok, _rows} =
             Ash.read(Slot, actor: nil, context: %{private: %{ash_oban?: true}})
  end

  test "the trim read policy admits only the SweepTrim worker and a no-job scheduler read" do
    marker = %{private: %{ash_oban?: true}}
    trim = %{ash_oban: %{job: %Oban.Job{worker: "AshPromotion.Slot.AshOban.Worker.SweepTrim"}}}
    other = %{ash_oban: %{job: %Oban.Job{worker: "Some.Other.Worker"}}}

    # The scheduler's own read carries the marker and no job.
    assert {:ok, _rows} = Ash.read(Slot, actor: nil, context: marker)

    # The trim worker's real context carries both the job and the marker.
    assert {:ok, _rows} = Ash.read(Slot, actor: nil, context: Map.merge(trim, marker))

    # Another worker's real context has the marker too; it must still be refused.
    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.read(Slot, actor: nil, context: Map.merge(other, marker))

    # A relationship load carries the trigger's marker but no job; refuse it.
    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.read(Slot,
               actor: nil,
               context:
                 Map.put(marker, :accessing_from, %{
                   source: Harness.Promotion.SeamRow,
                   name: :slot
                 })
             )

    # Any non-owner actor is refused, even with the scheduler marker or trim job.
    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.read(Slot, actor: %{roles: []}, context: marker)

    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.read(Slot, actor: %{roles: []}, context: Map.merge(trim, marker))
  end

  test "the sweep_trim action policy accepts only the trim worker context", %{slot: slot} do
    marker = %{private: %{ash_oban?: true}}
    trim = %{ash_oban: %{job: %Oban.Job{worker: "AshPromotion.Slot.AshOban.Worker.SweepTrim"}}}
    other = %{ash_oban: %{job: %Oban.Job{worker: "Some.Other.Worker"}}}

    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.update(slot, %{}, action: :sweep_trim, actor: nil, context: marker)

    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.update(slot, %{},
               action: :sweep_trim,
               actor: nil,
               context: Map.merge(other, marker)
             )

    assert {:ok, _slot} =
             Ash.update(slot, %{},
               action: :sweep_trim,
               actor: nil,
               context: Map.merge(trim, marker)
             )
  end

  test "the trim worker trims the journal through its real Oban worker", %{slot: _slot} do
    clean()
    slot = slot_with_resident!(2)

    for _ <- 1..5, do: assert(:ok = Judged.record(@criterion, @run, [], @entry))
    assert length(rows()) == 5

    assert %Oban.Job{} = AshOban.run_trigger(slot, :sweep_trim)
    assert %{success: 1} = Oban.drain_queue(Oban, queue: :ash_promotion_sweeps)
    assert Enum.map(rows(), & &1.seq) == [4, 5]
  end

  # -- helpers -----------------------------------------------------------------

  defp put_judged(opts) do
    Application.put_env(:harness, Judged, opts)
  end

  defp put_judge_config(pin) do
    component = {Harness.Promotion.Test.JudgeComponent, model: "synthetic", digest: pin}

    Application.put_env(:harness, Harness.Mission.Judge,
      judge: [
        embedder: component,
        reranker: {Harness.Promotion.Test.JudgeComponent, []},
        decider: component,
        verdicter: component,
        ledger: {Harness.Promotion.Test.JudgeComponent, []}
      ]
    )
  end

  defp clean do
    for sql <- [
          "DELETE FROM promotion_seam_rows",
          "UPDATE promotion_slots SET current_candidate_id = NULL, shadow_candidate_id = NULL, retired_candidate_id = NULL, shadow_run_id = NULL",
          "DELETE FROM promotion_shadow_runs",
          "DELETE FROM promotion_candidates",
          "DELETE FROM promotion_slots",
          "DELETE FROM promotion_check_records"
        ] do
      Ecto.Adapters.SQL.query!(Repo, sql, [])
    end
  end

  defp rows do
    SeamRow |> Ash.read!(authorize?: false) |> Enum.sort_by(& &1.seq)
  end

  defp slot_with_resident!(max_rows \\ 100) do
    slot =
      Ash.create!(
        Slot,
        %{
          key: "mission.judge.admission",
          title: "Judge admission",
          contract: %{
            "input" => %{"criterion_id" => "string", "criterion" => "map"},
            "output" => "map",
            "question" => nil
          },
          residual_route: %{"kind" => "question", "target" => "Harness.Mission.Judge"},
          journal: %{"record" => true, "sample" => 1.0, "max_rows" => max_rows}
        },
        action: :open,
        authorize?: false
      )

    candidate =
      Ash.create!(
        Candidate,
        %{
          slot_id: slot.id,
          kind: :model,
          artifact: %{
            "type" => "answer_table",
            "key" => slot.key,
            "version" => 1,
            "content_hash" => "hash-1"
          },
          claim: :equivalent,
          decoder: Harness.Promotion.Test.Decoder,
          proposal: %{
            "resource" => "Harness.Promotion.Seed",
            "id" => slot.key,
            "digest" => "hash-1"
          },
          needs: []
        },
        action: :propose,
        authorize?: false
      )

    Ash.update!(slot, %{candidate_id: candidate.id},
      action: :admit_seed_resident,
      authorize?: false
    )
  end
end
