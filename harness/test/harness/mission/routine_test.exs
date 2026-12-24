defmodule Harness.Mission.RoutineTest do
  @moduledoc """
  The Routine lifecycle (#180 stage 2): declare → approve → cycles, the
  stop rules, and the park feed. Cycle starts go through the real
  define-and-approve path with a published agent version and a scripted
  model, as the roles-journey and template tests do.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias Harness.Mission.{Routine, Routines, Cycle, Template, Templates}
  alias Harness.Repo

  setup do
    {:ok, _} = Application.ensure_all_started(:harness)
    publish_coder()

    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM mission_routine_cycles", [])
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM mission_routines", [])
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM mission_templates", [])
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM agent_missions", [])

    Template
    |> Ash.Changeset.for_create(:declare, %{
      title: "routine-probe",
      goal_text: "run the probe for {{target}} and report.",
      test: "test/test_helper.exs",
      scope: ["lib/"],
      params: ["target"],
      envelope: %{}
    })
    |> Ash.create!(authorize?: false)

    on_exit(fn ->
      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM mission_routine_cycles", [])
      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM mission_routines", [])
      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM mission_templates", [])
      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM agent_missions", [])
    end)

    :ok
  end

  test "declare starts held; only approve activates" do
    {:ok, r} =
      Routine.declare(%{
        title: "nightly-probe",
        template_title: "routine-probe",
        selector_params: %{"target" => "core"},
        cadence_seconds: 3_600
      })

    assert r.status == "held"

    r = Ash.update!(r |> Ash.Changeset.for_update(:approve, %{}))
    assert r.status == "active"
    assert r.version == 1
  end

  test "edit bumps version and holds; approve re-activates" do
    {:ok, r} =
      Routine.declare(%{
        title: "e2e-probe",
        template_title: "routine-probe",
        selector_params: %{"target" => "x"}
      })

    r = Ash.update!(r |> Ash.Changeset.for_update(:approve, %{}))
    assert r.status == "active"

    r = Ash.update!(r |> Ash.Changeset.for_update(:edit, %{selector_params: %{"target" => "y"}}))
    assert r.status == "held"
    assert r.version == 2

    r = Ash.update!(r |> Ash.Changeset.for_update(:approve, %{}))
    assert r.status == "active" and r.version == 2
  end

  test "tick starts a due cycle through the real define-and-approve path" do
    {:ok, r} =
      Routine.declare(%{
        title: "due-probe",
        template_title: "routine-probe",
        selector_params: %{"target" => "tick"}
      })

    Ash.update!(r |> Ash.Changeset.for_update(:approve, %{}))

    :ok = Routines.tick()

    routine = Ash.get!(Routine, r.id)
    assert routine.last_cycle_at != nil

    assert [cycle] = Cycle |> Ash.Query.filter(routine_id == ^r.id) |> Ash.read!()
    assert cycle.version == 1
    # The mission row exists (a UUID reference the vendor table carries).
    assert is_binary(cycle.mission_id)
  end

  test "the cadence gates: a fresh cycle suppresses the next tick" do
    {:ok, r} =
      Routine.declare(%{
        title: "cadence-probe",
        template_title: "routine-probe",
        selector_params: %{"target" => "cad"},
        cadence_seconds: 3_600
      })

    Ash.update!(r |> Ash.Changeset.for_update(:approve, %{}))
    :ok = Routines.tick()

    assert [_one] = Cycle |> Ash.Query.filter(routine_id == ^r.id) |> Ash.read!()

    # Second tick within the cadence: no second cycle.
    :ok = Routines.tick()
    assert [_one] = Cycle |> Ash.Query.filter(routine_id == ^r.id) |> Ash.read!()
  end

  test "max_cycles_per_day stops further cycles in the window" do
    {:ok, r} =
      Routine.declare(%{
        title: "window-probe",
        template_title: "routine-probe",
        selector_params: %{"target" => "win"},
        cadence_seconds: 60,
        max_cycles_per_day: 2
      })

    Ash.update!(r |> Ash.Changeset.for_update(:approve, %{}))

    Ash.Seed.seed!(%Cycle{
      routine_id: r.id,
      mission_id: Ash.UUID.generate(),
      version: 1,
      outcome: "met"
    })

    Ash.Seed.seed!(%Cycle{
      routine_id: r.id,
      mission_id: Ash.UUID.generate(),
      version: 1,
      outcome: "met"
    })

    :ok = Routines.tick()

    assert [] =
             Cycle |> Ash.Query.filter(routine_id == ^r.id and is_nil(outcome)) |> Ash.read!()
  end

  test "max_consecutive_failures stops the Routine" do
    {:ok, r} =
      Routine.declare(%{
        title: "stop-probe",
        template_title: "routine-probe",
        selector_params: %{"target" => "stop"},
        max_consecutive_failures: 3
      })

    Ash.update!(r |> Ash.Changeset.for_update(:approve, %{}))

    # Two seeded failures; the engine starts a third cycle and the feed
    # marks it failed, taking the unbroken run to 3 of 3. The Routine
    # stops itself.
    Enum.each(1..2, fn _ ->
      Ash.Seed.seed!(%Cycle{
        routine_id: r.id,
        mission_id: Ash.UUID.generate(),
        version: 1,
        outcome: "failed"
      })
    end)

    [a, b] =
      Cycle
      |> Ash.Query.filter(routine_id == ^r.id)
      |> Ash.read!(authorize?: false)
      |> Enum.sort_by(& &1.inserted_at, DateTime)

    assert :ok = Routines.cycle_finished(Ash.get!(Routine, r.id), a.id, :failed, "probe")
    assert :ok = Routines.cycle_finished(Ash.get!(Routine, r.id), b.id, :failed, "probe")

    {:ok, _m, last} = Routines.start_cycle(Ash.get!(Routine, r.id))
    assert :stopped = Routines.cycle_finished(Ash.get!(Routine, r.id), last, :failed, "probe")

    routine = Ash.get!(Routine, r.id)
    assert routine.status == "stopped"
    assert routine.stopped_reason =~ "consecutive failed cycles"
  end

  test "a cycle parked on :stop holds the Routine (the #180 amendment)" do
    {:ok, r} =
      Routine.declare(%{
        title: "park-probe",
        template_title: "routine-probe",
        selector_params: %{"target" => "park"}
      })

    Ash.update!(r |> Ash.Changeset.for_update(:approve, %{}))

    {:ok, mission_id, cycle_id} = Routines.start_cycle(Ash.get!(Routine, r.id))

    :held =
      Routines.cycle_finished(
        Ash.get!(Routine, r.id),
        cycle_id,
        {:parked, :stop},
        "quiet but wrong"
      )

    routine = Ash.get!(Routine, r.id)
    assert routine.status == "held"
    assert routine.stopped_reason =~ "parked on :stop"
    assert routine.stopped_reason =~ "quiet but wrong"

    cycle = Ash.get!(Cycle, cycle_id)
    assert cycle.outcome == "parked_stop"
    assert cycle.mission_id == mission_id
  end

  test "a met cycle resets the failure run" do
    {:ok, r} =
      Routine.declare(%{
        title: "reset-probe",
        template_title: "routine-probe",
        selector_params: %{"target" => "reset"},
        max_consecutive_failures: 2
      })

    Ash.update!(r |> Ash.Changeset.for_update(:approve, %{}))

    Ash.Seed.seed!(%Cycle{
      routine_id: r.id,
      mission_id: Ash.UUID.generate(),
      version: 1,
      outcome: "failed"
    })

    # One met cycle breaks the run: a later lone failure must not stop.
    {:ok, _m, cycle_id} = Routines.start_cycle(Ash.get!(Routine, r.id))
    :ok = Routines.cycle_finished(Ash.get!(Routine, r.id), cycle_id, :met, nil)

    Ash.Seed.seed!(%Cycle{
      routine_id: r.id,
      mission_id: Ash.UUID.generate(),
      version: 1,
      outcome: nil
    })

    [lone] = Cycle |> Ash.Query.filter(routine_id == ^r.id and is_nil(outcome)) |> Ash.read!()
    :ok = Routines.cycle_finished(Ash.get!(Routine, r.id), lone.id, :failed, "lone")
    assert Ash.get!(Routine, r.id).status == "active"
  end

  test "a template the Routine cannot render holds it instead of retrying forever" do
    # A Routine pointed at a template whose slots its params do not fill:
    # the same shape as a re-declared template that grew a slot.
    {:ok, r} =
      Routine.declare(%{
        title: "render-probe",
        template_title: "routine-probe",
        selector_params: %{"wrong" => "shape"}
      })

    Ash.update!(r |> Ash.Changeset.for_update(:approve, %{}))

    assert {:error, _} = Routines.start_cycle(Ash.get!(Routine, r.id))

    routine = Ash.get!(Routine, r.id)
    assert routine.status == "held"
    assert routine.stopped_reason =~ "cycle start failed"
  end

  defp publish_coder do
    alias Harness.Execution.{AgentVersion, Identity}
    owner = Identity.owner_actor()

    existing = AgentVersion |> Ash.Query.filter(key == "coder") |> Ash.read!(authorize?: false)

    if Enum.any?(existing, &(&1.status == :published or &1.published_at)) do
      :ok
    else
      {:ok, draft} =
        Ash.create(
          AgentVersion,
          %{
            key: "coder",
            instructions: "SYNTHETIC: routine test agent.",
            model_profile: "default",
            toolset: [],
            limits: %{
              max_steps: 20,
              max_tool_calls: 20,
              deadline: 600,
              token_budget: 100_000,
              max_repairs: 2
            },
            output_type: "string"
          },
          action: :create_draft,
          actor: owner
        )

      Ash.update(draft, %{authority: %{"type" => "requester"}},
        action: :apply_publish,
        actor: owner
      )
    end
  end
end
