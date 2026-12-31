defmodule Harness.Lint.ProdObanConfigTest do
  @moduledoc """
  What production boots, not what the suite boots (docs/design/test-suite/lint.md; a mutation run).

  The suite's Oban is `testing: :manual`: no plugin, no queue, no cron, no advisory lock ever runs
  (`Oban.Config` forces them off). So the whole dead-sweep defense of docs/design/parked-runs.md (the
  `Harness.Oban.SchedulerRescue` plugin and the four trigger sweeps) can be deleted from
  `config/config.exs` with a green gate; a mutation run did exactly that. This is the one wiring
  test the suite keeps on purpose: it reads the `:prod` configuration the way `mix release` would
  (`Config.Reader`, no process booted), runs it through `Harness.Oban.Config.build/3`
  exactly as `Harness.Application` does, and asserts the plugin, the queues and the sweeps
  are in it.

  `config/runtime.exs` is not read (it needs the production environment); the first test pins that it
  does not touch Oban, so the static read is the whole truth.
  """
  use ExUnit.Case, async: true

  @moduletag :lint

  @root Path.expand("../..", __DIR__)

  # The sweeps docs/design/parked-runs.md relies on: the four trigger schedulers, each on the minute. A trigger whose
  # `scheduler_cron` is false (or a trigger that is gone) drops its entry and nothing else notices.
  @sweeps %{
    Harness.Execution.Run.AshOban.Scheduler.Step => "* * * * *",
    Harness.Execution.Run.AshOban.Scheduler.Recover => "* * * * *",
    Harness.Execution.Invocation.AshOban.Scheduler.Execute => "* * * * *",
    Harness.Execution.Invocation.AshOban.Scheduler.Reconcile => "* * * * *",
    AshPromotion.Slot.AshOban.Scheduler.SweepTrim => "*/10 * * * *"
  }

  defp prod,
    do: Config.Reader.read!(Path.join(@root, "config/config.exs"), env: :prod, target: :host)

  defp prod_oban, do: prod() |> Keyword.fetch!(:harness) |> Keyword.fetch!(:oban)
  defp prod_domains, do: prod() |> Keyword.fetch!(:harness) |> Keyword.fetch!(:ash_domains)

  # The domains whose resources declare AshOban triggers: what the application hands `AshOban.config/3`.
  defp triggered_domains do
    for domain <- prod_domains(),
        Enum.any?(
          Ash.Domain.Info.resources(domain),
          &(AshOban.Info.oban_triggers_and_scheduled_actions(&1) != [])
        ),
        do: domain
  end

  test "runtime.exs leaves Oban alone, so the :prod read of config.exs is what production boots" do
    runtime = File.read!(Path.join(@root, "config/runtime.exs"))
    refute runtime =~ ~r/oban/i, "runtime.exs touches Oban: extend this test to evaluate it too"
  end

  test "the domains with triggers are exactly the one the application boots Oban from" do
    # application.ex: `AshOban.config([Harness.Domain], ...)`. A second domain with triggers must be added
    # there (and to the rescue plugin) or its sweeps never get a cron entry.
    assert triggered_domains() == [Harness.Domain]
  end

  test "the SchedulerRescue plugin is configured for every domain with triggers" do
    plugins = Keyword.fetch!(prod_oban(), :plugins)
    rescue_entries = Enum.filter(plugins, &match?({Harness.Oban.SchedulerRescue, _}, &1))

    assert rescue_entries != [],
           "config/config.exs :oban plugins lost Harness.Oban.SchedulerRescue: a scheduler job orphaned " <>
             "`executing` by a hard BEAM stop switches its sweep off for every later BEAM (docs/design/parked-runs.md); got #{inspect(plugins)}"

    assert [{_, opts}] = rescue_entries

    assert Enum.all?(triggered_domains(), &(&1 in Keyword.fetch!(opts, :domains)))
  end

  test "Lifeline and Pruner are configured (a job orphaned by a BEAM kill blocks its own re-enqueue)" do
    plugins = Keyword.fetch!(prod_oban(), :plugins)

    assert [{Oban.Lifeline, lifeline}] = Enum.filter(plugins, &match?({Oban.Lifeline, _}, &1)),
           "config/config.exs :oban plugins lost Oban.Lifeline: a `Worker.Execute` job left `executing` by a " <>
             "BEAM kill is unique over its invocation, so the run parks until its deadline (docs/design/test-suite/chaos.md); got #{inspect(plugins)}"

    assert Keyword.has_key?(lifeline, :rescue_after),
           "Lifeline without `rescue_after` runs on Oban's 1 h default: write the number down"

    assert Enum.any?(plugins, &match?({Oban.Pruner, _}, &1)),
           "no Oban.Pruner: `oban_jobs` grows with every minutely sweep, for ever"
  end

  test "every queue a trigger names has a worker budget, and the sweeps are scheduled (the real boot path)" do
    # Every trigger has a queue budget (including the registered but unused
    # ShadowRun replay queue); the four core sweeps plus the trim sweep must be
    # scheduled.
    booted = Harness.Oban.Config.build(triggered_domains(), prod_oban())

    queues = Keyword.fetch!(booted, :queues)

    assert Enum.all?(~w(step recover execute reconcile)a, &(Keyword.get(queues, &1, 0) > 0)),
           inspect(queues)

    assert Keyword.get(queues, :ash_promotion_sweeps, 0) > 0
    assert Keyword.get(queues, :ash_promotion_shadow, 0) > 0

    scheduled =
      booted
      |> Keyword.fetch!(:cron)
      |> Keyword.fetch!(:crontab)
      |> Map.new(fn {cron, worker, _opts} -> {worker, cron} end)

    assert Map.take(scheduled, Map.keys(@sweeps)) == @sweeps,
           "the crontab AshOban builds from the triggers lost one of the sweeps of docs/design/parked-runs.md " <>
             "(a `scheduler_cron(false)` or a deleted trigger removes one silently):\n#{inspect(scheduled)}"

    for worker <- Harness.Oban.Config.unscheduled_schedulers() do
      refute Map.has_key?(scheduled, worker),
             "the recording-only promotion cut must not schedule #{inspect(worker)}"
    end
  end

  test "every trigger has a configured queue, and the shadow replay trigger is unscheduled" do
    booted = Harness.Oban.Config.build(triggered_domains(), prod_oban())
    queues = Keyword.fetch!(booted, :queues)

    missing =
      for domain <- triggered_domains(),
          resource <- Ash.Domain.Info.resources(domain),
          trigger <- AshOban.Info.oban_triggers_and_scheduled_actions(resource),
          not Keyword.has_key?(queues, trigger.queue),
          do: {resource, trigger.name}

    assert missing == [],
           "every trigger must have a queue; missing:\n#{inspect(missing)}"

    shadow = AshOban.Info.oban_trigger(Harness.Promotion.ShadowRun, :run_shadow)
    assert shadow.scheduler_cron == false
  end

  test "Oban accepts the production configuration: plugin options validate, no test mode leaks in" do
    booted = Harness.Oban.Config.build(triggered_domains(), prod_oban())

    refute Keyword.has_key?(booted, :testing), "a :testing key in the production Oban config"
    assert Keyword.fetch!(booted, :repo) == Harness.Repo

    # `Oban.Config.new/1` validates every plugin's options (SchedulerRescue.validate/1 included) and,
    # in a test mode, would empty the plugin list; production's list must survive it.
    conf = Oban.Config.new(Keyword.put(booted, :name, Harness.Lint.ProdObanConfigTest))

    assert conf.testing == :disabled
    assert Enum.any?(conf.plugins, &match?({Harness.Oban.SchedulerRescue, _}, &1))
    assert Enum.any?(conf.plugins, &match?({Oban.Lifeline, _}, &1))
    assert Enum.any?(conf.plugins, &match?({Oban.Pruner, _}, &1))
    assert conf.peer != {Oban.Peers.Isolated, []}
  end
end
