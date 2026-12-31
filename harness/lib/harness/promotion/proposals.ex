defmodule Harness.Promotion.Proposals do
  @moduledoc """
  The harness's proposal records, read through `AshPromotion.Proposal` (the
  package never reads a table itself; `config :ash_promotion, proposal:` binds
  this module).

  A proposal ref names the run a candidate was proposed from:
  `%{"resource" => "Harness.Execution.Run", "id" => run_id, "digest" => digest}`.

    * `check/2` reads the newest deciding evidence row of that run
      (`Harness.Mission.Evidence.latest/1`, a `Harness.Execution.Evidence` row):
      `:passed` when every check of the row exited 0, `:failed` when one did not,
      `:errored` when a check carries no exit (a check that produced no verdict is
      never a pass), and `:incomplete` when there is no row (or none of its checks
      decided anything).
    * `disposition/2` reads the acceptance record on the run
      (`Harness.Drive.decide(:accept)` writes it through the vendor's `:accept`
      action): `:approved` only when a person accepted that run bound to the ref's
      digest — `accepted_digest == ref["digest"]` with `accepted_at` set. Anything
      else is `:proposed`; a ref without a digest is malformed and errors, because
      an approval this seam cannot bind is not a disposition.
    * `record_check/5` writes a `Harness.Promotion.CheckRecord` row. The
      done-condition's own evidence table is not the sink: those rows are what
      the done-condition gathered, and a proposal's check is a different fact.
  """

  @behaviour AshPromotion.Proposal

  alias Harness.Execution.Run
  alias Harness.Promotion.CheckRecord

  @impl true
  def check(ref, _ctx) do
    with {:ok, run_id} <- run_id(ref) do
      case Harness.Mission.Evidence.latest(run_id) do
        nil ->
          {:ok, :incomplete, "no_evidence"}

        row ->
          checks = row.checks || []

          cond do
            errored = Enum.find(checks, &errored?/1) ->
              {:ok, :errored, code(errored, "errored")}

            failed = Enum.find(checks, &failed?/1) ->
              {:ok, :failed, code(failed, "failed")}

            checks == [] ->
              {:ok, :incomplete, "empty_evidence"}

            true ->
              {:ok, :passed, nil}
          end
      end
    end
  end

  @impl true
  def disposition(ref, _ctx) do
    with {:ok, run_id} <- run_id(ref),
         {:ok, digest} <- digest(ref) do
      case Ash.get(Run, run_id, authorize?: false) do
        {:ok, run} ->
          if accepted?(run, digest) do
            {:ok, :approved}
          else
            {:ok, :proposed}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @impl true
  def record_check(ref, check, code, evidence_ref, _ctx) do
    attrs = %{
      proposal_ref: ref,
      check: check,
      code: code,
      evidence_ref: evidence_ref && inspect(evidence_ref)
    }

    case Ash.create(CheckRecord, attrs, action: :record, authorize?: false) do
      {:ok, _row} -> :ok
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  # A check with no exit produced no verdict (an evidence check is a command
  # result: `"exit"` 0 is met, anything else is not) — errored is never failed.
  defp errored?(check), do: not is_integer(check["exit"])
  defp failed?(check), do: is_integer(check["exit"]) and check["exit"] != 0

  defp code(check, prefix) do
    case check["id"] do
      nil -> prefix
      id -> "#{prefix}:#{id}"
    end
  end

  defp run_id(%{"id" => id}) when is_binary(id), do: {:ok, id}
  defp run_id(ref), do: {:error, {:bad_proposal_ref, ref}}

  defp digest(%{"digest" => digest}) when is_binary(digest), do: {:ok, digest}
  defp digest(ref), do: {:error, {:bad_proposal_ref, {:digest, ref}}}

  # The acceptance record (`accepted_digest`/`accepted_by`/`accepted_at`) is
  # written together or not at all: a run with an `accepted_at` is accepted.
  defp accepted?(run, digest),
    do: not is_nil(run.accepted_at) and run.accepted_digest == digest
end
