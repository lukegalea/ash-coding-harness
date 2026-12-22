defmodule Harness.Bench.Cq.PacketProbeTest do
  @moduledoc """
  Probe: does `AshAcceptance.Packet.build/5`, at the vendored pin, render a
  review packet for a candidate whose only evidence is agent runs (no journey,
  no figure)? Yes: it renders, verifies and pins the candidate. What it leaves
  out is pinned here too, so the day the packet gains it this test says so:

  * the criterion's wording: `Packet` reads wording from a spec module's IR
    (`given`/`when`/`then`) or a result's `claim`, and an agent-run criterion in
    a candidate has neither;
  * the agent run itself (answer, tool calls, refs): `Packet` lists journey runs
    only, selected by `manifest_sha256`, which an agent run in a candidate does
    not carry. The run is named only in a criterion's reasons ("probe ... exited
    1, expected 0 ... in run <id>").
  """

  use ExUnit.Case, async: true

  alias AshAcceptance.{AgentRun, Candidate, Compile, Packet}

  @tree %{commit: String.duplicate("a", 40), id: String.duplicate("b", 40)}

  defp criterion(id, wording) do
    %{
      "id" => "cq/probe/#{id}",
      "version" => 1,
      "item" => "cq/probe",
      "risk" => "medium",
      "wording" => wording,
      "observe" => [%{"type" => "probe", "check" => "cq-#{id}"}],
      "cq" => %{"archetype" => "as_of_count", "answer_type" => "count"}
    }
  end

  @criteria [
    {"answered-right", "How many notices were open at noon?"},
    {"answered-wrong", "Which loans have had more than one notice?"},
    {"never-graded", "On which shelf was the item first placed?"}
  ]

  defp candidate do
    run =
      AgentRun.new!(%{
        "id" => "asker-run-1",
        "agent" => "asker",
        "status" => "completed",
        "tree" => %{"commit" => @tree.commit, "id" => @tree.id},
        "answer" => %{"value" => "notice-count-is-four"},
        "tool_calls" => [%{"name" => "read_notices_tool", "ok" => true}],
        "refs" => ["source-record-ref-17"],
        "checks" => [
          %{"id" => "cq-answered-right", "kind" => "probe", "exit" => 0},
          %{"id" => "cq-answered-wrong", "kind" => "probe", "exit" => 1}
        ]
      })

    {:ok, c} =
      Compile.run(%{}, %{}, [],
        tree: @tree,
        agent: Enum.map(@criteria, fn {id, w} -> criterion(id, w) end),
        agent_runs: [run]
      )

    c
  end

  test "no: a candidate whose digest does not match its content is refused" do
    tampered =
      candidate()
      |> Candidate.to_json()
      |> Map.update!("criteria", fn criteria ->
        Enum.map(
          criteria,
          &if(&1["verdict"] == "not_met", do: %{&1 | "verdict" => "met"}, else: &1)
        )
      end)

    assert {:error, reason} = Packet.build(tampered, %{}, %{}, [])
    assert is_binary(reason)
  end

  test "yes: an agent-run candidate with no figure renders a verified HTML packet" do
    c = candidate()

    verdicts = Map.new(c.criteria, &{&1["id"], &1["verdict"]})

    assert verdicts == %{
             "cq/probe/answered-right" => "met",
             "cq/probe/answered-wrong" => "not_met",
             "cq/probe/never-graded" => "insufficient"
           }

    assert {:ok, packet} = Packet.build(c, %{}, %{}, [])
    assert :ok = Packet.verify(packet)
    assert packet.figures == %{}
    assert packet.manifest["candidate_sha256"] == c.digest
    assert packet.html =~ "<!doctype html>"

    for {id, verdict} <- verdicts do
      assert packet.html =~ id
      assert packet.html =~ ~s(<span class="verdict #{verdict}">#{verdict}</span>)
    end

    assert Enum.map(packet.manifest["criteria"], & &1["verdict"]) |> Enum.sort() ==
             ~w(insufficient met not_met)
  end

  test "what the packet leaves out of an agent-run candidate: wording and the run's shown work" do
    c = candidate()
    {:ok, packet} = Packet.build(c, %{}, %{}, [])

    for {_id, wording} <- @criteria, do: refute(packet.html =~ wording)

    for shown <- ["notice-count-is-four", "read_notices_tool", "source-record-ref-17"],
        do: refute(packet.html =~ shown)

    # The run is named only inside a criterion's reasons.
    assert packet.html =~ "probe cq-answered-wrong exited 1, expected 0"
    assert packet.html =~ "in run asker-run-1"

    assert [%{"kind" => "agent", "run_id" => "asker-run-1"}] = c.runs
    assert packet.manifest["runs"] == []
    assert packet.runs == []
  end
end
