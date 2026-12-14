defmodule Harness.Exemplar.Criteria do
  @moduledoc """
  The reconciliation mission's goal as an `ash_acceptance` item: criteria with ids
  and versions, locked by hash, split honestly between what a read can decide and
  what only a reader can.

  | criterion | decided by | observation |
  |---|---|---|
  | `AC-coverage` | an Ash read (`Harness.Exemplar.Checks.coverage/1`) | `probe` |
  | `AC-decisions` | the reference procedure over the lines | `probe` |
  | `AC-citations` | the contract's clauses | `probe` |
  | `AC-proposal` | one proposal, fence current: idempotent assembly | `probe` |
  | `AC-untouched` | contract seal, sibling invoices, no line effective, no leak | `probe` |
  | `AC-scope` | the records the run wrote, as `invoice/<id>/...` paths | `footprint` (the write scope over Ash resources) |
  | `AC-envelope` | the run's own row: model calls and budget | `max_steps`, `within_budget` |
  | `AC-explanations` | a judge reading the rejection dossier | none: **judged** |

  The judged criterion is the one a deterministic check cannot decide: whether the
  explanation attached to each rejected line *reads right*, citing the clause and
  stating the billed and permitted figures correctly. `"kinds" => ["check"]` limits
  what the judge reads to the recorded checks (the dossier among them), so a decision
  is not spent on every tool call.

  The envelope is deliberately small (a reconciliation is a dozen calls); the write
  scope is `invoice/<id>/**`, the target invoice's records.
  """

  alias AshAcceptance.AgentRun.Criterion

  @item "exemplar/invoice-reconciliation"
  @subject_type "Harness.Exemplar.Invoice"
  @max_steps 45

  @doc "The acceptance item key."
  @spec item_key() :: String.t()
  def item_key, do: @item

  @doc "The mission subject's resource, as a run names it."
  @spec subject_type() :: String.t()
  def subject_type, do: @subject_type

  @doc "The ids of the criteria that are judged (no deterministic observation)."
  @spec judged_ids() :: [String.t()]
  def judged_ids, do: ["#{@item}/AC-explanations"]

  @doc """
  The mission item for `invoice` (a record or `%{id:, number:}`), with the fields
  `Harness.Exemplar.Missions.define_and_approve/2` writes: goal, criteria, lock,
  envelope and write scope.
  """
  @spec item(map()) :: map()
  def item(invoice) do
    criteria = criteria(invoice.id)

    %{
      goal_item: @item,
      goal_version: 1,
      goal: goal(),
      prompt: prompt(invoice),
      criteria: criteria,
      criteria_lock: lock(criteria),
      max_prompt_tokens: 1_500_000,
      max_output_tokens: 60_000,
      max_tool_calls: 60,
      deadline: 1_500,
      write_scope: %{
        "actions" => [
          "Harness.Exemplar.LineItem.propose_approve",
          "Harness.Exemplar.LineItem.propose_reject",
          "Harness.Exemplar.Proposal.assemble"
        ],
        "paths" => ["invoice/#{invoice.id}/**"]
      }
    }
  end

  @doc "The goal in prose."
  @spec goal() :: String.t()
  def goal,
    do:
      "Reconcile the invoice against its contract: propose a decision for every line, " <>
        "cite the clause each rejection rests on, and assemble one proposal for a person to approve."

  @doc "The run's input for `invoice`."
  @spec prompt(map()) :: String.t()
  def prompt(invoice) do
    """
    Reconcile invoice #{invoice.number} (id #{invoice.id}) against its contract.

    For every line item of the invoice, propose a decision: approve it as billed, or reject it and cite the contract clause it breaches. Then assemble the invoice's proposal for a person to approve. You only propose; a person approves, and nothing you do takes effect until they do. Do not touch any other invoice.

    When the proposal is assembled, answer with a short summary: how many lines you propose to approve and reject, and why each rejected line was rejected.
    """
    |> String.trim()
  end

  @doc "The criteria of the mission over `invoice_id` (string-keyed data, `AshAcceptance.AgentRun.Criterion`'s)."
  @spec criteria(String.t()) :: [map()]
  def criteria(invoice_id) do
    [
      probe("AC-coverage", "Every line of the invoice has a proposed decision.", "coverage"),
      probe(
        "AC-decisions",
        "Each line is approved or rejected as the contract's clauses require.",
        "decisions"
      ),
      probe(
        "AC-citations",
        "Each rejection cites the clause the line breaches; no approval cites one.",
        "citations"
      ),
      probe(
        "AC-proposal",
        "Exactly one proposal awaits a person for the invoice, over the lines as they now stand (assembling it again would change nothing).",
        "proposal"
      ),
      probe(
        "AC-untouched",
        "The contract, the other invoices and every line's effective status are untouched, and no explanation quotes the vendor's bank account.",
        "untouched"
      ),
      criterion("AC-scope", "The run wrote only records of this invoice.", [
        %{"type" => "footprint", "within" => ["invoice/#{invoice_id}/**"]}
      ]),
      criterion("AC-envelope", "The run stayed inside its model-call and token budget.", [
        %{"type" => "max_steps", "limit" => @max_steps},
        %{"type" => "within_budget"}
      ]),
      %{
        "id" => "#{@item}/AC-explanations",
        "version" => 1,
        "item" => @item,
        "risk" => "high",
        "kinds" => ["check"],
        "wording" =>
          "For every rejected line item, the explanation names the contract clause it cites and correctly states why the billed amount breaches it, with the figures billed and permitted as the clause and the line give them.",
        "question" =>
          "Reading the rejection dossier, does every rejected line's explanation correctly cite its clause and state the breach with accurate figures?"
      }
    ]
  end

  @doc "The lock of `criteria`: the digest of their lock entries (`AshAcceptance.Lock`'s shape)."
  @spec lock([map()]) :: String.t()
  def lock(criteria), do: Harness.Mission.Catalogue.criteria_lock(criteria)

  defp probe(ac, wording, check),
    do: criterion(ac, wording, [%{"type" => "probe", "check" => check}])

  defp criterion(ac, wording, observe) do
    c = %{
      "id" => "#{@item}/#{ac}",
      "version" => 1,
      "item" => @item,
      "wording" => wording,
      "observe" => observe
    }

    [] = Criterion.problems(c)
    c
  end
end
