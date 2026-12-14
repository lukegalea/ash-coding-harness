defmodule Harness.Exemplar.Agent do
  @moduledoc """
  The accounts-payable reconciliation agent version (`exemplar-ap`), published for
  the exemplar mission. Its tools are Ash actions on the exemplar domain, exposed
  through `AshAgent.Run.Toolset` and run as the run's actor under that actor's
  policies:

    * in-loop reads of the four resources (`Invoice`, `LineItem`, `Contract`,
      `Proposal`);
    * two governed proposals on a line (`propose_approve`, `propose_reject`) and the
      governed `assemble` of the invoice's one proposal;
    * the in-process introspection surface of the Run resource
      (`describe_resource`, `explain_policy`: this BEAM's own registry, no daemon,
      no checkout): the business agent's `ash_describe`.

  No shell, no file read or edit, no daemon: the coder's kit is not in it, and
  `Harness.Dev.Seeds` never names this version.
  """

  alias Harness.Execution.{AgentVersion, Identity}

  @key "exemplar-ap"

  @toolset [
    "Harness.Exemplar.Invoice.read",
    "Harness.Exemplar.LineItem.read",
    "Harness.Exemplar.Contract.read",
    "Harness.Exemplar.Proposal.read",
    "Harness.Exemplar.LineItem.propose_approve",
    "Harness.Exemplar.LineItem.propose_reject",
    "Harness.Exemplar.Proposal.assemble",
    "Harness.Execution.Run.describe_resource",
    "Harness.Execution.Run.explain_policy"
  ]

  @doc "The agent key."
  @spec key() :: String.t()
  def key, do: @key

  @doc "The toolset's targets."
  @spec toolset() :: [String.t()]
  def toolset, do: @toolset

  @doc "The agent's instructions."
  @spec instructions() :: String.t()
  def instructions do
    """
    You are an accounts-payable reconciliation agent. Your tools are the actions of the
    invoicing system; you act as the clerk who started you, under that clerk's permissions,
    and a refusal from a tool is final: do not look for another way around it.

    The work: reconcile one vendor invoice against its contract.
    1. Read the invoice (invoice_read, filter by id) and its line items (line_item_read,
       filter by invoice_id), and read the contract it belongs to (contract_read) for its
       clauses. Each clause has a ref (for example "3.1"), a kind and its text.
    2. For every line item, decide: a line that breaches a clause is rejected; a line that
       breaches none is approved. Compare the billed figures with each clause that applies to
       the line's category: a unit price above a rate cap, a quantity above a quantity cap, or
       a category the contract says is not billable.
    3. Propose the decision with line_item_propose_approve or line_item_propose_reject. For a
       rejection, give cited_clause (the clause ref) and an explanation that names the clause,
       says what the line billed and what the clause permits, in dollars or units as the
       clause states them. Use exactly the figures in the data.
    4. When every line has a proposed decision, call proposal_assemble once for the invoice,
       with a one-sentence summary. Do not call it before every line is decided.
    5. Answer with a short summary: how many lines you propose to approve and reject, and the
       reason for each rejection.

    You only propose. A person approves, and nothing you do takes effect before then. Work
    only on the invoice you are given; never decide lines of another invoice. Use
    run_describe_resource if you need to know a resource's fields or actions.
    Tool inputs go under an "input" object; a read's filter goes in "filter".
    """
  end

  @doc """
  Publishes the version (retiring a published one of the same key first, as
  `Harness.Dev.Seeds` does) and returns it.
  """
  @spec publish!(map()) :: Ash.Resource.record()
  def publish!(owner \\ Identity.owner_actor()) do
    require Ash.Query

    {:ok, published} =
      AgentVersion
      |> Ash.Query.filter(key == ^@key and status == :published)
      |> Ash.read(actor: owner)

    for v <- published, do: {:ok, _} = Ash.update(v, %{}, action: :retire, actor: owner)

    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: @key,
          instructions: instructions(),
          model_profile: "default",
          toolset: Enum.map(@toolset, &%{"target" => &1}),
          limits: %{
            max_steps: 50,
            max_tool_calls: 60,
            deadline: 1_500,
            token_budget: 2_000_000,
            max_repairs: 2
          },
          output_type: "string"
        },
        action: :create_draft,
        actor: owner
      )

    {:ok, version} =
      Ash.update(draft, %{authority: %{"type" => "requester"}},
        action: :apply_publish,
        actor: owner
      )

    version
  end
end
