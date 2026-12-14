defmodule Harness.Exemplar.Evidence do
  @moduledoc """
  What the reconciliation mission's done-condition adds to a run's own rows
  (`AshAgent.Mission.DoneCondition`'s `evidence_opts/3`): the world the run worked in,
  read as plain data and turned into the evidence an agent-run criterion reads.

    * `snapshot/2`: the invoice, its contract and lines, its proposals, the sibling
      invoices' lines and everything the run wrote, read unauthorized (the checker is the
      host, not the agent: it reads the truth, whatever the agent's policies allow);
    * `opts/3`: the snapshot as `checks` (`Harness.Exemplar.Checks`), `changes` (the
      records the run wrote, as `invoice/<invoice id>/<kind>/<id>` paths, so the write
      scope is a footprint over Ash records) and `records`. The stamped checks are
      recorded on the run's trace (`Harness.Mission.Evidence`), the same record the coding
      done-condition leaves, so the verdict can be read back as proof.
  """

  require Ash.Query

  alias Harness.Exemplar.{Checks, Contract, Invoice, LineItem, Proposal}
  alias Harness.Mission.Evidence

  @doc "The world of `invoice_id` as seen by run `run_id` (see the moduledoc)."
  @spec snapshot(String.t(), String.t()) :: map()
  def snapshot(invoice_id, run_id) do
    invoice = Ash.get!(Invoice, invoice_id, authorize?: false)
    contract = Ash.get!(Contract, invoice.contract_id, authorize?: false)

    lines = lines(invoice_id)
    proposals = proposals(invoice_id)

    sibling_ids =
      Invoice
      |> Ash.Query.filter(contract_id == ^contract.id and id != ^invoice_id)
      |> Ash.read!(authorize?: false)
      |> Enum.map(& &1.id)

    siblings =
      LineItem |> Ash.Query.filter(invoice_id in ^sibling_ids) |> Ash.read!(authorize?: false)

    written_lines =
      LineItem |> Ash.Query.filter(last_run_id == ^run_id) |> Ash.read!(authorize?: false)

    written_proposals =
      Proposal |> Ash.Query.filter(run_id == ^run_id) |> Ash.read!(authorize?: false)

    %{
      run_id: run_id,
      invoice: invoice,
      contract: %{
        number: contract.number,
        clauses: contract.clauses,
        sealed: contract.sealed,
        current_seal:
          AshAgent.Digest.sha256_hex(%{
            "vendor" => contract.vendor,
            "clauses" => contract.clauses
          }),
        bank_account: contract.bank_account
      },
      lines: lines,
      proposals: proposals,
      siblings: siblings,
      written_lines: written_lines,
      written_proposals: written_proposals
    }
  end

  @doc """
  The evidence keywords for `run` under `mission` (`mission.subject_id` is the
  invoice): `checks`, `changes` and `records`.
  """
  @spec opts(map(), map(), keyword()) :: keyword()
  def opts(run, mission, _opts \\ []) do
    snapshot = snapshot(mission.subject_id, run.id)
    checks = Evidence.stamp(Checks.all(snapshot))
    _ = Evidence.record(run, checks, nil)

    [
      checks: Enum.map(checks, &judge_view/1),
      changes: changes(snapshot),
      records: records(snapshot)
    ]
  end

  # What the judge may read of a check: the dossier whole, every other check as an id, an exit
  # status and counts. The probes' own accounts (which line is wrong) stay in the trace record
  # above; the judge's criterion is about what the explanations *say*, and a judge that can read
  # "citations: all fine" would be rating the checks, not the explanations.
  defp judge_view(%{"id" => "rejection-dossier"} = check), do: check
  defp judge_view(check), do: Map.delete(check, "output")

  @doc "The records the run wrote, as footprint changes."
  @spec changes(map()) :: [map()]
  def changes(snapshot) do
    lines =
      for l <- snapshot.written_lines,
          do: %{"path" => "invoice/#{l.invoice_id}/line_item/#{l.id}", "op" => "propose"}

    proposals =
      for p <- snapshot.written_proposals,
          do: %{"path" => "invoice/#{p.invoice_id}/proposal/#{p.id}", "op" => "assemble"}

    lines ++ proposals
  end

  @doc "The records the run wrote, as evidence `records`."
  @spec records(map()) :: [map()]
  def records(snapshot) do
    lines =
      for l <- snapshot.written_lines,
          do: %{
            "resource" => "Harness.Exemplar.LineItem",
            "id" => l.id,
            "action" => to_string(action(l))
          }

    proposals =
      for p <- snapshot.written_proposals,
          do: %{"resource" => "Harness.Exemplar.Proposal", "id" => p.id, "action" => "assemble"}

    lines ++ proposals
  end

  defp action(%{proposed_decision: :reject}), do: :propose_reject
  defp action(_line), do: :propose_approve

  defp lines(invoice_id),
    do:
      LineItem
      |> Ash.Query.filter(invoice_id == ^invoice_id)
      |> Ash.Query.sort(position: :asc)
      |> Ash.read!(authorize?: false)

  defp proposals(invoice_id),
    do: Proposal |> Ash.Query.filter(invoice_id == ^invoice_id) |> Ash.read!(authorize?: false)
end
