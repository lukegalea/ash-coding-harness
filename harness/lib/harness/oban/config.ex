defmodule Harness.Oban.Config do
  @moduledoc """
  The Oban configuration the harness boots: `AshOban.config/3` plus the
  recording-only promotion cut.

  The `ash_promotion` Slot fragment declares three sweeps. Only the trim sweep
  is wanted while the promotion plane is recording only: the reading sweep can
  demote a resident on a guard breach and reopen a proposal on drift, and the
  purge sweep changes a retired candidate. Both stay declared by the fragment
  but their crons are removed here, so production never schedules them.   The shadow replay trigger's
  queue is registered so `AshOban.config/3`'s `require?: true` contract holds,
  while its cron is false and no recording-only path enqueues on it; the
  production lint test proves every trigger queue exists and the replay trigger
  is unscheduled.
  """

  @unscheduled_schedulers [
    AshPromotion.Slot.AshOban.Scheduler.SweepReading,
    AshPromotion.Slot.AshOban.Scheduler.SweepPurge
  ]

  @doc "The promotion sweep schedulers this host deliberately does not schedule."
  @spec unscheduled_schedulers() :: [module()]
  def unscheduled_schedulers, do: @unscheduled_schedulers

  @doc """
  Builds the Oban config the same way `AshOban.config/3` does, then removes the
  crons of the paused promotion sweeps.
  """
  @spec build([module()], keyword(), keyword()) :: keyword()
  def build(domains, base, opts \\ []) do
    domains
    |> AshOban.config(base, opts)
    |> drop_unscheduled()
  end

  defp drop_unscheduled(config) do
    case Keyword.get(config, :cron) do
      cron when is_list(cron) ->
        cron =
          Keyword.update(cron, :crontab, [], fn entries ->
            Enum.reject(entries, fn
              {_cron, worker, _opts} -> worker in @unscheduled_schedulers
              _other -> false
            end)
          end)

        Keyword.put(config, :cron, cron)

      _other ->
        config
    end
  end
end
