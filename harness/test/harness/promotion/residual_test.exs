defmodule Harness.Promotion.ResidualTest do
  @moduledoc """
  The route a slot's `:unknown` takes (`Harness.Promotion.Residual`): a question
  asks the judge (`Harness.Promotion.Question` over `Harness.Mission.Judge.
  verdict/3` unchanged), a declined judge stays `:unknown` — invariant I9, an
  unknown is never coerced — and a route kind the harness does not route yet
  stays unknown too, never a guess.
  """

  use ExUnit.Case, async: false

  alias Harness.Promotion.{Question, Residual}

  @packet %AshPromotion.Packet{
    request_id: Ash.UUID.generate(),
    slot_key: "test.slot",
    epoch: 0,
    candidate_id: Ash.UUID.generate(),
    artifact_digest: nil,
    needs: [],
    payload: %{}
  }

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)
    :ok
  end

  test "a route kind the harness does not route stays unknown, with the route's ref" do
    route = %{"kind" => "human_verdict", "target" => "somewhere.else"}

    assert {:unknown, "somewhere.else"} = Residual.route(route, @packet, %{})

    assert {:unknown, "Harness.Mission.Judge"} =
             Residual.route(%{"kind" => "attention"}, @packet, %{})
  end

  test "a question is answered by the judge; the judge off in this suite declines it" do
    route = %{"kind" => "question", "target" => "Harness.Mission.Judge"}

    # The judge is off: `Harness.Mission.Judge.fetch/0` is `:off`, so the judge
    # declines ("no judge is configured: a person decides") and the residual
    # stays unknown — the honest answer, never a guess.
    packet =
      %{@packet | payload: %{"criterion" => %{"id" => "c1"}, "run" => %Harness.Execution.Run{}}}

    assert {:unknown, "Harness.Mission.Judge"} = Residual.route(route, packet, %{})
  end

  test "a packet that names nothing judgeable is refused, not unknown" do
    route = %{"kind" => "question", "target" => "Harness.Mission.Judge"}

    assert {:error, {:bad_packet, "criterion"}} = Residual.route(route, @packet, %{})

    assert {:error, {:bad_packet, "run_id"}} =
             Residual.route(route, %{@packet | payload: %{"criterion" => %{"id" => "c1"}}}, %{})
  end

  test "the verdict entry's own words decide the answer" do
    assert {:ok, %{"verdict" => "met"}} =
             Question.map_verdict(%{"verdict" => "met", "id" => "c1"})

    assert {:ok, %{"verdict" => "not_met"}} = Question.map_verdict(%{"verdict" => "not_met"})

    # The judge declining: no verdict, or one that names no decision.
    assert :unknown = Question.map_verdict(%{"verdict" => "insufficient"})
    assert :unknown = Question.map_verdict(%{"verdict" => "unjudged"})
    assert :unknown = Question.map_verdict(%{"id" => "c1"})
    assert :unknown = Question.map_verdict("words")
  end
end
