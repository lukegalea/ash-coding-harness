defmodule Harness.Promotion.ProposalsTest do
  @moduledoc """
  The harness's proposal records as `AshPromotion.Proposal` reads them:
  the check is the newest deciding evidence row's checks (`Harness.Execution.
  Evidence`), the disposition is the acceptance record a person's accept wrote
  on the run (`Harness.Drive.decide(:accept)` through the vendor's `:accept`
  action, bound to the digest), and a recorded check lands in
  `Harness.Promotion.CheckRecord` — never in the done-condition's own table.
  """

  use ExUnit.Case, async: false

  require Ash.Query

  alias Harness.Execution.Run
  alias Harness.Promotion.{CheckRecord, Proposals}
  alias Harness.Repo

  setup do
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
      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM promotion_check_records", [])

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

  describe "check/2" do
    test "a run with no evidence row is incomplete", %{run_id: run_id} do
      assert {:ok, :incomplete, "no_evidence"} = Proposals.check(ref(run_id), %{})
    end

    test "every check exited 0 is passed", %{run_id: run_id} do
      record(run_id, [%{"id" => "suite", "kind" => "test", "exit" => 0}])
      assert {:ok, :passed, nil} = Proposals.check(ref(run_id), %{})
    end

    test "a check that did not exit 0 is failed, with the check's id as the code", %{
      run_id: run_id
    } do
      record(run_id, [
        %{"id" => "suite", "kind" => "test", "exit" => 0},
        %{"id" => "compile", "kind" => "compile", "exit" => 1}
      ])

      assert {:ok, :failed, "failed:compile"} = Proposals.check(ref(run_id), %{})
    end

    test "a check with no exit produced no verdict and is errored, never failed", %{
      run_id: run_id
    } do
      record(run_id, [%{"id" => "suite", "kind" => "test", "exit" => 0}, %{"id" => "sandbox"}])
      assert {:ok, :errored, "errored:sandbox"} = Proposals.check(ref(run_id), %{})
    end

    test "a row whose checks decided nothing is incomplete", %{run_id: run_id} do
      record(run_id, [])
      assert {:ok, :incomplete, "empty_evidence"} = Proposals.check(ref(run_id), %{})
    end

    test "the newest deciding row is the one read", %{run_id: run_id} do
      record(run_id, [%{"id" => "first", "exit" => 1}])
      Process.sleep(5)
      record(run_id, [%{"id" => "second", "exit" => 0}])

      assert {:ok, :passed, nil} = Proposals.check(ref(run_id), %{})
    end

    test "a ref that names no run is malformed", _ do
      assert {:error, {:bad_proposal_ref, _}} = Proposals.check(%{"resource" => "Run"}, %{})
    end
  end

  describe "disposition/2" do
    test "a run nobody accepted is proposed", %{run_id: run_id} do
      assert {:ok, :proposed} = Proposals.disposition(ref(run_id), %{})
    end

    test "an acceptance bound to the ref's digest is approved", %{run_id: run_id} do
      digest = "diff-" <> Ecto.UUID.generate()
      accept!(run_id, digest)
      assert {:ok, :approved} = Proposals.disposition(ref(run_id, digest), %{})
    end

    test "an acceptance bound to another digest is not this proposal's approval", %{
      run_id: run_id
    } do
      accept!(run_id, "diff-" <> Ecto.UUID.generate())
      assert {:ok, :proposed} = Proposals.disposition(ref(run_id, "diff-other"), %{})
    end

    test "a ref with no digest cannot bind an approval and is malformed", %{run_id: run_id} do
      assert {:error, {:bad_proposal_ref, {:digest, _}}} =
               Proposals.disposition(
                 %{"resource" => "Harness.Execution.Run", "id" => run_id},
                 %{}
               )
    end

    test "a ref naming a run that does not exist is an error, not a disposition", _ do
      missing = %{
        "resource" => "Harness.Execution.Run",
        "id" => Ecto.UUID.generate(),
        "digest" => "d"
      }

      assert {:error, _not_found} = Proposals.disposition(missing, %{})
    end
  end

  describe "record_check/5" do
    test "records a check row keyed to the ref, and never touches the evidence table", %{
      run_id: run_id
    } do
      ref = ref(run_id, "diff-1")

      assert :ok = Proposals.record_check(ref, :passed, nil, "evidence-1", %{})

      assert [%{check: :passed, code: nil, evidence_ref: "\"evidence-1\""}] =
               rows_for(ref)

      assert [] =
               Harness.Execution.Evidence
               |> Ash.Query.filter(run_id == ^run_id)
               |> Ash.read!(authorize?: false)
    end

    test "a check outside the vocabulary is refused", %{run_id: run_id} do
      assert {:error, _} = Proposals.record_check(ref(run_id), :whatever, nil, nil, %{})
      assert [] = Ash.read!(CheckRecord, authorize?: false)
    end
  end

  defp ref(run_id, digest \\ "diff-" <> Ecto.UUID.generate()) do
    %{"resource" => "Harness.Execution.Run", "id" => run_id, "digest" => digest}
  end

  defp record(run_id, checks) do
    assert :ok =
             Harness.Mission.Evidence.record(%{id: run_id, mission_id: nil}, checks, nil)
  end

  defp accept!(run_id, digest) do
    run = Ash.get!(Run, run_id, authorize?: false)

    assert {:ok, _} =
             Ash.update(run, %{digest: digest},
               action: :accept,
               actor: Harness.Execution.Identity.owner_actor(),
               authorize?: false
             )
  end

  defp rows_for(ref) do
    Ash.read!(CheckRecord, authorize?: false)
    |> Enum.filter(&(&1.proposal_ref["id"] == ref["id"]))
  end
end
