# Shared acceptance helpers (watch/recover). Extracted from
# priv/first_run.exs so the P3 acceptance scripts can reuse them across
# separate `mix run` invocations.
defmodule Harness.Dev.Acceptance do
  alias Harness.Execution

  def maybe_recover(%{status: :running, lease_expires_at: expiry} = run) do
    if expiry && DateTime.compare(expiry, DateTime.utc_now()) == :lt do
      IO.puts("Lease expired; recovering.")
      Ash.update(run, %{}, action: :recover, actor: owner())
    end
  end

  def maybe_recover(_run), do: nil

  def owner, do: Harness.Dev.Seeds.owner()

  def part_bytes(parts) do
    parts
    |> Enum.map(&Map.get(&1, "text"))
    |> Enum.filter(&is_binary/1)
    |> Enum.reduce(0, &(byte_size(&1) + &2))
  end

  @doc """
  Watch a run to a terminal or parked state.

  Terminal: `:completed`/`:failed`/`:cancelled`. Parked: `:waiting` with a
  `blocked_on` reason — a parked run will not resume on its own (a
  `:limit`- or `:budget`-blocked run waits on a person), so it is
  terminal FOR WATCHING; returning it lets the caller fail the gate with
  the actual `error_code` instead of polling for the full window.

  The deadline is the run's own `deadline_at` plus margin when set (the
  vendor parks or fails the run when it passes), else 30 minutes.

  Option `:terminal_blocked` lists further `blocked_on` reasons that end the watch.
  A mission-bound run that the done-condition could not settle waits on a person
  (`blocked_on: :review`); the A/B bench's mission arm has no person, so it passes
  `[:review]` and records the ticket as it stands instead of holding it to the cap.
  """
  def watch(run, margin_minutes \\ 10, opts \\ []) do
    deadline =
      case run.deadline_at do
        nil ->
          DateTime.add(DateTime.utc_now(), 30 * 60)

        expiry ->
          DateTime.add(expiry, margin_minutes * 60)
      end

    do_watch(run, deadline, Keyword.get(opts, :terminal_blocked, []))
  end

  def do_watch(run, deadline, extra_terminal \\ [])

  def do_watch(%{status: status} = run, _deadline, _extra)
      when status in [:completed, :failed, :cancelled] do
    run
  end

  # Parked states that only a host or person can resolve: the vendor
  # parks the run and nothing re-claims it on its own, so they are
  # terminal for watching.
  @host_parked [:budget, :limit, :human, :needs_person]

  def do_watch(%{status: :waiting, blocked_on: blocked} = run, deadline, extra) do
    if blocked in @host_parked or blocked in extra do
      IO.puts(
        "run #{run.id} parked on host action (blocked_on: #{inspect(blocked)}, " <>
          "error: #{run.error_code || "unspecified"}, " <>
          "steps: #{run.step_count}, tool calls: #{run.tool_call_count})"
      )

      run
    else
      poll(run, deadline, extra)
    end
  end

  # `:tools` (and any other machine-resumable park) is transient: the
  # run's invocations settle and the reconciler re-claims it, so keep
  # polling until the run's deadline. Returning here would let the host
  # BEAM exit while the run is still live — its queued claims would die
  # with it and the run would sit parked forever.

  def do_watch(run, deadline, extra), do: poll(run, deadline, extra)

  defp poll(run, deadline, extra) do
    if DateTime.compare(DateTime.utc_now(), deadline) == :gt do
      raise "run #{run.id} did not finish within the watch window (last status: #{run.status})"
    end

    fresh =
      Ash.get!(Execution.Run, run.id, actor: owner())

    maybe_recover(fresh)
    Process.sleep(2_000)
    do_watch(fresh, deadline, extra)
  end
end
