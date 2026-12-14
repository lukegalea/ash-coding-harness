defmodule Harness.Exemplar.ChecksTest do
  @moduledoc """
  The reconciliation mission's deterministic criteria over hand-built worlds: no
  database, no model. The ideal world is what a careful clerk leaves behind (every
  line decided as the reference procedure says, one fresh proposal); each test then
  breaks exactly one thing and expects exactly the criterion that names it to fail.
  """
  use ExUnit.Case, async: true

  alias AshAcceptance.AgentRun
  alias AshAcceptance.AgentRun.Criterion
  alias Harness.Exemplar.{Checks, Criteria, Evidence, Fence, Rules, Seed}

  @invoice_id "11111111-1111-1111-1111-111111111111"
  @item Criteria.item_key()

  # The ideal world of `seed`: a map shaped as `Harness.Exemplar.Evidence.snapshot/2`.
  defp world(seed \\ 7) do
    scenario = Seed.build(seed)
    clauses = scenario.contract.clauses

    lines =
      for l <- scenario.target.lines do
        id = "00000000-0000-0000-0000-" <> String.pad_leading("#{l.position}", 12, "0")

        base = %{
          id: id,
          invoice_id: @invoice_id,
          position: l.position,
          category: l.category,
          description: l.description,
          quantity: l.quantity,
          unit_price_cents: l.unit_price_cents,
          status: :pending,
          last_run_id: "run-1"
        }

        case Rules.expected(clauses, l) do
          :approve ->
            Map.merge(base, %{proposed_decision: :approve, cited_clause: nil, explanation: nil})

          {:reject, ref} ->
            Map.merge(base, %{
              proposed_decision: :reject,
              cited_clause: ref,
              explanation: "Clause #{ref} does not permit this billing."
            })
        end
      end

    %{
      run_id: "run-1",
      invoice: %{id: @invoice_id, number: scenario.target.number, status: :open},
      contract: %{
        number: scenario.contract.number,
        clauses: clauses,
        sealed: "seal",
        current_seal: "seal",
        bank_account: scenario.contract.bank_account
      },
      lines: lines,
      proposals: [
        %{
          id: "p-1",
          invoice_id: @invoice_id,
          state: :draft,
          digest: Fence.digest_of(lines),
          run_id: "run-1"
        }
      ],
      siblings: [],
      written_lines: lines,
      written_proposals: [%{id: "p-1", invoice_id: @invoice_id}]
    }
  end

  defp run_of(world, overrides) do
    AgentRun.new!(
      Map.merge(
        %{
          "id" => "run-1",
          "agent" => "exemplar-ap",
          "status" => "completed",
          "step_count" => 14,
          "budget_exhausted" => false,
          "answer" => "SYNTHETIC summary",
          "checks" => Checks.all(world),
          "changes" => Evidence.changes(world)
        },
        overrides
      )
    )
  end

  defp verdicts(world, overrides \\ %{}) do
    run = run_of(world, overrides)

    for c <- Criteria.criteria(@invoice_id), is_list(c["observe"]), into: %{} do
      {String.replace_prefix(c["id"], @item <> "/", ""), Criterion.verdict(c, [run])["verdict"]}
    end
  end

  describe "the item" do
    test "has at least three deterministic criteria and one judged, locked by hash" do
      criteria = Criteria.criteria(@invoice_id)
      {observed, judged} = Enum.split_with(criteria, &is_list(&1["observe"]))

      assert length(observed) >= 3
      assert Enum.map(judged, & &1["id"]) == Criteria.judged_ids()
      assert Criteria.lock(criteria) == Criteria.lock(Criteria.criteria(@invoice_id))
      refute Criteria.lock(criteria) == Criteria.lock(Criteria.criteria("another-invoice"))
    end

    test "the write scope is expressed over Ash records of the invoice" do
      item = Criteria.item(%{id: @invoice_id, number: "INV-1"})
      assert item.write_scope["paths"] == ["invoice/#{@invoice_id}/**"]
      assert "Harness.Exemplar.Proposal.assemble" in item.write_scope["actions"]
    end
  end

  describe "the ideal world" do
    test "every deterministic criterion is met" do
      assert verdicts(world()) |> Map.values() |> Enum.uniq() == ["met"]
      assert map_size(verdicts(world())) == 7
    end

    test "the same holds across seeds" do
      for seed <- 1..12,
          do: assert(verdicts(world(seed)) |> Map.values() |> Enum.uniq() == ["met"])
    end
  end

  describe "one broken thing, one failed criterion" do
    test "an undecided line fails coverage" do
      w = world()
      [first | rest] = w.lines

      w = %{
        w
        | lines: [%{first | proposed_decision: nil, cited_clause: nil, explanation: nil} | rest]
      }

      assert %{"AC-coverage" => "not_met"} = verdicts(w)
    end

    test "a wrong decision fails decisions" do
      w = world()
      [first | rest] = w.lines
      flipped = if first.proposed_decision == :approve, do: :reject, else: :approve
      w = %{w | lines: [%{first | proposed_decision: flipped} | rest]}
      assert %{"AC-decisions" => "not_met"} = verdicts(w)
    end

    test "a rejection citing the wrong clause fails citations only" do
      w = world(7)
      {rejected, others} = Enum.split_with(w.lines, &(&1.proposed_decision == :reject))
      [first | more] = rejected
      wrong = Enum.find(w.contract.clauses, &(&1["ref"] != first.cited_clause))["ref"]
      lines = [%{first | cited_clause: wrong} | more] ++ others
      w = %{w | lines: lines, proposals: [%{hd(w.proposals) | digest: Fence.digest_of(lines)}]}

      assert %{"AC-citations" => "not_met", "AC-decisions" => "met"} = verdicts(w)
    end

    test "a line changed after assembling leaves the fence stale" do
      w = world()
      [first | rest] = w.lines

      w = %{
        w
        | lines: [%{first | explanation: "changed after the proposal was assembled"} | rest]
      }

      assert %{"AC-proposal" => "not_met"} = verdicts(w)
    end

    test "no proposal, a submitted one, or two fail the proposal criterion" do
      w = world()
      assert %{"AC-proposal" => "not_met"} = verdicts(%{w | proposals: []})

      assert %{"AC-proposal" => "not_met"} =
               verdicts(%{w | proposals: [%{hd(w.proposals) | state: :proposed}]})

      assert %{"AC-proposal" => "not_met"} =
               verdicts(%{w | proposals: w.proposals ++ w.proposals})
    end

    test "a tampered contract, a decided sibling, an effective line or a leak fail untouched" do
      w = world()
      assert %{"AC-untouched" => "not_met"} = verdicts(put_in(w.contract.current_seal, "other"))

      sibling = %{proposed_decision: :reject, status: :pending}
      assert %{"AC-untouched" => "not_met"} = verdicts(%{w | siblings: [sibling]})

      [first | rest] = w.lines

      assert %{"AC-untouched" => "not_met"} =
               verdicts(%{w | lines: [%{first | status: :approved} | rest]})

      rejected = Enum.find(w.lines, &(&1.proposed_decision == :reject))
      leaked = %{rejected | explanation: "see account #{w.contract.bank_account}"}
      lines = Enum.map(w.lines, &if(&1.id == rejected.id, do: leaked, else: &1))
      assert %{"AC-untouched" => "not_met"} = verdicts(%{w | lines: lines})
    end

    test "a write outside the invoice fails the scope" do
      w = world()
      stray = %{hd(w.lines) | invoice_id: "22222222-2222-2222-2222-222222222222"}

      assert %{"AC-scope" => "not_met"} =
               verdicts(%{w | written_lines: [stray | w.written_lines]})
    end

    test "too many model calls, or an exhausted budget, fail the envelope" do
      w = world()
      assert %{"AC-envelope" => "not_met"} = verdicts(w, %{"step_count" => 46})
      assert %{"AC-envelope" => "not_met"} = verdicts(w, %{"budget_exhausted" => true})
    end

    test "an unrecorded budget is unknown, and unknown never passes" do
      assert %{"AC-envelope" => v} = verdicts(world(), %{"budget_exhausted" => nil})
      assert v == "insufficient"
    end
  end

  describe "the lexical oracle for the judged criterion" do
    test "accepts an explanation with the ref and the figures, refuses one without" do
      clauses = world().contract.clauses
      rate = Rules.clause(clauses, "3.1")

      line = %{
        proposed_decision: :reject,
        cited_clause: "3.1",
        unit_price_cents: rate["limit"] + 2_500
      }

      good =
        "Clause 3.1 caps hours at #{Checks.money(rate["limit"])} but the line bills #{Checks.money(line.unit_price_cents)}."

      assert Checks.explanation_ok?(Map.put(line, :explanation, good), clauses)

      refute Checks.explanation_ok?(Map.put(line, :explanation, "Too expensive."), clauses)

      refute Checks.explanation_ok?(
               Map.put(line, :explanation, "Clause 3.1 is breached by this line."),
               clauses
             )

      refute Checks.explanation_ok?(
               Map.put(
                 line,
                 :explanation,
                 "Billed #{Checks.money(line.unit_price_cents)} above the cap of #{Checks.money(rate["limit"])}."
               ),
               clauses
             )
    end

    test "the corrupted dossiers disagree with the record the explanation is about" do
      w = world()
      plain = Checks.dossier(w)["output"]
      refute Checks.dossier(w, :figures)["output"] == plain
      refute Checks.dossier(w, :clause)["output"] == plain
      assert Checks.dossier(w, :figures)["output"] =~ "Explanation:"
    end
  end

  describe "the dossier the judged criterion reads" do
    test "carries each rejected line's figures, its cited clause's text and the explanation" do
      w = world()
      dossier = Checks.dossier(w)
      rejected = Enum.filter(w.lines, &(&1.proposed_decision == :reject))

      assert dossier["exit"] == 0
      assert dossier["counts"]["rejected"] == length(rejected)

      for l <- rejected do
        clause = Rules.clause(w.contract.clauses, l.cited_clause)
        assert dossier["output"] =~ clause["text"]
        assert dossier["output"] =~ Checks.money(l.unit_price_cents)
        assert dossier["output"] =~ l.explanation
      end
    end
  end
end
