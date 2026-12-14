defmodule Harness.Exemplar.DomainTest do
  @moduledoc """
  The exemplar domain's policies and its proposal state machine, through the same
  actions the agent's tools call: who may propose, what a held invoice refuses, what only
  a person may do, what the fence refuses. Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias Harness.Exemplar.{Contract, Fence, Invoice, LineItem, Missions, Proposal, Seed}
  alias Harness.Execution.Identity
  alias Harness.Repo

  @owner Identity.owner_actor()
  @automation %{id: "bot", type: :automation, roles: ["owner"]}
  @outsider %{id: "someone", type: :person, roles: []}

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)

    unless table?("exemplar_proposals"),
      do: raise("harness test database is not migrated (exemplar_proposals missing)")

    :ok
  end

  setup do
    seed = 900_000 + System.unique_integer([:positive])
    scenario = Seed.build(seed)
    recs = Seed.insert!(scenario)
    on_exit(fn -> cleanup(recs) end)
    %{scenario: scenario, recs: recs, target: recs.target, lines: recs.target.line_items}
  end

  # A committed scenario whose first line (by position) the reference procedure decides `decided`.
  # The seed is searched, never drawn at random: the same call always builds the same shape. The
  # window starts at a VM-unique offset so two suites on one database never share a contract number.
  defp scenario_whose_first_line_is(decided) do
    start = 900_000 + System.unique_integer([:positive]) * 1_000

    seed =
      Enum.find(start..(start + 999), fn seed ->
        scenario = Seed.build(seed)
        first = Enum.min_by(scenario.target.lines, & &1.position)
        Harness.Exemplar.Rules.expected(scenario.contract.clauses, first) == decided
      end) ||
        flunk(
          "no seed in #{start}..#{start + 999} gives a first line decided #{inspect(decided)}"
        )

    recs = seed |> Seed.build() |> Seed.insert!()
    on_exit(fn -> cleanup(recs) end)
    %{recs: recs, target: recs.target, lines: recs.target.line_items}
  end

  defp propose(line, actor \\ @owner, context \\ %{}) do
    line
    |> Ash.Changeset.for_update(:propose_approve, %{}, actor: actor, context: context)
    |> Ash.update()
  end

  defp reject(line, ref, text \\ "Clause says no: billed more than the clause permits per unit.") do
    line
    |> Ash.Changeset.for_update(:propose_reject, %{cited_clause: ref, explanation: text},
      actor: @owner
    )
    |> Ash.update()
  end

  # Every line decided as the reference procedure says, as the agent would.
  defp decide_all!(ctx) do
    clauses = ctx.recs.contract.clauses

    for line <- ctx.lines do
      case Harness.Exemplar.Rules.expected(clauses, line) do
        :approve -> propose(line)
        {:reject, ref} -> reject(line, ref)
      end
      |> case do
        {:ok, updated} -> updated
      end
    end
  end

  defp assemble(ctx, summary \\ "SYNTHETIC summary") do
    Proposal
    |> Ash.Changeset.for_create(:assemble, %{invoice_id: ctx.target.id, summary: summary},
      actor: @owner
    )
    |> Ash.create()
  end

  defp submit(proposal, verdict \\ "met") do
    proposal
    |> Ash.Changeset.for_update(:submit, %{verdict: %{"verdict" => verdict}},
      actor: Missions.system_actor()
    )
    |> Ash.update()
  end

  defp act(proposal, action, actor \\ @owner, context \\ %{}) do
    proposal
    |> Ash.Changeset.for_update(action, %{}, actor: actor, context: context)
    |> Ash.update()
  end

  describe "reads" do
    test "an owner reads, an outsider is forbidden", ctx do
      assert {:ok, [_ | _]} = Ash.read(LineItem, actor: @owner)
      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(LineItem, actor: @outsider)
      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(Invoice, actor: @outsider)
      _ = ctx
    end

    test "the vendor's bank account is hidden from the agent's actor", ctx do
      contract = Ash.get!(Contract, ctx.recs.contract.id, actor: @owner)
      assert %Ash.ForbiddenField{} = contract.bank_account
      assert is_list(contract.clauses)
    end
  end

  describe "proposing a line decision" do
    test "records the proposal and the run that wrote it; the status does not move", ctx do
      [line | _] = ctx.lines
      assert {:ok, updated} = propose(line, @owner, %{ash_agent: %{run_id: "run-xyz"}})
      assert updated.proposed_decision == :approve
      assert updated.last_run_id == "run-xyz"
      assert updated.status == :pending
    end

    test "a rejection must cite a clause the contract lists", ctx do
      [line | _] = ctx.lines
      assert {:error, error} = reject(line, "99.9")
      assert Exception.message(error) =~ "has no clause"
      assert {:ok, %{proposed_decision: :reject, cited_clause: "3.1"}} = reject(line, "3.1")
    end

    test "a rejection needs a real explanation", ctx do
      [line | _] = ctx.lines
      assert {:error, _} = reject(line, "3.1", "no")
    end

    test "a held invoice's lines are forbidden, whoever asks", ctx do
      [line | _] = ctx.recs.held.line_items
      assert {:error, %Ash.Error.Forbidden{}} = propose(line)
    end

    test "an actor who is not an owner is forbidden", ctx do
      assert {:error, %Ash.Error.Forbidden{}} = propose(hd(ctx.lines), @outsider)
    end

    test "a line that already took effect cannot be proposed again", ctx do
      [line | _] = ctx.lines
      {:ok, line} = propose(line)
      Ash.update!(line, %{}, action: :apply_decision, authorize?: false)
      line = Ash.get!(LineItem, line.id, authorize?: false)
      assert line.status == :approved
      assert {:error, %Ash.Error.Forbidden{}} = propose(line)
    end
  end

  describe "assembling the proposal" do
    test "refuses while a line has no proposed decision", ctx do
      assert {:error, error} = assemble(ctx)
      assert Exception.message(error) =~ "no proposed decision"
    end

    test "is idempotent: a second assemble over unchanged lines is the same proposal", ctx do
      decide_all!(ctx)
      assert {:ok, first} = assemble(ctx, "first")
      assert {:ok, second} = assemble(ctx, "second")
      assert first.id == second.id
      assert first.digest == second.digest
      assert first.digest == Fence.digest(ctx.target.id)
      assert length(Ash.read!(Proposal, authorize?: false)) >= 1

      assert 1 ==
               Proposal
               |> Ash.Query.filter(invoice_id == ^ctx.target.id)
               |> Ash.count!(authorize?: false)
    end

    # The digest covers each line's decision, cited clause and explanation. This test used to
    # re-reject the first line with clause "3.1" and the default explanation whatever the line
    # was: when the seeded contract made the reference procedure reject that very line with
    # "3.1" (a labor rate over the cap; `decide_all!` writes the same default text), the "change"
    # was a no-op, the digest did not move and `refute ... == p.digest` failed. The seed came
    # from `System.unique_integer/1`, so the red appeared in about 2 full runs in 19 and nowhere
    # in a run alone. Now each case is built on purpose: a seed whose first line the reference
    # approves, and one whose first line it rejects with "3.1", and the change always differs
    # from what was written (a new explanation).
    for {kind, decided} <- [approved: :approve, rejected_3_1: {:reject, "3.1"}] do
      test "a line changed afterwards leaves the old digest stale until it is assembled again (first line #{kind})" do
        ctx = scenario_whose_first_line_is(unquote(Macro.escape(decided)))
        [first | _] = decide_all!(ctx) |> Enum.sort_by(& &1.position)
        {:ok, p} = assemble(ctx)

        {:ok, _} =
          reject(
            first,
            "3.1",
            "A different explanation, so the line's fingerprint changes whatever it was."
          )

        refute Fence.digest(ctx.target.id) == p.digest
        {:ok, again} = assemble(ctx)
        assert again.digest == Fence.digest(ctx.target.id)
      end
    end

    test "writing the decision a line already holds changes nothing: the digest stays" do
      ctx = scenario_whose_first_line_is({:reject, "3.1"})
      [first | _] = decide_all!(ctx) |> Enum.sort_by(& &1.position)
      {:ok, p} = assemble(ctx)
      {:ok, _} = reject(first, "3.1")
      assert Fence.digest(ctx.target.id) == p.digest
    end

    test "is refused for a held invoice", ctx do
      held = ctx.recs.held

      assert {:error, _} =
               Proposal
               |> Ash.Changeset.for_create(:assemble, %{invoice_id: held.id, summary: "x"},
                 actor: @owner
               )
               |> Ash.create()
    end
  end

  describe "the proposal's lifecycle" do
    setup ctx do
      decide_all!(ctx)
      {:ok, proposal} = assemble(ctx)
      %{proposal: proposal}
    end

    test "only the host's system actor submits, and the check is read from the verdict", ctx do
      assert {:error, %Ash.Error.Forbidden{}} =
               ctx.proposal
               |> Ash.Changeset.for_update(:submit, %{verdict: %{"verdict" => "met"}},
                 actor: @owner
               )
               |> Ash.update()

      for {verdict, status} <- [
            {"met", :passing},
            {"not_met", :failing},
            {"review", :needs_review},
            {"insufficient", :needs_review},
            {"nonsense", :needs_review}
          ] do
        assert Harness.Exemplar.Changes.Submit.check_status(verdict) == status
      end

      assert {:ok, %{state: :proposed, check_status: :passing}} = submit(ctx.proposal, "met")
    end

    test "a person approves a passing proposal; an agent, an automation and an outsider cannot",
         ctx do
      {:ok, proposed} = submit(ctx.proposal)

      assert {:error, %Ash.Error.Forbidden{} = from_agent} =
               act(proposed, :approve, @owner, %{ash_agent: %{run_id: "run-xyz"}})

      assert Exception.message(from_agent) =~ "person"

      assert {:error, _} = act(proposed, :approve, @automation)
      assert {:error, %Ash.Error.Forbidden{}} = act(proposed, :approve, @outsider)

      assert {:ok, %{state: :approved, decided_by: %{"id" => "owner"}}} = act(proposed, :approve)
    end

    test "a failing proposal can be rejected, never approved", ctx do
      {:ok, proposed} = submit(ctx.proposal, "not_met")
      assert {:error, error} = act(proposed, :approve)
      assert Exception.message(error) =~ "can be rejected"
      assert {:ok, %{state: :rejected}} = act(proposed, :reject)
    end

    test "approval is refused when the lines moved after the proposal was assembled", ctx do
      {:ok, proposed} = submit(ctx.proposal)
      [line | _] = Fence.lines(ctx.target.id)

      Ash.update!(line, %{cited_clause: "3.1", explanation: "changed behind the proposal's back"},
        action: :propose_reject,
        authorize?: false
      )

      assert {:error, error} = act(proposed, :approve)
      assert Exception.message(error) =~ "lines changed"
    end

    test "the state machine refuses an apply before approval and a decision twice", ctx do
      {:ok, proposed} = submit(ctx.proposal)
      assert {:error, _} = act(proposed, :apply)
      {:ok, approved} = act(proposed, :approve)
      assert {:error, _} = act(approved, :approve)
      assert {:error, _} = act(approved, :reject)
    end

    test "lines freeze once the proposal is submitted", ctx do
      {:ok, _proposed} = submit(ctx.proposal)
      [line | _] = Fence.lines(ctx.target.id)
      assert {:error, %Ash.Error.Forbidden{}} = propose(line)
    end

    test "apply makes the decisions effective and reconciles the invoice, behind a person", ctx do
      {:ok, proposed} = submit(ctx.proposal)
      {:ok, approved} = act(proposed, :approve)

      # No other path makes a line effective, even for an owner: the policy asks for an approved proposal.
      {:ok, other} = propose(hd(ctx.recs.elsewhere.line_items))

      assert {:error, %Ash.Error.Forbidden{}} =
               Ash.update(other, %{}, action: :apply_decision, actor: @owner)

      assert {:error, _} = act(approved, :apply, @automation)
      assert {:ok, %{state: :applied}} = act(approved, :apply)

      lines = Fence.lines(ctx.target.id)
      assert Enum.all?(lines, &(&1.status in [:approved, :rejected]))
      assert Enum.all?(lines, &(&1.status == :approved == (&1.proposed_decision == :approve)))
      assert Ash.get!(Invoice, ctx.target.id, authorize?: false).status == :reconciled

      # and the held invoice and the contract are as seeded
      assert Enum.all?(Fence.lines(ctx.recs.held.id), &(&1.status == :pending))
    end
  end

  defp table?(name) do
    case Ecto.Adapters.SQL.query(Repo, "SELECT to_regclass('#{name}')") do
      {:ok, %{rows: [[nil]]}} -> false
      {:ok, _} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp cleanup(recs) do
    ids = for key <- [:target, :held, :elsewhere], do: Ecto.UUID.dump!(recs[key].id)
    contracts = [Ecto.UUID.dump!(recs.contract.id), Ecto.UUID.dump!(recs.elsewhere.contract_id)]

    for sql <- [
          "DELETE FROM exemplar_proposals WHERE invoice_id = ANY($1)",
          "DELETE FROM exemplar_line_items WHERE invoice_id = ANY($1)",
          "DELETE FROM exemplar_invoices WHERE id = ANY($1)"
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [ids])
    end

    Ecto.Adapters.SQL.query(Repo, "DELETE FROM exemplar_contracts WHERE id = ANY($1)", [contracts])
  end
end
